// Disposable single-runner fixture. The caller owns cleanup and supplies names that
// resolve from both the runner and its containers to the private listener address.
import { spawnSync } from 'node:child_process';
import { randomBytes, createHash } from 'node:crypto';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { request } from 'node:https';
import { join, resolve } from 'node:path';
import { isIPv4 } from 'node:net';
import { parseEnv } from 'node:util';

const root = resolve(import.meta.dirname, '../..');
const nonce = () => randomBytes(32).toString('base64url');
const save = (file, data) => writeFileSync(file, data, { mode: 0o600, flag: 'wx' });
const read = file => readFileSync(file, 'utf8');
const claims = token => JSON.parse(Buffer.from(token.split('.')[1], 'base64url'));
function check(ok, message) { if (!ok) throw new Error(message); }

// Never include subprocess buffers, request bodies or response bodies in an exception.
function run(command, args, cwd = root, input) {
  const child = spawnSync(command, args, { cwd, input, encoding: 'utf8', timeout: 900_000,
    maxBuffer: 16 * 1024 * 1024, env: { ...process.env, HIVE_SETUP_LOCAL: 'no' } });
  if (child.status !== 0 && args[0] === 'join' && /HTTP 409\b/.test(child.stderr)) throw new Error('Join refused by Ops with HTTP 409');
  check(child.status === 0, `${command.split('/').pop()} ${args[0]} failed (exit ${child.status})`);
  return child.stdout.trim();
}

export function call(site, path, { method = 'GET', data, headers = {}, expected = 200 } = {}) {
  const form = data instanceof URLSearchParams;
  return new Promise((resolve, reject) => {
    const req = request(site.origin + path, { ca: read(site.ca), method, signal: AbortSignal.timeout(30_000),
      headers: { ...(data ? { 'content-type': form ? 'application/x-www-form-urlencoded' : 'application/json' } : {}), ...headers } },
    response => {
      let raw = '';
      response.setEncoding('utf8');
      response.on('data', part => { raw += part; });
      response.on('error', reject);
      response.on('end', () => {
        if (!(Array.isArray(expected) ? expected.includes(response.statusCode) : response.statusCode === expected)) return reject(new Error(`${method} ${path} returned HTTP ${response.statusCode}`));
        try { resolve({ body: raw ? JSON.parse(raw) : null, cookies: response.headers['set-cookie'] ?? [] }); }
        catch { reject(new Error(`Invalid response for ${path}`)); }
      });
    });
    req.on('error', reject);
    req.end(form ? data.toString() : JSON.stringify(data));
  });
}

function checkout(output, version) {
  const dir = join(output, 'controller');
  run('git', ['clone', '--quiet', '--shared', '--no-checkout', '--', root, dir]);
  run('git', ['checkout', '--quiet', '--detach', 'refs/tags/v' + version], dir);
  for (const prefix of ['', 'agents/']) {
    const file = join(dir, 'releases', prefix + version + '.json');
    run('openssl', ['pkeyutl', '-verify', '-pubin', '-inkey', join(root, 'trust/publisher.pub'),
      '-rawin', '-in', file, '-sigfile', file + '.sig']);
    const manifest = JSON.parse(read(file));
    check(manifest.version === version && manifest.kind === (prefix ? 'agents' : 'ops'), 'Incorrect signed release pair');
  }
  return dir;
}

function site(output, controller, version, address, name, port, ops, nativePort) {
  const kind = ops ? 'agents' : 'ops';
  const id = kind + '-' + randomBytes(5).toString('hex');
  const directory = join(output, id);
  const config = directory + '.json', ca = directory + '.crt', key = directory + '.key';
  const origin = `https://${name}:${port}`;
  check(/^[a-z][a-z0-9.-]+$/.test(name), 'Invalid test DNS name');
  run('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '7',
    '-subj', '/CN=' + name, '-addext', 'subjectAltName=DNS:' + name, '-keyout', key, '-out', ca]);
  const release = JSON.parse(read(join(controller, 'releases', ops ? 'agents' : '', version + '.json')));
  const components = Object.fromEntries(release.profiles.core.map(product => {
    const type = release.components[product].kind;
    const entry = { host: 'control' };
    if (type !== 'static-ui') entry.configDirectory = join(directory, 'config', product);
    if (!['static-ui', 'datastore'].includes(type)) entry.envFile = join(directory, 'config', product + '.env');
    return [product, entry];
  }));
  // The fixture runs on a dedicated Docker runner with the default address pools.
  const sources = ['172.16.0.0/12'];
  save(config, JSON.stringify({ schema: 1, kind, installation: id, tenant: ops?.id ?? id, release: version,
    profile: 'core', origin, hosts: { control: { target: 'local', directory, architecture: 'amd64' } }, components,
    console: { host: 'control', bindAddress: address, httpsPort: port, runtimeFile: join(directory, 'config/runtime.json'),
      ...(nativePort && { nativeListeners: [{ component: 'magnus', port: nativePort }] }) },
    bootstrap: { adminUsername: 'admin', adminEmail: 'admin@example.com', certificateFile: ca, privateKeyFile: key,
      ...(!ops && { opsLinkCaFile: ca }) },
    agents: [], inference: [], firewall: { operators: sources, ...(ops ? { ops: sources } : { links: sources }) },
    ...(ops && { ops: { url: ops.origin, installation: ops.id, agentServerId: id, caFile: ops.ca, linkProtocol: release.link.protocol } }),
  }, null, 2));
  function hive(...args) {
    console.log(kind, args[0]);
    return run('./hive.sh', [...args, '--config', config, '--release', version, '--non-interactive'], controller);
  }
  hive('plan');
  return { id, directory, config, ca, origin, hive };
}

export function prepare({ output, version, agentVersion = version, address, nativePort, opsName = 'ops.example.com', agentName = 'agents.example.com' }) {
  check(process.getuid() !== 0 && /^\/[a-zA-Z0-9_./-]+$/.test(output) && resolve(output) === output, 'Use an unprivileged operator and a new absolute directory');
  check(isIPv4(address) && /^172\.(1[6-9]|2\d|3[01])\.\d+\.\d+$/.test(address) && opsName !== agentName && !opsName.endsWith('.') && !agentName.endsWith('.'), 'Use the private Docker bridge address and distinct DNS names');
  check(/^4\.\d+\.\d+$/.test(version), 'Expected a published Hive 4 version');
  mkdirSync(output, { mode: 0o700 });
  const controller = checkout(output, version);
  const ops = site(output, controller, version, address, opsName, 18443, null, nativePort);
  let agentController = controller;
  if (agentVersion !== version) {
    const previous = join(output, 'previous');
    mkdirSync(previous, { mode: 0o700 });
    agentController = checkout(previous, agentVersion);
  }
  const agent = site(output, agentController, agentVersion, address, agentName, 19443, ops);
  return { ops, agent };
}

export function credentials(ops) {
  const env = parseEnv(read(join(ops.directory, 'config/initial-credentials.env')));
  return { username: env.SEED_ADMIN_USERNAME, password: env.SEED_ADMIN_PASSWORD };
}

export async function scopedReads(ops, agent) {
  const headers = { Origin: ops.origin, 'X-Oathweave-Browser': 'true' };
  const login = await call(ops, '/api/oathweave/auth/login', { method: 'POST', headers, data: credentials(ops) });
  const session = login.cookies.find(value => value.startsWith('__Host-oathweave_sso='));
  check(session && !/;\s*domain=/i.test(session), 'Expected a host-only Ops session');
  const verifier = nonce(), state = nonce();
  const clientId = JSON.parse(read(join(agent.directory, 'config/runtime.json'))).identity.clients.emberpath;
  const redirectUri = agent.origin + '/auth/callback';
  const authorization = { clientId, redirectUri, responseType: 'code', scope: 'openid profile', nonce: nonce(), state,
    codeChallenge: createHash('sha256').update(verifier).digest('base64url'), codeChallengeMethod: 'S256' };
  const { body } = await call(ops, '/api/oathweave/oauth/authorize', {
    method: 'POST', headers: { ...headers, Cookie: session.split(';')[0] }, data: authorization,
  });
  check(body.state === state && body.iss === ops.origin + '/api/oathweave' && body.code, 'Invalid Ops authorization');
  const exchange = async fields => {
    const response = await call(agent, '/api/oathweave/oauth/token', { method: 'POST', headers: { Origin: agent.origin },
      data: new URLSearchParams({ client_id: clientId, ...fields }) });
    check(!response.cookies.some(value => value.startsWith('__Host-oathweave_sso=')), 'Agent received Ops session cookie');
    check(response.body.refresh_token, 'Missing rotating refresh grant');
    const { iat, exp } = claims(response.body.access_token);
    check(Number.isInteger(iat) && Number.isInteger(exp) && exp > iat && exp - iat <= 900, 'Unexpected access token lifetime');
    return response.body;
  };
  let grant = await exchange({ grant_type: 'authorization_code', code: body.code, code_verifier: verifier, redirect_uri: redirectUri });
  const tokens = {};
  for (const [product, path] of Object.entries({ emberpath: '/api/emberpath/auth/me', hivemem: '/api/hivemem/agents', hiveskills: '/api/hiveskills/admin/skills' })) {
    const audience = product + '@' + agent.id;
    grant = await exchange({ grant_type: 'refresh_token', refresh_token: grant.refresh_token, audience });
    check(claims(grant.access_token).aud === audience, 'Incorrect Agent audience');
    await call(agent, path, { headers: { Authorization: 'Bearer ' + grant.access_token } });
    tokens[product] = grant.access_token;
    console.log(product, 'scoped read passed');
  }
  async function expectDenied() {
    await call(agent, '/api/oathweave/oauth/token', { method: 'POST', headers: { Origin: agent.origin }, expected: [400, 401, 403],
      data: new URLSearchParams({ client_id: clientId, grant_type: 'refresh_token', refresh_token: grant.refresh_token,
        audience: 'hivemem@' + agent.id }) });
    const denied = await call(ops, '/api/oathweave/oauth/authorize', { method: 'POST', expected: [400, 401, 403],
      headers: { ...headers, Cookie: session.split(';')[0] }, data: { ...authorization, state: nonce(), nonce: nonce(),
        codeChallenge: createHash('sha256').update(nonce()).digest('base64url') } });
    check(!denied.body?.code, 'An inactive Agent received an authorization code');
  }
  return { tokens, grant, clientId, expectDenied };
}

export async function installPair(options) {
  const { ops, agent } = prepare(options);
  ops.hive('init', '--yes');
  ops.hive('install', '--yes');
  return joinAgent(options, ops, agent);
}

export async function joinAgent(options, ops, agent) {
  const login = await call(ops, '/api/oathweave/auth/login', { method: 'POST', data: credentials(ops) });
  const operator = login.body.accessToken;
  check(operator, 'Missing operator access token');
  const operatorFile = join(options.output, agent.id + '.operator.token');
  save(operatorFile, operator);
  const manage = (...args) => JSON.parse(ops.hive('agent-servers', ...args, '--operator-token-file', operatorFile));
  const file = join(options.output, agent.id + '.join.token');
  save(file, manage('token').token);
  const pending = JSON.parse(agent.hive('join', '--join-token-file', file, '--agent-ca-file', agent.ca));
  check(pending.status === 'pending' && pending.serverId === agent.id &&
    /^(?:[a-f0-9]{4}:){3}[a-f0-9]{4}$|^[a-f0-9]{64}$/.test(pending.keyFingerprint), 'Unexpected join receipt');
  check(manage('approve', agent.id, pending.keyFingerprint).status === 'active', 'Approval failed');
  check(JSON.parse(agent.hive('link', 'status')).status === 'active', 'Agent did not confirm approval');
  const headers = { Authorization: 'Bearer ' + operator };
  const role = await call(ops, '/api/oathweave/roles', { method: 'POST', headers, expected: 201,
    data: { name: 'SPLIT_' + agent.id.split('-').at(-1).toUpperCase(), label: 'Agent fixture', permissions: ['router:providers:read', 'hivemem:admin:all', 'hiveskills:admin'] } });
  await call(ops, '/api/oathweave/installations/' + agent.id + '/roles', { method: 'PUT', headers, expected: 204,
    data: { userId: claims(operator).sub, roleId: role.body.role.id } });
  agent.hive('init', '--yes');
  agent.hive('install', '--yes');
  ops.hive('doctor');
  agent.hive('doctor');
  return { ops, agent, manage, session: await scopedReads(ops, agent) };
}

export function anotherAgent(options, ops, name, port) {
  return site(options.output, join(options.output, 'controller'), options.version, options.address, name, port, ops);
}
