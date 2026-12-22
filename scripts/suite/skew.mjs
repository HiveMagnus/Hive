// Exercise adjacent published versions, then a private incompatible link contract.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { installPair } from './split-harness.mjs';

const [, , output, version, address] = process.argv;
assert.match(version, /^4\.\d+\.\d+$/);
const previous = execFileSync('bash', ['scripts/release/upgrade-pair.sh', '--to', version],
  { encoding: 'utf8' }).trim().split(' ')[0];
const agentVersion = process.argv[5] ?? previous;
assert.equal(agentVersion, previous, 'Test the preceding eligible release');
assert.match(agentVersion, /^4\.\d+\.\d+$/);
assert.notEqual(agentVersion, version);
const { agent } = await installPair({ output, version, agentVersion, address });
const root = resolve(import.meta.dirname, '../..');
const source = JSON.parse(readFileSync(join(output, 'controller/releases/agents', version + '.json')));
const peer = JSON.parse(readFileSync(agent.config)).ops.linkProtocol;
const unsupported = peer === 65535 ? 65534 : peer + 1;
source.link.protocol = unsupported;
source.link.accepts = [unsupported];
source.controllerSHA256 = execFileSync('bash', ['-c', 'source scripts/suite/controller.sh; HIVE_ROOT=$PWD hive_controller_digest'],
  { cwd: root, encoding: 'utf8' }).trim();
const manifest = join(output, 'incompatible.json'), key = join(output, 'test.key'), trust = join(output, 'test.pub');
writeFileSync(manifest, JSON.stringify(source), { flag: 'wx', mode: 0o600 });
execFileSync('openssl', ['genpkey', '-algorithm', 'ED25519', '-out', key]);
execFileSync('openssl', ['pkey', '-in', key, '-pubout', '-out', trust]);
execFileSync('openssl', ['pkeyutl', '-sign', '-inkey', key, '-rawin', '-in', manifest, '-out', manifest + '.sig']);
const result = spawnSync('./hive.sh', ['plan', '--config', agent.config, '--manifest', manifest,
  '--trust-key', trust, '--non-interactive'], { cwd: root, encoding: 'utf8', timeout: 30000 });
assert.equal(result.status, 1);
assert(result.stderr.includes(`Agent link protocol ${unsupported} does not accept Ops protocol ${peer}`),
  'Plan must identify the two incompatible protocols');
console.log('Adjacent releases accepted and incompatible protocol refused');
