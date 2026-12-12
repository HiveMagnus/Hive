import assert from 'node:assert/strict';
import { anotherAgent, call, installPair, joinAgent, scopedReads } from './split-harness.mjs';

const [, , output, version, address] = process.argv;
const options = { output, version, address };
const first = await installPair(options);
const { ops } = first;
const second = await joinAgent(options, ops, anotherAgent(options, ops, 'second.example.com', 19444));
const third = await joinAgent(options, ops, anotherAgent(options, ops, 'third.example.com', 19445));
assert.equal(new Set([first, second, third].map(pair => pair.agent.id)).size, 3);

const paths = { hivemem: '/api/hivemem/agents', emberpath: '/api/emberpath/auth/me', hiveskills: '/api/hiveskills/admin/skills' };
for (const [product, path] of Object.entries(paths)) {
  const headers = { Authorization: 'Bearer ' + first.session.tokens[product] };
  // Require the identical token to still work on its issuer's target while
  // both sibling servers reject it. An expired token cannot pass this test.
  await call(first.agent, path, { headers });
  for (const sibling of [second, third]) {
    await call(sibling.agent, path, { headers, expected: [401, 403] });
  }
}
assert.equal(JSON.parse(second.agent.hive('leave', '--yes')).status, 'left');
await second.session.expectDenied();
for (const { agent } of [first, third]) {
  assert.equal(JSON.parse(agent.hive('link', 'status')).status, 'active');
  await scopedReads(ops, agent);
}
console.log('Three-way audience isolation and independent leave passed');
