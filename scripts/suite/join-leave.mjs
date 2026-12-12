import assert from 'node:assert/strict';
import { join } from 'node:path';
import { readFileSync, writeFileSync } from 'node:fs';
import { anotherAgent, installPair, joinAgent, scopedReads } from './split-harness.mjs';

const [, , output, version, address] = process.argv;
const options = { output, version, address };
const first = await installPair(options);
const { ops, agent, manage } = first;
assert.equal(manage('suspend', agent.id).status, 'suspended');
await first.session.expectDenied();
assert.equal(manage('resume', agent.id).status, 'active');
const resumed = await scopedReads(ops, agent);
assert.equal(manage('revoke', agent.id).status, 'revoked');
await resumed.expectDenied();

const name = new URL(agent.origin).hostname;
const second = await joinAgent(options, ops, anotherAgent(options, ops, name, 19444));
assert.notEqual(second.agent.id, agent.id);
assert.equal(JSON.parse(second.agent.hive('leave', '--yes')).status, 'left');
await second.session.expectDenied();
second.manage('reconcile');

// Try the retired ID at a fresh origin with a fresh key. A collision on the
// old origin or a spent token would not establish permanent ID retirement.
const replacement = anotherAgent(options, ops, name, 19445);
const config = JSON.parse(readFileSync(replacement.config, 'utf8'));
config.installation = config.ops.agentServerId = second.agent.id;
writeFileSync(replacement.config, JSON.stringify(config));
const token = join(output, 'retired.token');
writeFileSync(token, second.manage('token').token, { mode: 0o600, flag: 'wx' });
assert.throws(() => replacement.hive('join', '--join-token-file', token, '--agent-ca-file', replacement.ca),
  /Join refused by Ops with HTTP 409/);
const third = await joinAgent(options, ops, anotherAgent(options, ops, name, 19446));
assert(![agent.id, second.agent.id].includes(third.agent.id));
console.log('Suspend, resume, revocation, leave and fresh registration passed');
