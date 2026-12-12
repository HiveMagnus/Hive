// Approve only the Agent key just generated for the isolated split rehearsal.
import { readFileSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { call, credentials } from './split-harness.mjs';

const [, , output, controller, version] = process.argv;
function site(name) {
  const config = join(output, name + '.json');
  const data = JSON.parse(readFileSync(config));
  return { id: data.installation, config, directory: data.hosts[data.console.host].directory,
    ca: join(output, 'tls', name === 'ops' ? 'console.crt' : 'agents.crt'), origin: data.origin };
}
const ops = site('ops'), agent = site('agents');
function hive(site, ...args) {
  const result = spawnSync('./hive.sh', [...args, '--release', version, '--config', site.config, '--non-interactive'],
    { cwd: controller, encoding: 'utf8', timeout: 120000 });
  if (result.status !== 0) throw new Error('Split ' + args[0] + ' failed');
  return JSON.parse(result.stdout);
}
const login = await call(ops, '/api/oathweave/auth/login', { method: 'POST', data: credentials(ops) });
const operatorFile = join(output, 'operator.token'), tokenFile = join(output, 'join.token');
writeFileSync(operatorFile, login.body.accessToken, { mode: 0o600, flag: 'wx' });
const manage = (...args) => hive(ops, 'agent-servers', ...args, '--operator-token-file', operatorFile);
writeFileSync(tokenFile, manage('token').token, { mode: 0o600, flag: 'wx' });
const pending = hive(agent, 'join', '--join-token-file', tokenFile, '--agent-ca-file', agent.ca);
if (pending.status !== 'pending' || pending.serverId !== agent.id) throw new Error('Unexpected pending installation');
if (manage('approve', agent.id, pending.keyFingerprint).status !== 'active') throw new Error('Failed to approve the new link');
if (hive(agent, 'link', 'status').status !== 'active') throw new Error('Agent did not confirm the link');
