import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { agentServerOperation } from './ops-agent-servers.mjs';

const operatorToken = 'fixture.ops.operator';
const fingerprint = '0123:4567:89ab:cdef';
const withCa = (work) => {
  const certificate = join(work, 'fixture.pem');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'ed25519', '-nodes', '-days', '1', '-subj', '/CN=agents.example.com',
    '-keyout', join(work, 'fixture-key.pem'), '-out', certificate], { stdio: 'ignore' });
  return readFileSync(certificate, 'utf8');
};
const linked = (id, ca, status = 'active') => ({ id, ca, status, linkProtocol: 1, keyFingerprint: fingerprint,
  origin: `https://${id}.example.com`, products: ['hivemem'] });

test('Ops approval sends only the verified key fingerprint and creates its Registry projection', async () => {
  const work = mkdtempSync(join(tmpdir(), 'ops-agent-cli-'));
  try {
    const ca = withCa(work);
    const request = { operation: 'approve', id: 'agents-1', fingerprint, operatorToken };
    const result = await agentServerOperation(request, async (url, init) => {
      assert.equal(url, 'https://oathweave:4200/api/v1/installations/agents-1/approve');
      assert.equal(init.redirect, 'error');
      assert.equal(init.method, 'POST');
      assert.equal(init.headers.authorization, 'Bearer ' + operatorToken);
      assert.deepEqual(JSON.parse(init.body), { keyFingerprint: fingerprint });
      return Response.json(linked('agents-1', ca));
    });
    assert.deepEqual(result.output, { id: 'agents-1', status: 'active', keyFingerprint: fingerprint });
    assert.match(result.records[0].record.trust, /^sha256:[a-f0-9]{64}$/);
    await assert.rejects(agentServerOperation({ ...request, fingerprint: '' }, () => assert.fail('Invalid approval reached Oathweave')), /fingerprint/);
    await assert.rejects(agentServerOperation(request, () => Response.json(linked('agents-2', ca))), /different Agent server/);
  } finally { rmSync(work, { recursive: true, force: true }); }
});

test('Ops reconciliation validates all pages and projects revoked links as terminal Registry records', async () => {
  const work = mkdtempSync(join(tmpdir(), 'ops-agent-cli-'));
  try {
    const ca = withCa(work);
    const first = linked('agents-1', ca, 'suspended');
    const second = linked('agents-2', ca, 'revoked');
    const operation = { operation: 'reconcile', operatorToken };
    const requested = [];
    const result = await agentServerOperation(operation, async (url) => {
      const cursor = new URL(url).searchParams.get('cursor');
      requested.push(cursor);
      return Response.json(cursor ? { nextCursor: null, data: [second] } : { nextCursor: first.id, data: [first] });
    });
    assert.deepEqual(requested, [null, 'agents-1']);
    assert.deepEqual(result.output, { reconciled: 2 });
    assert.deepEqual(result.records.map(({ id, record }) => [id, record.status]), [['agents-1', 'suspended'], ['agents-2', 'left']]);
    await assert.rejects(agentServerOperation(operation, (url) => new URL(url).search
      ? Response.json({ error: { code: 'oops' } }, { status: 503 })
      : Response.json({ nextCursor: first.id, data: [first] })), /HTTP 503/);
  } finally { rmSync(work, { recursive: true, force: true }); }
});

test('access mode requires an exact server and updates only its Oathweave grant mode', async () => {
  for (const accessMode of ['explicit', 'tenant-wide']) {
    const input = { operation: 'access-mode', operatorToken, id: 'agents-one', accessMode };
    const answer = await agentServerOperation(input, async (url, options) => {
      assert.equal(new URL(url).pathname, '/api/v1/installations/agents-one/access-mode');
      assert.equal(options.method, 'PUT');
      assert.deepEqual(JSON.parse(options.body), { accessMode });
      return new Response(null, { status: 204 });
    });
    assert.deepEqual(answer, { output: { id: input.id, accessMode }, records: [] });
    await assert.rejects(agentServerOperation({ ...input, accessMode: 'all' }), /explicit/);
    await assert.rejects(agentServerOperation({ ...input, id: '../other' }), /Agent server ID/);
  }
});
