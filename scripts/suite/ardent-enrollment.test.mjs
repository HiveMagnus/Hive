import { test } from 'node:test';
import assert from 'node:assert/strict';
import { assertFreshArdentReview, assertLinkedBinding } from './ardent-enrollment.mjs';

const fresh = () => ({ freshInstallation: true, initializerSHA256: 'a'.repeat(64),
  owner: { username: 'operator', uid: 1001, profileCount: 0, processes: ['systemd', '(sd-pam)', 'dbus-daemon'] },
  counts: { commands: 0, leases: 0, participantWork: 0, schedulerDefinitions: 0 },
  apiProcesses: [{ pid: 1, ppid: 0, name: 'docker-init' }, { pid: 6, ppid: 1, name: 'MainThread' }],
  gatewayProcesses: null });

test('permits only the empty, freshly initialized node and its idle native owner', () => {
  assert.doesNotThrow(() => assertFreshArdentReview(fresh()));
  const review = fresh(); review.gatewayProcesses = review.apiProcesses;
  assert.doesNotThrow(() => assertFreshArdentReview(review));
});
test('refuses every kind of existing command and participant history', () => {
  for (const key of Object.keys(fresh().counts)) {
    const review = fresh(); review.counts[key] = 1;
    assert.throws(() => assertFreshArdentReview(review), /independent review/);
  }
  const review = fresh(); review.counts = {};
  assert.throws(() => assertFreshArdentReview(review), /independent review/);
});
test('refuses old profiles, root ownership, running native work and missing initializer evidence', () => {
  for (const change of [r => r.owner.profileCount++, r => r.owner.uid = 0,
    r => r.owner.processes.push('node'), r => r.freshInstallation = false, r => r.initializerSHA256 = '']) {
    const review = fresh(); change(review);
    assert.throws(() => assertFreshArdentReview(review));
  }
});
test('refuses API or gateway descendants, unknown processes and inconsistent process trees', () => {
  for (const key of ['apiProcesses', 'gatewayProcesses']) {
    const review = fresh(); review[key] = [...review.apiProcesses, { pid: 7, ppid: 6, name: 'ssh' }];
    assert.throws(() => assertFreshArdentReview(review), /independent review/);
    review[key] = [{ pid: 1, ppid: 0, name: 'docker-init' }, { pid: 6, ppid: 9, name: 'MainThread' }];
    assert.throws(() => assertFreshArdentReview(review));
  }
});

test('linked scope requires fresh approval of both live keys and the exact active server', () => {
  const now = 1800000000000;
  const sample = {
    input: { issuedAt: now / 1000, linked: { nodeId: 'node', serverId: 'agents', keyId: 'a'.repeat(64),
      linkKey: 'b'.repeat(64), origin: 'https://agent.example.com', opsOrigin: 'https://ops.example.com' } },
    node: { id: 'node', agentServerId: 'agents', hostname: 'agent.example.com', status: 'ONLINE' },
    credential: { nodeId: 'node', status: 'ACTIVE', keyId: 'a'.repeat(64), revokedAt: null, boundFqdn: 'agent.example.com' },
    links: [{ id: 'agents', status: 'active', origin: 'https://agent.example.com', keyId: 'b'.repeat(64) }],
  };
  const verify = ({ input, node, credential, links }) => assertLinkedBinding(input, node, credential, links, now);
  verify(sample);
  for (const change of [r => r.input.issuedAt -= 121, r => r.input.issuedAt += 60, r => r.node.id = 'wrong',
    r => r.node.agentServerId = 'other', r => r.node.status = 'DECOMMISSIONED', r => r.credential.status = 'REVOKED',
    r => r.credential.keyId = 'c'.repeat(64), r => r.links[0].status = 'suspended', r => r.links[0].status = 'revoked',
    r => r.links[0].keyId = 'c'.repeat(64), r => r.links.length = 0, r => r.links.push(r.links[0]),
    r => r.input.linked.opsOrigin = r.input.linked.origin, r => r.links[0].origin = 'https://other.example.com']) {
    const copy = structuredClone(sample);
    change(copy);
    assert.throws(() => verify(copy));
  }
  // A one-machine trial shares the Ops name; no other Agent server may, marked or not.
  const trial = structuredClone(sample);
  trial.input.linked.opsOrigin = 'https://agent.example.com:8443';
  trial.input.linked.serverId = trial.node.agentServerId = trial.links[0].id = 'trial-agents';
  assert.throws(() => verify(trial), /Ops node/);
  trial.input.trial = true;
  verify(trial);
  const marked = structuredClone(sample);
  marked.input.trial = true;
  assert.throws(() => verify(marked), /Unexpected trial/);
});
