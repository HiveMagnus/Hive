import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';
import { installPair } from './split-harness.mjs';

function run(command, ...args) {
  try {
    return execFileSync(command, args, { encoding: 'utf8', timeout: 180_000, stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  } catch {
    throw new Error(command + ' failed during the Ops outage test');
  }
}

export async function outage({ ops, agent }) {
  const compose = (site, ...args) => run('docker', 'compose', '-f', join(site.directory, 'compose.json'), ...args);
  const timer = 'hive-agent-registry-' + createHash('sha256').update(agent.id + '-control').digest('hex').slice(0, 16);
  const revision = () => {
    const result = JSON.parse(compose(ops, 'exec', '-T', 'hive-registry', 'node', '/app/dist/cli.js', 'request', 'GET',
      '/v1/agent-servers/' + agent.id + '/installation', 'read'));
    return result.link.applied.sync;
  };
  const healthy = () => {
    const services = compose(agent, 'ps', '--all', '--format', 'json').split('\n').flatMap(row => JSON.parse(row));
    assert.equal(services.length, 6);
    for (const service of services) assert.equal(service.Health, 'healthy', service.Service);
  };
  const before = revision();
  assert(Number.isSafeInteger(before));
  assert.equal(run('systemctl', 'is-active', timer + '.timer'), 'active');
  const outbox = join(agent.directory, 'config/agent-link/outbox');
  const desired = join(outbox, 'desired.json');
  assert(!existsSync(desired));
  try {
    compose(ops, 'stop');
    assert.equal(compose(ops, 'ps', '--status', 'running', '-q'), '');
    healthy();
    assert.equal(JSON.parse(agent.hive('link', 'sync')).status, 'queued');
    assert(existsSync(desired));
    healthy();
  } finally {
    compose(ops, 'start');
  }
  // Only the installed timer may deliver the retained snapshot.
  const deadline = Date.now() + 240_000;
  do {
    const drained = !existsSync(desired) && !readdirSync(outbox).some(name => /^\d+-/.test(name));
    if (drained && revision() > before) {
      assert.equal(run('systemctl', 'show', timer + '.service', '-p', 'Result', '--value'), 'success');
      healthy();
      console.log('Ops recovery advanced the Agent sync revision through the installed timer');
      return;
    }
    await delay(5000);
  } while (Date.now() < deadline);
  throw new Error('Agent outbox did not drain after Ops returned');
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [, , output, version, address] = process.argv;
  await outage(await installPair({ output, version, address }));
}
