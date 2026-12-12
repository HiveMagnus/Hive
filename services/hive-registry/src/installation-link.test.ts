import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { createServer } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  createLinkJoinToken, linkCertificateSha256, readLinkRequestHeaders, verifyLinkJoinRequest, verifyLinkRequest,
  type LinkJoinRequest,
} from '@hivemagnus/hive-common/link';
import { joinAgentServer, readAgentLinkStatus, linkHttpFailure, linkTransportMessage } from './installation-link.js';

test('an Agent join pins Ops TLS, preserves its private credentials on retry, and authenticates link reads', async () => {
  const work = mkdtempSync(join(tmpdir(), 'hive-agent-link-'));
  const keyPath = join(work, 'tls.key');
  const certificates = join(work, 'tls.pem');
  const state = join(work, 'state');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=localhost',
    '-addext', 'subjectAltName=DNS:localhost', '-keyout', keyPath, '-out', certificates], { stdio: 'ignore' });
  const ca = readFileSync(certificates, 'utf8');
  const registered: LinkJoinRequest[] = [];
  let origin = '';
  let approved = false;
  let foreign = false;
  const server = createServer({ key: readFileSync(keyPath), cert: ca }, async (req, res) => {
    const send = (status: number, value: object) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(value));
    };
    if (req.url === '/api/oathweave/installations/join') {
      const chunks: Uint8Array[] = [];
      for await (const chunk of req) chunks.push(chunk);
      const proof = verifyLinkJoinRequest(JSON.parse(Buffer.concat(chunks).toString()));
      if (!proof.ok) { send(400, {}); return; }
      registered.push(proof.request);
      // The first request is committed before its response is lost. The token is then spent.
      if (registered.length === 1) res.destroy();
      else send(401, {});
      return;
    }
    const headers = readLinkRequestHeaders(new Headers(Object.entries(req.headers).flatMap<[string, string]>(([key, value]) =>
      value === undefined ? [] : [[key, Array.isArray(value) ? value.join(',') : value]])));
    const link = registered.at(-1);
    if (req.url !== '/api/oathweave/installations/self' || !headers.ok || !link ||
        !verifyLinkRequest({ headers: headers.value, publicKey: link.publicKey, expectedServerId: link.serverId,
          audience: origin, method: 'GET', pathWithQuery: '/installations/self' }).ok) {
      send(403, {});
      return;
    }
    if (!approved) {
      send(202, { id: link.serverId, keyId: headers.value.keyId, status: 'pending' });
      return;
    }
    const issuer = foreign ? 'https://foreign.example.com' : origin + '/api/oathweave';
    send(200, {
      linkProtocol: 1, serverId: link.serverId, issuer,
      endpoints: { token: issuer + '/oauth/token', jwks: issuer + '/oauth/jwks', userinfo: issuer + '/oauth/userinfo' },
      audiences: { hivemem: 'hivemem@fixture-agent' }, clientIds: { hivemem: 'fixture-agent_hivemem' },
      registry: { recordId: 'fixture-agent', url: origin + '/api/registry' },
    });
  });
  try {
    await new Promise<void>((resolve) => { server.listen(0, resolve); });
    const address = server.address();
    assert(address && typeof address === 'object');
    origin = `https://localhost:${address.port}`;
    const settings = { serverId: 'fixture-agent', opsOrigin: origin, origin: 'https://agents.example.com', ca, opsCa: ca, products: ['hivemem'] as ['hivemem'] };
    const bad = createLinkJoinToken({ origin, caSha256: '0'.repeat(64) });
    await assert.rejects(joinAgentServer(state, settings, bad), /Expected CA SHA-256 0{64}/);
    assert.match(linkTransportMessage({ code: 'DEPTH_ZERO_SELF_SIGNED_CERT' }, ca), new RegExp(linkCertificateSha256(ca)));
    await assert.rejects(joinAgentServer(state, { ...settings, opsOrigin: 'https://other.example.com' }, bad), /Confirm the tenant/);
    assert.equal(existsSync(state), false);

    const good = createLinkJoinToken({ origin, caSha256: linkCertificateSha256(ca) });
    const pending = await joinAgentServer(state, settings, good);
    assert.equal(pending.status, 'pending');
    assert.equal(statSync(join(state, 'agent-link.json')).mode & 0o777, 0o600);
    assert.deepEqual(await joinAgentServer(state, settings, good), pending);
    assert.equal(registered.length, 2);
    assert.equal(registered[0]?.publicKey, registered[1]?.publicKey);
    assert.deepEqual(registered[0]?.clientSecretHashes, registered[1]?.clientSecretHashes);
    assert.notEqual(registered[0]?.proof.nonce, registered[1]?.proof.nonce);
    const persisted = JSON.parse(readFileSync(join(state, 'agent-link.json'), 'utf8')) as { privateKey: string; clientSecrets: Record<string, string> };
    assert(!JSON.stringify(registered).includes(persisted.privateKey));
    assert(!JSON.stringify(registered).includes(persisted.clientSecrets.hivemem!));
    assert(!JSON.stringify(persisted).includes(good));
    assert.deepEqual(await readAgentLinkStatus(state), pending);
    approved = true;
    assert.deepEqual(await readAgentLinkStatus(state), { ...pending, status: 'active' });
    foreign = true;
    await assert.rejects(readAgentLinkStatus(state), /does not match/);
  } finally {
    await new Promise<void>((resolve) => { server.close(() => resolve()); });
    rmSync(work, { recursive: true, force: true });
  }
});

test('link failures name the next step without including the transport diagnostic', () => {
  for (const [code, pattern] of [
    ['ENOTFOUND', /DNS/], ['EAI_AGAIN', /DNS/], ['ECONNREFUSED', /listener/],
    ['ETIMEDOUT', /timed out/], ['ABORT_ERR', /timed out/], ['CERT_HAS_EXPIRED', /renew/],
    ['ERR_TLS_CERT_ALTNAME_INVALID', /origin/], ['UNABLE_TO_VERIFY_LEAF_SIGNATURE', /public CA/],
    ['unknown', /link files/],
  ] as const) {
    const message = linkTransportMessage(Object.assign(new Error('private-fixture'), { code }));
    assert.match(message, pattern);
    assert.doesNotMatch(message, /private-fixture/);
  }
  for (const [status, pattern] of [
    [202, /pending/], [400, /product selection/], [401, /suspended.*revocation/],
    [403, /tenant/], [404, /agent-servers list.*agent-servers reconcile/], [409, /unique ID/],
    [413, /too large/], [429, /Wait/], [503, /doctor/],
  ] as const) assert.match(linkHttpFailure(status).message, pattern);
  assert.match(linkHttpFailure(401, true).message, /expired or already used.*agent-servers token/);
});
