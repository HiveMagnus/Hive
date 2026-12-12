// Run only on an isolated systemd runner. The node installer owns /opt/magnus-agent.
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:https';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import { installPair } from './split-harness.mjs';

function requireResult(value, message) {
  if (!value) throw new Error(message);
  return value;
}

// Run requests inside Magnus so its service credential never leaves the container.
function magnus(ops, path, body, expected = 200) {
  const script = `
    import { readFileSync } from 'node:fs';
    const { path, body, expected } = JSON.parse(readFileSync(0, 'utf8'));
    const url = 'https://localhost:' + (process.env.CONTROL_API_PORT || '4000') + '/api/v1' + path;
    const response = await fetch(url, { method: body ? 'POST' : 'GET', redirect: 'error',
      signal: AbortSignal.timeout(90000), body: JSON.stringify(body),
      headers: { 'x-api-secret': process.env.API_SECRET, 'content-type': 'application/json' } });
    const { data, error } = await response.json();
    const result = { status: response.status, code: error?.code };
    if (response.status === expected) {
      result.node = data?.nodeId;
      result.operation = data?.operationId;
      result.statusText = data?.status;
      result.reachable = data?.reachable;
      result.installed = data?.installed;
      result.staged = Boolean(data?.stagedPackage);
      result.lucent = data?.extensions?.find(item => item.name === '@hivemagnus/lucent')?.version;
      if (Array.isArray(data)) result.nodes = data.map(({ id, hostname, agentServerId }) => ({ id, hostname, agentServerId }));
    }
    process.stdout.write(JSON.stringify(result));`;
  const response = spawnSync('docker', ['compose', '-f', join(ops.directory, 'compose.json'), 'exec', '-T',
    'magnus', 'node', '--input-type=module', '-e', script], {
    input: JSON.stringify({ path, body, expected }), encoding: 'utf8', timeout: 100_000,
  });
  requireResult(response.status === 0, 'Magnus API request failed');
  const result = JSON.parse(response.stdout);
  requireResult(result.status === expected, `Magnus ${path} returned HTTP ${result.status}`);
  return result;
}

async function waitFor(probe, description) {
  const end = Date.now() + 300_000;
  do {
    const value = probe();
    if (value) return value;
    await delay(2500);
  } while (Date.now() < end);
  throw new Error('Timed out waiting for ' + description);
}

function checked(command, args, input) {
  const result = spawnSync(command, args, { input, encoding: 'utf8', timeout: 120_000 });
  requireResult(result.status === 0, command + ' fixture preparation failed');
  return result.stdout;
}

// The test certificates have no public chain. Add the Agent certificate to the
// Magnus process trust store without changing signed images or suite files.
function trustAgent(ops, agent, output) {
  const compose = ['compose', '-f', join(ops.directory, 'compose.json')];
  const bundle = join(output, 'node-trust.pem');
  const authority = checked('docker', [...compose, 'exec', '-T', 'magnus', 'cat', '/config/authority.pem']);
  writeFileSync(bundle, authority + '\n' + readFileSync(agent.ca, 'utf8'), { flag: 'wx', mode: 0o644 });
  const overlay = join(output, 'magnus-trust.json');
  writeFileSync(overlay, JSON.stringify({ services: { magnus: {
    environment: { NODE_EXTRA_CA_CERTS: '/node-trust.pem' }, volumes: [bundle + ':/node-trust.pem:ro'],
  } } }), { flag: 'wx', mode: 0o600 });
  checked('docker', [...compose, '-f', overlay, 'up', '-d', '--no-deps', '--wait', 'magnus']);
}

// Use the installer’s own fresh-node inspection. Never approve an existing
// workload or activate the broader full-node scheduler scope in this fixture.
function prepareArdent(ops, agent, output, node) {
  const file = name => join(output, 'controller/scripts/suite', name);
  const host = ['env-file-host.sh', 'magnus-environment-host.sh', 'magnus-agent-host.sh']
    .map(name => readFileSync(file(name), 'utf8')).join('\n');
  const review = (mode, reviewSHA256) => {
    const magnusAgent = { mode, reviewSHA256, hostFqdn: new URL(agent.origin).hostname, nodeKeysOnly: true,
      configurationDirectory: join(agent.directory, 'config'), compose: join(ops.directory, 'compose.json'),
      reviewScript: readFileSync(file('ardent-enrollment.mjs')).toString('base64') };
    const input = JSON.stringify({ action: 'magnus-agent-ardent-review', magnusAgent }) + '\n';
    return JSON.parse(checked('sudo', ['-n', 'bash', '-c', host], input));
  };
  const { state, reviewSHA256, evidence } = review('inspect');
  requireResult(state === 'review' && evidence.nodeId === node && evidence.owner.username === 'hive-agent'
    && evidence.owner.profileCount === 0 && Object.values(evidence.counts).every(n => n === 0)
    && /^[a-f0-9]{64}$/.test(reviewSHA256), 'Expected a fresh empty Agent node');
  requireResult(review('apply', reviewSHA256).state === 'active', 'Ardent scope was not activated');
  const uid = checked('id', ['-u', 'hive-agent']).trim();
  const ca = '/run/hive-split-agent-ca.crt';
  checked('sudo', ['-n', 'install', '-m644', agent.ca, ca]);
  checked('sudo', ['-n', '-u', 'hive-agent', 'env', 'XDG_RUNTIME_DIR=/run/user/' + uid, 'systemctl', '--user',
    'set-environment', 'NODE_EXTRA_CA_CERTS=' + ca]);
}

export async function enroll({ ops, agent }, output, port) {
  requireResult(!existsSync('/opt/magnus-agent'), 'Use a fresh runner without a Magnus installation');
  trustAgent(ops, agent, output);
  const hostname = new URL(agent.origin).hostname;
  const node = requireResult(magnus(ops, '/nodes/register', { name: hostname, hostname, ipAddress: hostname, port: 4100 }, 201).node,
    'Registration returned no node');
  const file = join(output, 'enrollment.token');
  ops.hive('magnus-agent', 'issue-node-token', node, agent.id, '--token-output', file, '--yes');
  agent.hive('magnus-agent', 'install', '--install-node', '--magnus-port', String(port), '--enrollment-token-file', file, '--yes');
  const inventory = '/ardent/installations/' + encodeURIComponent(node);
  await waitFor(() => {
    const linked = magnus(ops, '/nodes?pageSize=100').nodes.find(entry => entry.id === node);
    if (linked?.agentServerId !== agent.id) return false;
    const state = magnus(ops, inventory);
    return state.reachable && state.staged;
  }, 'linked node and staged Ardent');
  prepareArdent(ops, agent, output, node);
  return node;
}

export async function deploy({ ops, agent }, node, endpoint) {
  const path = '/ardent/installations/' + encodeURIComponent(node);
  const profile = 'first-agent';
  const definition = { profile, soul_md: '# Assistant\nUse the isolated test service.',
    identity_md: '# Test assistant\nSynthetic test data only.', model: { base_url: endpoint, model: 'fixture-model' },
    skills: [], hivemem: true };
  const control = magnus(ops, '/nodes/register', { name: 'ops-test', hostname: new URL(ops.origin).hostname,
    ipAddress: '127.0.0.1', port: 4100 }, 201).node;
  const denied = magnus(ops, '/ardent/agents', { ...definition, nodeId: control }, 409);
  requireResult(denied.code === 'OPS_PROFILE_FORBIDDEN', 'Ops placement was not refused by policy');
  if (!magnus(ops, path).installed)
    magnus(ops, path + '/profiles/' + profile + '/action', { action: 'package-install' });
  const installed = await waitFor(() => {
    const state = magnus(ops, path);
    return state.installed && state;
  }, 'Ardent installation');
  requireResult(installed.lucent, 'No reviewed Lucent in the managed installation');
  const operation = requireResult(magnus(ops, '/ardent/agents', { ...definition, nodeId: node }, 202).operation, 'Missing operation');
  await waitFor(() => {
    const { statusText } = magnus(ops, '/ardent/agents/operations/' + encodeURIComponent(operation));
    requireResult(['running', 'succeeded'].includes(statusText), 'Profile deployment failed');
    return statusText === 'succeeded';
  }, 'ready profile');
  const inspection = spawnSync('sudo', ['-n', 'python3', '-c', `
import grp,os,pwd,subprocess,sys
from urllib.parse import urlsplit
import yaml
file='/home/hive-agent/.ardent/profiles/first-agent/config.yaml'
user=pwd.getpwuid(os.stat(file).st_uid)
assert user.pw_name=='hive-agent' and user.pw_uid!=0
assert set(os.getgrouplist(user.pw_name,user.pw_gid))=={user.pw_gid}
assert grp.getgrgid(user.pw_gid).gr_name==user.pw_name
listing=subprocess.run(['sudo','-n','-l','-U',user.pw_name],capture_output=True,text=True,env={**os.environ,'LC_ALL':'C'})
assert listing.stdout.startswith('User hive-agent is not allowed to run sudo on ')
assert subprocess.run(['runuser','-u',user.pw_name,'--','test','-w','/var/run/docker.sock']).returncode==1
with open(file) as source: config=yaml.safe_load(source)
assert config['providers']['llamacpp']['base_url']==sys.argv[1]
memory=urlsplit(config['memory']['base_url'])
assert memory.scheme=='https' and memory.netloc==urlsplit(sys.argv[2]).netloc
`, endpoint, agent.origin], { timeout: 15000 });
  requireResult(inspection.status === 0, 'Profile owner or linked product addresses failed verification');
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [, , output, version, address] = process.argv;
  const nativePort = 4000;
  requireResult(!existsSync('/opt/magnus-agent') && !existsSync('/home/hive-agent'), 'A disposable empty runner is required');
  const pair = await installPair({ output, version, address, nativePort });
  const node = await enroll(pair, output, nativePort);
  const cfg = JSON.parse(readFileSync(pair.agent.config, 'utf8'));
  const server = createServer({ key: readFileSync(cfg.bootstrap.privateKeyFile), cert: readFileSync(pair.agent.ca) }, (req, res) => {
    req.resume();
    const answer = req.url === '/v1/models' ? { object: 'list', data: [{ id: 'fixture-model', object: 'model' }] }
      : { id: 'fixture', object: 'chat.completion', model: 'fixture-model',
        choices: [{ index: 0, message: { role: 'assistant', content: 'Ready' }, finish_reason: 'stop' }] };
    res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify(answer));
  });
  await new Promise((done, reject) => server.once('error', reject).listen(0, address, done));
  try {
    await deploy(pair, node, 'https://' + new URL(pair.agent.origin).hostname + ':' + server.address().port + '/v1');
  } finally { server.close(); }
}
