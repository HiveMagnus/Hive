import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentRegistryOutbox } from './agent-outbox.js';

test('Registry outbox preserves a lost report, a restored counter, and an advancing link epoch', async () => {
  const root = mkdtempSync(join(tmpdir(), 'hive-agent-outbox-'));
  const directory = join(root, 'outbox');
  try {
    const outbox = new AgentRegistryOutbox(directory);
    const item = { kind: 'setup-create-agent' as const, body: { status: 'done' } };
    assert.throws(() => outbox.enqueue([item]), /has not read/);
    outbox.reconcile(1, 0);
    assert.deepEqual(outbox.enqueue([item]), [1]);
    const offline = await outbox.flush(async () => { throw new Error('connection lost after applying the write'); });
    assert.deepEqual(offline, { remaining: 1, held: 'unreachable' });
    assert.ok(readdirSync(directory).includes('1-setup-create-agent.json'));

    const recovered = new AgentRegistryOutbox(directory);
    // The remote record also contains mutations newer than this restored local counter.
    recovered.reconcile(1, 8);
    assert.deepEqual(recovered.enqueue([item]), [9]);
    const delivered: number[] = [];
    assert.deepEqual(await recovered.flush(async (method, path, payload) => {
      assert.equal(method, 'PUT');
      assert.equal(path, 'setup/items/create-agent');
      const { revision, epoch } = JSON.parse(payload) as { revision: number; epoch: number };
      assert.equal(epoch, 1);
      delivered.push(revision);
      return revision === 1 ? Response.json({ error: { code: 'stale_revision', applied: 8 } }, { status: 409 })
        : Response.json({ schema: 1, acknowledged: revision });
    }), { remaining: 0 });
    assert.deepEqual(delivered, [1, 9]);

    assert.deepEqual(recovered.enqueue([item]), [10]);
    recovered.reconcile(2, 0);
    assert.throws(() => recovered.reconcile(1, 80), /older/);
    assert.equal(readdirSync(directory).includes('10-setup-create-agent.json'), false);
    assert.deepEqual(recovered.enqueue([item]), [1]);
    assert.deepEqual(await recovered.flush(async () => Response.json({ schema: 1, acknowledged: 0 })),
      { remaining: 1, held: 'invalid_acknowledgement' });
    assert.deepEqual(await recovered.flush(async () => Response.json({ error: { code: 'link_epoch_mismatch' } }, { status: 409 })),
      { remaining: 1, held: 'link_epoch_mismatch' });
    assert.ok(readdirSync(directory).includes('1-setup-create-agent.json'));
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('the latest local snapshot survives a restart before the initial Registry read', async () => {
  const root = mkdtempSync(join(tmpdir(), 'hive-agent-outbox-'));
  try {
    const outbox = new AgentRegistryOutbox(root);
    assert.equal(outbox.hasPending(), false);
    outbox.saveDesired([{ kind: 'setup-create-agent', body: { status: 'pending' } }]);
    outbox.saveDesired([{ kind: 'setup-create-agent', body: { status: 'done' } }]);
    const next = new AgentRegistryOutbox(root);
    assert.equal(next.hasPending(), true);
    assert.throws(() => next.stageDesired(), /has not read/);
    next.reconcile(4, 24);
    next.stageDesired();
    assert.deepEqual(await next.flush(async (_method, _path, request) => {
      assert.deepEqual(JSON.parse(request), { epoch: 4, revision: 25, status: 'done' });
      return Response.json({ schema: 1, acknowledged: 25 });
    }), { remaining: 0 });
    assert.deepEqual(readdirSync(root), ['counter.json']);
    assert.equal(next.hasPending(), false);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('Registry outbox recovers a file written before its counter and rejects queued credential fields', () => {
  const root = mkdtempSync(join(tmpdir(), 'hive-agent-outbox-'));
  try {
    const outbox = new AgentRegistryOutbox(root);
    outbox.reconcile(1, 0);
    writeFileSync(join(root, '1-setup-create-agent.json'), '{"epoch":1,"revision":1,"status":"done"}', { mode: 0o600 });
    assert.throws(() => outbox.enqueue([{ kind: 'setup-create-agent', body: { token: 'fixture-secret-value' } }]), /refuses credential/);
    assert.deepEqual(outbox.enqueue([{ kind: 'setup-create-agent', body: { status: 'done' } }]), [2]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});
