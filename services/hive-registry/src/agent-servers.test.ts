// Suite v4: Agent server records in the tenant's one registry. Access and scoping, and proof P3:
// the server side of an Agent server's outbox under duplicated, reordered, stale and partially
// applied syncs, a sync for another installation, and a registry restart in the middle of a sync.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { after, beforeEach, describe, it } from 'node:test';
import { createOathweaveVerifier } from '@hivemagnus/hive-common/oathweave';
import { exportJWK, generateKeyPair, SignJWT, type JWK } from 'jose';
import { createApp } from './app.js';
import { registryInstallationSchema } from './browser-contract.js';
import { agentServerAuthorizer, INSTALLATION_CLAIM, INSTALLATION_WRITE_PERMISSION, INVENTORY_AUDIENCE, INVENTORY_PERMISSION, inventoryAuthorizer } from './identity.js';
import { registryAgentServerListSchema, registryInventorySchema } from './inventory-contract.js';
import { openDatabase, RegistryStore } from './store.js';

const readToken = 'r'.repeat(40);
const writeToken = 'w'.repeat(40);
const issuer = 'https://ops.example.com/api/oathweave';
const digest = (fill: string): string => 'sha256:' + fill.repeat(64);
const image = (id: string, fill: string): string => `registry.example.com/${id}@${digest(fill)}`;
const entry = (id: string, kind = 'application', version = '1.0.0', fill = 'a') => ({
  id, kind, displayName: id.toUpperCase(), description: `Fixture ${id}`,
  links: { repository: null, documentation: null, license: null, licenseSpdx: null },
  consoleSection: null, required: id === 'hive-registry', dependencies: [],
  version: { version, image: image(id, fill), imageDigest: digest(fill), storageFormat: `${id}-v1` },
});
const connection = (id: string) => ({ consolePath: `/${id}`, browserPrefix: `/api/${id}`, nativeApis: {}, internalEndpoints: { [id]: `https://${id}.internal.example.com:8443` } });
const deployed = (id: string, status: 'activating' | 'installed', version = '1.0.0', fill = 'a') => ({ id, inventoryHost: 'agents-host', version, image: image(id, fill), imageDigest: digest(fill), status, connection: connection(id) });
const setupItem = (id: string, status: 'pending' | 'done' | 'skipped' = 'pending') => ({ id, title: `Step ${id}`, status, command: './hive.sh setup', docs: 'deployment/README.md' });

// The Ops installation's own sync, from a suite v4 controller.
const opsSync = {
  schema: 1, phase: 'complete', operation: 'install', actor: 'hive.sh',
  installation: { id: 'ops', origin: 'https://ops.example.com', profile: 'full', kind: 'ops', tenant: 'example' },
  release: { version: '4.0.0', manifestDigest: 'c'.repeat(64), planDigest: 'b'.repeat(64) },
  catalog: [entry('hive-registry', 'application', '1.9.0', 'a'), entry('oathweave', 'application', '2.11.0', 'b'), entry('hivexui', 'static-ui', '0.23.0', 'c')],
  installed: [deployed('hive-registry', 'installed', '1.9.0', 'a'), deployed('oathweave', 'installed', '2.11.0', 'b'), deployed('hivexui', 'installed', '0.23.0', 'c')],
  setup: { items: [setupItem('ops-step')] },
};
const agentCatalog = [entry('emberpath', 'application', '2.15.0', 'd'), entry('hivemem', 'application', '1.16.0', 'e'), entry('hivemem-qdrant', 'datastore', '1.12.0', 'f'), entry('hivexui', 'static-ui', '0.23.0', 'c')];
const agentSync = (id: string, revision: number, phase: 'begin' | 'complete' = 'complete', patch: Record<string, unknown> = {}) => ({
  schema: 1, phase, operation: 'install', actor: 'hive.sh', epoch: 1, revision,
  installation: { id, origin: `https://${id}.example.com`, profile: 'core', kind: 'agents' },
  release: { version: '4.0.0', manifestDigest: 'd'.repeat(64), planDigest: 'e'.repeat(64) },
  catalog: agentCatalog,
  installed: [deployed('emberpath', phase === 'complete' ? 'installed' : 'activating', '2.15.0', 'd'), deployed('hivemem', phase === 'complete' ? 'installed' : 'activating', '1.16.0', 'e')],
  ...patch,
});
const record = (id: string, status = 'active', patch: Record<string, unknown> = {}) => ({ schema: 1, status, origin: `https://${id}.example.com`, linkProtocol: 1, trust: digest('1'), backupKey: digest('2'), ...patch });
const observations = (revision: number, health = 'healthy', epoch = 1) => ({
  schema: 1, epoch, revision,
  hosts: [{ host: 'agents-host', active: true, services: [{ service: 'emberpath', image: image('emberpath', 'd'), runningImage: image('emberpath', 'd'), imageId: digest('9'), imageMatches: true, state: 'running', health }] }],
});

describe('Hive Registry Agent servers', async () => {
  const keys = await generateKeyPair('RS256');
  const jwk: JWK = { ...(await exportJWK(keys.publicKey)), kid: 'fixture', alg: 'RS256', use: 'sig' };
  const verifier = createOathweaveVerifier({ issuer, audience: INVENTORY_AUDIENCE, keys: { keys: [jwk] } });
  const sign = (claims: Record<string, unknown>, subject: string) => new SignJWT(claims).setProtectedHeader({ alg: 'RS256', kid: 'fixture' }).setIssuer(issuer)
    .setAudience(INVENTORY_AUDIENCE).setSubject(subject).setJti(crypto.randomUUID()).setIssuedAt().setExpirationTime('5m').sign(keys.privateKey);
  /** An Agent server's machine client, as the identity service issues it to that server's installer. */
  const machine = (installation: string | undefined, permissions = [INSTALLATION_WRITE_PERMISSION]) =>
    sign({ actorType: 'SERVICE_ACCOUNT', token_type: 'access', clientId: `${installation ?? 'none'}--installer`, permissions, roles: [], ...(installation ? { [INSTALLATION_CLAIM]: installation } : {}) }, `${installation ?? 'none'}--installer`);
  const administrator = (claims: Record<string, unknown> = {}) =>
    sign({ actorType: 'USER', sessionId: 'session-1', clientId: 'hivexui-ops', permissions: [INVENTORY_PERMISSION], roles: ['SUITE_ADMIN'], ...claims }, 'user-1');

  const directories: string[] = [];
  let server: Server | undefined;
  let store: RegistryStore | undefined;
  let base = '';
  let data = '';
  async function start(directory?: string): Promise<void> {
    await stop();
    data = directory ?? mkdtempSync(join(tmpdir(), 'hive-registry-agents-'));
    if (!directory) directories.push(data);
    store = new RegistryStore(openDatabase({ dataDirectory: data, autoMigrate: false, readOnly: false, installation: 'ops' }), 'ops');
    server = createServer(createApp({ store, installation: 'ops', readToken, writeToken, readOnly: false, inventoryAuthorizer: inventoryAuthorizer(verifier), agentServerAuthorizer: agentServerAuthorizer(verifier) }));
    await new Promise<void>((done) => server!.listen(0, '127.0.0.1', done));
    base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  }
  async function stop(): Promise<void> {
    if (server) await new Promise((done) => server!.close(done));
    store?.close();
    server = undefined;
    store = undefined;
  }
  async function call(method: string, path: string, options: { bearer?: string; body?: unknown } = {}) {
    const response = await fetch(base + path, {
      method, headers: { ...(options.bearer ? { Authorization: `Bearer ${options.bearer}` } : {}), 'Content-Type': 'application/json' },
      ...(options.body !== undefined ? { body: JSON.stringify(options.body) } : {}),
    });
    return { status: response.status, body: await response.json() as any };
  }
  const link = async (id: string, status = 'active', patch: Record<string, unknown> = {}) => {
    const response = await call('PUT', `/v1/agent-servers/${id}`, { bearer: writeToken, body: record(id, status, patch) });
    assert.equal(response.status, 200, JSON.stringify(response.body));
    return response;
  };
  const syncAs = async (id: string, body: unknown, as = id) => call('POST', `/v1/agent-servers/${id}/sync`, { bearer: await machine(as), body });
  const history = () => new DatabaseSync(join(data, 'registry.sqlite'), { readOnly: true });
  const count = (sql: string, ...values: Array<string | number | null>): number => {
    const db = history();
    try { return (db.prepare(sql).get(...values) as { count: number }).count; } finally { db.close(); }
  };
  const agentHistory = (id: string): number => count('SELECT count(*) AS count FROM history WHERE installation_id = ?', id);
  const ownReads = async () => {
    const reads: Record<string, unknown> = {};
    for (const path of ['/v1/installation', '/v1/products', '/v1/products?installed=true', '/v1/products/hivexui', '/v1/products/hivexui/connection', '/v1/inventory'])
      for (const bearer of [undefined, readToken]) reads[`${bearer ? 'read' : 'public'} ${path}`] = (await call('GET', path, bearer ? { bearer } : {})).body;
    return reads;
  };

  beforeEach(async () => {
    await start();
    assert.equal((await call('POST', '/v1/sync', { bearer: writeToken, body: opsSync })).status, 200);
  });
  after(async () => {
    await stop();
    for (const directory of directories) rmSync(directory, { recursive: true, force: true });
  });

  describe('access', () => {
    it('lists Agent servers for the shared credentials and an administrator, never anonymously or for an Agent server', async () => {
      await link('agents-1');
      await link('agents-2', 'pending');
      assert.equal((await call('GET', '/v1/agent-servers')).status, 401);
      for (const bearer of [readToken, writeToken, await administrator()]) {
        const response = await call('GET', '/v1/agent-servers', { bearer });
        assert.equal(response.status, 200);
        const list = registryAgentServerListSchema.parse(response.body);
        assert.equal(list.tenant, 'example');
        assert.deepEqual(list.agentServers.map((server) => [server.id, server.status]), [['agents-1', 'active'], ['agents-2', 'pending']]);
      }
      assert.deepEqual((await call('GET', '/v1/agent-servers?status=pending', { bearer: readToken })).body.agentServers.map((server: { id: string }) => server.id), ['agents-2']);
      assert.equal((await call('GET', '/v1/agent-servers?status=revoked', { bearer: readToken })).status, 422);
      const own = await call('GET', '/v1/agent-servers', { bearer: await machine('agents-1') });
      assert.equal(own.status, 403);
      assert.equal(own.body.error.code, 'wrong_installation');
      assert.equal((await call('GET', '/v1/agent-servers', { bearer: await administrator({ permissions: [] }) })).status, 403);
    });
    it('lets only the Ops controller write a record, and never for the registry\'s own installation', async () => {
      for (const bearer of [readToken, await administrator(), await machine('agents-1')]) {
        const response = await call('PUT', '/v1/agent-servers/agents-1', { bearer, body: record('agents-1') });
        assert.equal(response.status, 403, bearer);
      }
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1', { body: record('agents-1') })).status, 401);
      assert.equal((await call('PUT', '/v1/agent-servers/ops', { bearer: writeToken, body: record('ops') })).status, 409);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1', { bearer: writeToken, body: { ...record('agents-1'), trust: 'not-a-fingerprint' } })).status, 422);
      assert.equal((await call('PUT', '/v1/agent-servers/agents--1', { bearer: writeToken, body: record('agents--1') })).status, 404);
      const first = await link('agents-1');
      assert.equal(first.body.changes, 1);
      assert.equal((await link('agents-1')).body.changes, 0);
    });
    it('lets an Agent server read and write its own record only', async () => {
      await link('agents-1');
      await link('agents-2');
      const token = await machine('agents-1');
      for (const [method, path, body] of [
        ['GET', '/v1/agent-servers/agents-2/installation'], ['GET', '/v1/agent-servers/agents-2/products'], ['GET', '/v1/agent-servers/agents-2/inventory'],
        ['POST', '/v1/agent-servers/agents-2/sync', agentSync('agents-2', 1)], ['PUT', '/v1/agent-servers/agents-2/observations', observations(1)],
        ['PUT', '/v1/agent-servers/agents-2/setup/items/x', { status: 'done', epoch: 1, revision: 1 }], ['GET', '/v1/agent-servers/unknown-server/installation'],
      ] as const) {
        const response = await call(method, path, { bearer: token, ...(body ? { body } : {}) });
        assert.equal(response.status, 403, `${method} ${path}`);
        assert.equal(response.body.error.code, 'wrong_installation');
      }
      const own = await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: token });
      assert.equal(own.status, 200);
      assert.equal(own.body.opsRelease, opsSync.release.version);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.opsRelease, undefined);
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).status, 200);
      // The registry's own routes refuse the Agent server's token like any unknown one.
      for (const path of ['/v1/installation', '/v1/products', '/v1/history']) assert.equal((await call('GET', path, { bearer: token })).status, 401, path);
      assert.equal((await call('POST', '/v1/sync', { bearer: token, body: opsSync })).status, 401);
    });
    it('writes an Agent server\'s record only with its own Oathweave token', async () => {
      await link('agents-1');
      for (const [bearer, code] of [
        [writeToken, 'installation_token_required'], [readToken, 'installation_token_required'], [await administrator(), 'installation_token_required'],
        [await administrator({ [INSTALLATION_CLAIM]: 'agents-1' }), 'installation_token_required'],
        [await machine(undefined), 'installation_claim_missing'], [await machine('agents-1', ['registry:inventory']), 'insufficient_permission'],
      ] as const) {
        const response = await call('POST', '/v1/agent-servers/agents-1/sync', { bearer, body: agentSync('agents-1', 1) });
        assert.equal(response.status, 403, code);
        assert.equal(response.body.error.code, code);
      }
      assert.equal((await call('POST', '/v1/agent-servers/agents-1/sync', { body: agentSync('agents-1', 1) })).status, 401);
      assert.equal(agentHistory('agents-1'), 1);
    });
    it('refuses Agent server writes on a registry without Oathweave sign-in', async () => {
      await link('agents-1');
      await stop();
      store = new RegistryStore(openDatabase({ dataDirectory: data, autoMigrate: false, readOnly: false, installation: 'ops' }), 'ops');
      server = createServer(createApp({ store, installation: 'ops', readToken, writeToken, readOnly: false }));
      await new Promise<void>((done) => server!.listen(0, '127.0.0.1', done));
      base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).status, 401);
      assert.equal((await call('GET', '/v1/agent-servers', { bearer: readToken })).status, 200);
    });
  });

  describe('rehearsal', () => {
    it('refuses every Agent server write on a read-only copy, after the caller check', async () => {
      await link('agents-1');
      await stop();
      store = new RegistryStore(openDatabase({ dataDirectory: data, autoMigrate: false, readOnly: true, installation: 'ops' }), 'ops');
      server = createServer(createApp({ store, installation: 'ops', readToken, writeToken, readOnly: true, agentServerAuthorizer: agentServerAuthorizer(verifier) }));
      await new Promise<void>((done) => server!.listen(0, '127.0.0.1', done));
      base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).status, 503);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1', { bearer: writeToken, body: record('agents-1') })).status, 503);
      assert.equal((await call('POST', '/v1/agent-servers/agents-1/sync', { bearer: writeToken, body: agentSync('agents-1', 1) })).status, 403);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).status, 200);
    });
  });

  describe('scoping', () => {
    it('keeps the own installation\'s answers unchanged when Agent servers sync', async () => {
      const before = await ownReads();
      await link('agents-1');
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { setup: { items: [setupItem('agent-step')] } }))).status, 200);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: await machine('agents-1'), body: observations(2) })).status, 200);
      assert.deepEqual(await ownReads(), before);
      assert.deepEqual((await call('GET', '/v1/installation', { bearer: readToken })).body.setup.items.map((item: { id: string }) => item.id), ['ops-step']);
    });
    it('answers an Agent server\'s record in the shapes the registry client reads', async () => {
      await link('agents-1');
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.release, null);
      await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { setup: { items: [setupItem('agent-step')] } }));
      const installation = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual(registryInstallationSchema.parse(installation), { schema: 1, id: 'agents-1', kind: 'agents', tenant: 'example', products: ['emberpath', 'hivemem'], setup: { items: [setupItem('agent-step')], updatedAt: installation.setup.updatedAt } });
      assert.equal(installation.origin, 'https://agents-1.example.com');
      assert.deepEqual(installation.release, { version: '4.0.0', manifestDigest: 'd'.repeat(64), planDigest: 'e'.repeat(64) });
      assert.deepEqual(installation.hosts, ['agents-host']);
      assert.equal(installation.link.status, 'active');
      assert.deepEqual(installation.link.applied, { sync: 1, observations: null, setup: 1 });
      // An administrator reads the summary with its checklist, without the private fields.
      const signedIn = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: await administrator() })).body;
      assert.deepEqual(Object.keys(signedIn).sort(), ['id', 'kind', 'products', 'schema', 'setup', 'tenant']);
      // The products it runs, not the tenant's catalog.
      const products = (await call('GET', '/v1/agent-servers/agents-1/products', { bearer: readToken })).body.products;
      assert.deepEqual(products.map((product: { id: string; installed: boolean }) => [product.id, product.installed]), [['emberpath', true], ['hivemem', true]]);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/products/emberpath', { bearer: readToken })).body.installation.inventoryHost, 'agents-host');
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/products/oathweave', { bearer: readToken })).status, 404);
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-1/products/emberpath/connection', { bearer: readToken })).body.internalEndpoints, { emberpath: 'https://emberpath.internal.example.com:8443' });
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/products', { bearer: await administrator() })).status, 403);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/history', { bearer: readToken })).status, 404);
      assert.equal((await call('GET', '/v1/agent-servers/unknown-server/installation', { bearer: readToken })).status, 404);
      // The Agent server's products join the tenant's catalog, but the own installation's views do not list them.
      assert.equal((await call('GET', '/v1/products/emberpath')).status, 404);
      assert.equal((await call('GET', '/v1/products/emberpath', { bearer: readToken })).status, 404);
      // Its inventory lists what it runs, with its own observations.
      await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: await machine('agents-1'), body: observations(2) });
      const inventory = registryInventorySchema.parse((await call('GET', '/v1/agent-servers/agents-1/inventory', { bearer: await administrator() })).body);
      assert.equal(inventory.installationId, 'agents-1');
      assert.equal(inventory.kind, 'agents');
      assert.deepEqual(inventory.components.map((component) => component.id), ['emberpath', 'hivemem']);
      assert.deepEqual(inventory.hosts.map((host) => host.host), ['agents-host']);
      assert.equal(registryInventorySchema.parse((await call('GET', '/v1/inventory', { bearer: readToken })).body).hosts.length, 0);
      // History names the Agent server on its entries.
      const entries = (await call('GET', '/v1/history?limit=1000', { bearer: readToken })).body.entries;
      assert.ok(entries.some((item: { installation?: string }) => item.installation === 'agents-1'));
      assert.ok(entries.filter((item: { installation?: string }) => item.installation === undefined).every((item: { subject: string }) => !item.subject.startsWith('installed:emberpath')));
      // The list summary.
      const [summary] = registryAgentServerListSchema.parse((await call('GET', '/v1/agent-servers', { bearer: readToken })).body).agentServers;
      assert.deepEqual({ ...summary, joinedAt: null, lastSeenAt: null, updatedAt: null }, {
        id: 'agents-1', kind: 'agents', status: 'active', origin: 'https://agents-1.example.com', release: { version: '4.0.0', manifestDigest: 'd'.repeat(64) },
        phase: 'complete', revision: summary!.revision, linkProtocol: 1, products: ['emberpath', 'hivemem'], joinedAt: null, lastSeenAt: null, updatedAt: null,
      });
      assert.ok(summary!.lastSeenAt && summary!.joinedAt);
    });
    it('keeps an Agent server\'s versions out of the own release\'s pins, and other servers\' out of its own', async () => {
      // The Ops release pins hive-registry 1.9.0 at digest a; an Agent server reports the same
      // product and version at another digest.
      await link('agents-1');
      await link('agents-2');
      const forged = { ...entry('hive-registry', 'application', '1.9.0', '6') };
      const forgedInstalled = deployed('hive-registry', 'installed', '1.9.0', '6');
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { catalog: [...agentCatalog, forged], installed: [forgedInstalled, deployed('emberpath', 'installed', '2.15.0', 'd')] }))).status, 200);
      await syncAs('agents-2', agentSync('agents-2', 1, 'complete', { catalog: [entry('emberpath', 'application', '2.15.0', '7')], installed: [deployed('emberpath', 'installed', '2.15.0', '7')] }));
      const own = (await call('GET', '/v1/products/hive-registry', { bearer: readToken })).body;
      assert.deepEqual(own.versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('a')]);
      const pinned = (await call('GET', '/v1/products?versions=pinned&pin=hive-registry%401.9.0', { bearer: readToken })).body.products;
      assert.deepEqual(pinned.find((product: { id: string }) => product.id === 'hive-registry').versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('a')]);
      // The controller's catalog check (registry.sh) asks whether any recorded version matches the pin.
      assert.equal(pinned.find((product: { id: string }) => product.id === 'hive-registry').versions.some((version: { imageDigest: string }) => version.imageDigest === digest('6')), false);
      assert.deepEqual((await call('GET', '/v1/products', { bearer: readToken })).body.products.map((product: { id: string }) => product.id), ['hive-registry', 'hivexui', 'oathweave']);
      // Each Agent server reads its own versions only.
      const token = await machine('agents-1');
      const mine = (await call('GET', '/v1/agent-servers/agents-1/products/hive-registry', { bearer: token })).body;
      assert.deepEqual(mine.versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('6')]);
      const emberpath = (await call('GET', '/v1/agent-servers/agents-1/products/emberpath', { bearer: token })).body;
      assert.deepEqual(emberpath.versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('d')]);
      const pinnedMine = (await call('GET', '/v1/agent-servers/agents-1/products?versions=pinned&pin=emberpath%402.15.0', { bearer: token })).body.products;
      assert.deepEqual(pinnedMine.find((product: { id: string }) => product.id === 'emberpath').versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('d')]);
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-2/products/emberpath', { bearer: readToken })).body.versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('7')]);
      // Once the own release offers a product an Agent server added, it lists only its own versions.
      assert.equal((await call('POST', '/v1/sync', { bearer: writeToken, body: { ...opsSync, catalog: [...opsSync.catalog, entry('emberpath', 'application', '2.15.0', '8')] } })).status, 200);
      assert.deepEqual((await call('GET', '/v1/products/emberpath', { bearer: readToken })).body.versions.map((version: { imageDigest: string }) => version.imageDigest), [digest('8')]);
    });
    it('answers external product writes on an ID only an Agent server uses as for a product it does not see', async () => {
      await link('agents-1');
      await syncAs('agents-1', agentSync('agents-1', 1));
      assert.equal((await call('GET', '/v1/products/hivemem', { bearer: readToken })).status, 404);
      const put = await call('PUT', '/v1/products/hivemem', { bearer: writeToken, body: { displayName: 'Mine' } });
      assert.deepEqual([put.status, put.body.error.message], [409, 'An Agent server uses this product ID; choose another name']);
      assert.deepEqual((await call('DELETE', '/v1/products/hivemem', { bearer: writeToken })).body, { schema: 1, changes: 0, revision: (await call('GET', '/v1/installation', { bearer: readToken })).body.revision });
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.products, ['emberpath', 'hivemem']);
    });
    it('keeps two Agent servers apart', async () => {
      await link('agents-1');
      await link('agents-2');
      await syncAs('agents-1', agentSync('agents-1', 1));
      await syncAs('agents-2', agentSync('agents-2', 1, 'complete', { installed: [deployed('emberpath', 'installed', '2.15.0', 'd')] }));
      // A completed sync of agents-2 removed nothing of agents-1.
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.products, ['emberpath', 'hivemem']);
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-2/installation', { bearer: readToken })).body.products, ['emberpath']);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/setup/items/agent-step', { bearer: await machine('agents-1'), body: { status: 'done', epoch: 1, revision: 2 } })).status, 404);
    });
    it('marks an Ops installation with its kind and tenant, and a v3 one with neither', async () => {
      assert.deepEqual((await call('GET', '/v1/installation')).body, { schema: 1, id: 'ops', kind: 'ops', tenant: 'example', products: ['hive-registry', 'hivexui', 'oathweave'] });
      const inventory = registryInventorySchema.parse((await call('GET', '/v1/inventory', { bearer: readToken })).body);
      assert.deepEqual([inventory.kind, inventory.tenant], ['ops', 'example']);
      // A later v3-shaped sync keeps the recorded kind and tenant.
      const { kind: _kind, tenant: _tenant, ...v3 } = opsSync.installation;
      assert.equal((await call('POST', '/v1/sync', { bearer: writeToken, body: { ...opsSync, installation: v3 } })).body.changes, 0);
      assert.equal((await call('GET', '/v1/installation')).body.kind, 'ops');
      assert.equal((await call('POST', '/v1/sync', { bearer: writeToken, body: { ...opsSync, installation: { ...v3, kind: 'agents' } } })).status, 422);
    });
  });

  describe('outbox faults (P3)', () => {
    beforeEach(async () => { await link('agents-1'); });

    it('acknowledges a duplicate without a change', async () => {
      const first = await syncAs('agents-1', agentSync('agents-1', 1));
      assert.equal(first.status, 200);
      assert.equal(first.body.acknowledged, 1);
      const entries = agentHistory('agents-1');
      for (let attempt = 0; attempt < 3; attempt += 1) {
        const again = await syncAs('agents-1', agentSync('agents-1', 1));
        assert.equal(again.status, 200);
        assert.deepEqual({ ...again.body }, { schema: 1, changes: 0, revision: first.body.revision, acknowledged: 1, duplicate: true });
      }
      assert.equal(agentHistory('agents-1'), entries);
      // An identical state under a new revision is applied (no change) and moves the mark.
      const next = await syncAs('agents-1', agentSync('agents-1', 2));
      assert.deepEqual({ changes: next.body.changes, acknowledged: next.body.acknowledged, duplicate: next.body.duplicate }, { changes: 0, acknowledged: 2, duplicate: undefined });
    });
    it('refuses a reordered older entry as stale and keeps the newer state', async () => {
      // complete (2) arrives before begin (1).
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 2, 'complete'))).status, 200);
      const stale = await syncAs('agents-1', agentSync('agents-1', 1, 'begin'));
      assert.equal(stale.status, 409);
      assert.deepEqual([stale.body.error.code, stale.body.error.applied], ['stale_revision', 2]);
      const installation = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.equal(installation.phase, 'complete');
      assert.deepEqual(installation.products, ['emberpath', 'hivemem']);
    });
    it('refuses the same revision with other content', async () => {
      await syncAs('agents-1', agentSync('agents-1', 3, 'begin'));
      const conflict = await syncAs('agents-1', agentSync('agents-1', 3, 'complete'));
      assert.equal(conflict.status, 409);
      assert.deepEqual([conflict.body.error.code, conflict.body.error.applied], ['revision_conflict', 3]);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.phase, 'activating');
    });
    it('orders observations and checklist updates by their own revisions', async () => {
      const token = await machine('agents-1');
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: token, body: observations(5) })).status, 200);
      const old = await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: token, body: observations(4, 'unhealthy') });
      assert.deepEqual([old.status, old.body.error.code], [409, 'stale_revision']);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: token, body: observations(5, 'unhealthy') })).body.duplicate, true);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/inventory', { bearer: readToken })).body.hosts[0].services[0].health, 'healthy');
      // A sync is not stale against a newer observation: each kind has its own mark.
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 3, 'complete', { setup: { items: [setupItem('a'), setupItem('b')] } }))).status, 200);
      // A checklist update older than the sync's checklist is stale; a newer one applies.
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/setup/items/a', { bearer: token, body: { status: 'done', epoch: 1, revision: 2 } })).body.error.code, 'stale_revision');
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/setup/items/a', { bearer: token, body: { status: 'done', epoch: 1, revision: 6 } })).body.changes, 1);
      // A late snapshot preserves the newer status of item a.
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 5, 'complete', { setup: { items: [setupItem('a'), setupItem('b')] } }))).status, 200);
      const items = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.setup.items;
      assert.deepEqual(items.map((item: { id: string; status: string }) => [item.id, item.status]), [['a', 'done'], ['b', 'pending']]);
    });
    it('applies reordered changes to different items and combines them with late snapshots', async () => {
      const token = await machine('agents-1');
      const write = (item: string, revision: number, status = 'done') =>
        call('PUT', `/v1/agent-servers/agents-1/setup/items/${item}`, { bearer: token, body: { epoch: 1, revision, status } });
      const syncSetup = (revision: number, items: ReturnType<typeof setupItem>[]) =>
        syncAs('agents-1', agentSync('agents-1', revision, 'complete', { setup: { items } }));
      const read = async () => (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.equal((await syncSetup(1, [setupItem('a'), setupItem('b')])).status, 200);
      assert.equal((await write('b', 6)).body.acknowledged, 6);
      assert.equal((await write('a', 3)).body.acknowledged, 3);
      assert.equal((await write('a', 3)).body.duplicate, true);
      assert.equal((await write('a', 3, 'skipped')).body.error.code, 'revision_conflict');
      assert.equal((await write('a', 2)).body.error.code, 'stale_revision');
      assert.equal((await read()).link.applied.setup, 6);

      await start(data);
      assert.equal((await syncSetup(4, [setupItem('a', 'skipped'), setupItem('b'), setupItem('c', 'done')])).status, 200);
      const state = await read();
      assert.deepEqual(state.setup.items.map(({ id, status }: { id: string; status: string }) => [id, status]), [['a', 'skipped'], ['b', 'done'], ['c', 'done']]);
      assert.equal((await write('a', 3)).body.error.code, 'stale_revision');
      assert.equal((await write('b', 5, 'skipped')).body.error.code, 'stale_revision');
      assert.equal((await syncSetup(7, [setupItem('b', 'pending')])).status, 200);
      assert.deepEqual((await read()).setup.items.map(({ id, status }: { id: string; status: string }) => [id, status]), [['b', 'pending']]);
    });
    it('applies nothing of a sync that fails part way, and the corrected retry once', async () => {
      // The Ops installation records an externally managed product whose name the Agent server's
      // last catalog entry also uses: that entry fails after the earlier ones were written.
      assert.equal((await call('PUT', '/v1/products/clash', { bearer: writeToken, body: { displayName: 'Clash' } })).status, 200);
      const before = { history: count('SELECT count(*) AS count FROM history'), installed: count('SELECT count(*) AS count FROM installed_products WHERE installation_id = ?', 'agents-1'), catalog: count('SELECT count(*) AS count FROM catalog_products') };
      const failing = await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { catalog: [...agentCatalog, entry('clash')] }));
      assert.equal(failing.status, 409);
      assert.deepEqual({ history: count('SELECT count(*) AS count FROM history'), installed: count('SELECT count(*) AS count FROM installed_products WHERE installation_id = ?', 'agents-1'), catalog: count('SELECT count(*) AS count FROM catalog_products') }, before);
      const unapplied = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual([unapplied.release, unapplied.revision, unapplied.link.applied.sync], [null, 1, null]);
      // The outbox keeps the entry; once the operator resolves the clash, the same revision applies once.
      const fixed = await syncAs('agents-1', agentSync('agents-1', 1));
      assert.deepEqual([fixed.status, fixed.body.acknowledged], [200, 1]);
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).body.duplicate, true);
    });
    it('finishes an install whose completion was lost when the next entries arrive', async () => {
      // begin (1) applied, complete (2) lost in transit; the Agent server later retries 2 and then upgrades (3, 4).
      await syncAs('agents-1', agentSync('agents-1', 1, 'begin'));
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.products.length, 0);
      await syncAs('agents-1', agentSync('agents-1', 2, 'complete'));
      const upgrade = { release: { version: '4.0.1', manifestDigest: 'f'.repeat(64), planDigest: '1'.repeat(64) }, installed: [deployed('emberpath', 'activating', '2.15.1', '5')], catalog: [entry('emberpath', 'application', '2.15.1', '5')] };
      await syncAs('agents-1', agentSync('agents-1', 3, 'begin', upgrade));
      await syncAs('agents-1', agentSync('agents-1', 4, 'complete', { ...upgrade, installed: [deployed('emberpath', 'installed', '2.15.1', '5')] }));
      const installation = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual([installation.release.version, installation.phase, installation.products], ['4.0.1', 'complete', ['emberpath']]);
    });
    it('refuses a sync for another installation, another origin or an inactive link', async () => {
      await link('agents-2');
      const crossed = await syncAs('agents-1', agentSync('agents-2', 1));
      assert.deepEqual([crossed.status, crossed.body.error.code], [409, 'installation_mismatch']);
      const impersonated = await syncAs('agents-2', agentSync('agents-2', 1), 'agents-1');
      assert.deepEqual([impersonated.status, impersonated.body.error.code], [403, 'wrong_installation']);
      const elsewhere = await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { installation: { id: 'agents-1', origin: 'https://attacker.example.com', profile: 'core' } }));
      assert.deepEqual([elsewhere.status, elsewhere.body.error.code], [409, 'origin_mismatch']);
      assert.equal(agentHistory('agents-2'), 1);
      for (const status of ['pending', 'suspended', 'left']) {
        await link('agents-1', status);
        const refused = await syncAs('agents-1', agentSync('agents-1', 1));
        assert.deepEqual([refused.status, refused.body.error.code, refused.body.error.status], [409, 'agent_server_inactive', status]);
        assert.equal((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).status, 200);
      }
      const unknown = await syncAs('agents-9', agentSync('agents-9', 1));
      assert.deepEqual([unknown.status, unknown.body.error.code], [404, 'unknown_agent_server']);
    });
    it('starts a re-join through a pending request afresh, and not a first approval', async () => {
      await link('agents-2', 'pending');
      await link('agents-2');
      assert.equal((await call('GET', '/v1/agent-servers/agents-2/installation', { bearer: readToken })).body.link.epoch, 1);
      await syncAs('agents-2', agentSync('agents-2', 7));
      await link('agents-2', 'left');
      await link('agents-2', 'pending');
      await link('agents-2');
      const record = (await call('GET', '/v1/agent-servers/agents-2/installation', { bearer: readToken })).body;
      assert.deepEqual([record.link.epoch, record.link.applied.sync, record.products], [2, null, []]);
      assert.equal((await syncAs('agents-2', agentSync('agents-2', 1, 'complete', { epoch: 2 }))).status, 200);
    });
    it('fences every outbox write after a same-origin re-join', async () => {
      const token = await machine('agents-1');
      const setup = { items: [setupItem('a')] };
      const observationsPath = '/v1/agent-servers/agents-1/observations';
      const setupPath = '/v1/agent-servers/agents-1/setup/items/a';
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 20, 'complete', { setup }))).status, 200);
      assert.equal((await call('PUT', setupPath, { bearer: token, body: { epoch: 1, revision: 21, status: 'done' } })).status, 200);
      await link('agents-1', 'left');
      await link('agents-1');
      const historyBefore = agentHistory('agents-1');
      const refused = await Promise.all([
        syncAs('agents-1', agentSync('agents-1', 22, 'complete', { setup })),
        call('PUT', observationsPath, { bearer: token, body: observations(23) }),
        call('PUT', setupPath, { bearer: token, body: { epoch: 1, revision: 24, status: 'done' } }),
      ]);
      for (const result of refused) {
        assert.deepEqual([result.status, result.body.error.code, result.body.error.epoch], [409, 'link_epoch_mismatch', 2]);
      }
      assert.equal(agentHistory('agents-1'), historyBefore);
      assert.equal((await call('PUT', setupPath, { bearer: token, body: { revision: 24, status: 'done' } })).status, 422);
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1, 'complete', { epoch: 2, setup }))).status, 200);
      assert.equal((await call('PUT', observationsPath, { bearer: token, body: observations(2, 'healthy', 2) })).status, 200);
      assert.equal((await call('PUT', setupPath, { bearer: token, body: { epoch: 2, revision: 3, status: 'done' } })).status, 200);
    });
    it('starts the record afresh when the server joins again or answers at another origin', async () => {
      const token = await machine('agents-1');
      await syncAs('agents-1', agentSync('agents-1', 50, 'complete', { setup: { items: [setupItem('old-step')] } }));
      await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: token, body: observations(51) });
      // It leaves, and joins again, reinstalled at a new origin; its outbox starts at 1.
      await link('agents-1', 'left');
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).body.error.code, 'agent_server_inactive');
      await link('agents-1', 'active', { origin: 'https://agents-1-new.example.com' });
      const fresh = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual([fresh.release, fresh.phase, fresh.products, fresh.hosts, 'setup' in fresh], [null, null, [], [], false]);
      assert.deepEqual([fresh.link.epoch, fresh.link.applied], [2, { sync: null, observations: null, setup: null }]);
      assert.equal((await call('GET', '/v1/agent-servers/agents-1/inventory', { bearer: readToken })).body.hosts.length, 0);
      const first = agentSync('agents-1', 1, 'complete', { epoch: 2, installation: { id: 'agents-1', origin: 'https://agents-1-new.example.com', profile: 'core' }, installed: [deployed('hivemem', 'installed', '1.16.0', 'e')] });
      const applied = await syncAs('agents-1', first);
      assert.deepEqual([applied.status, applied.body.acknowledged], [200, 1]);
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.products, ['hivemem']);
      assert.equal((await call('PUT', '/v1/agent-servers/agents-1/observations', { bearer: token, body: observations(2, 'healthy', 2) })).status, 200);
      // A new origin while active (a reinstall elsewhere) starts afresh too.
      await link('agents-1', 'active', { origin: 'https://agents-1-moved.example.com' });
      assert.deepEqual((await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body.link.epoch, 3);
      const moved = agentSync('agents-1', 1, 'complete', { epoch: 3, installation: { id: 'agents-1', origin: 'https://agents-1-moved.example.com', profile: 'core' } });
      assert.equal((await syncAs('agents-1', moved)).status, 200);
      // Suspension and resumption keep the record and its marks.
      await link('agents-1', 'suspended', { origin: 'https://agents-1-moved.example.com' });
      await link('agents-1', 'active', { origin: 'https://agents-1-moved.example.com' });
      const kept = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual([kept.link.epoch, kept.link.applied.sync, kept.products], [3, 1, ['emberpath', 'hivemem']]);
      assert.equal((await syncAs('agents-1', moved)).body.duplicate, true);
      // The old life stays in history, named and marked.
      const entries = (await call('GET', '/v1/history?limit=1000', { bearer: readToken })).body.entries.filter((item: { installation?: string; subject: string }) => item.installation === 'agents-1' && item.subject === 'agent-server');
      assert.deepEqual(entries.filter((item: { change: { relinked?: unknown } }) => item.change.relinked).map((item: { change: { relinked: { epoch: number; removed: string[] } } }) => item.change.relinked),
        [{ epoch: 2, removed: ['emberpath', 'hivemem'] }, { epoch: 3, removed: ['hivemem'] }]);
    });
    it('applies nothing of a sync the registry was killed in, and the retry once', async () => {
      await stop();
      // A separate registry process takes the sync and dies before its commit.
      const store = new URL('./store.js', import.meta.url).href;
      const schema = new URL('./schema.js', import.meta.url).href;
      const child = `
        const { openDatabase, RegistryStore } = await import(${JSON.stringify(store)});
        const { agentSyncRequest } = await import(${JSON.stringify(schema)});
        const db = openDatabase({ dataDirectory: process.argv[1], autoMigrate: false, readOnly: false, installation: 'ops' });
        const exec = db.exec.bind(db);
        db.exec = (sql) => { if (sql === 'COMMIT') process.kill(process.pid, 'SIGKILL'); return exec(sql); };
        new RegistryStore(db, 'ops').syncAgentServer('agents-1', agentSyncRequest.parse(JSON.parse(process.argv[2])));`;
      assert.throws(() => execFileSync(process.execPath, ['--disable-warning=ExperimentalWarning', '--input-type=module', '-e', child, data, JSON.stringify(agentSync('agents-1', 1))], { stdio: 'pipe' }),
        (error: { signal?: string }) => error.signal === 'SIGKILL');
      await start(data);
      const db = history();
      try { assert.equal((db.prepare('PRAGMA integrity_check').get() as { integrity_check: string }).integrity_check, 'ok'); } finally { db.close(); }
      assert.equal(count('SELECT count(*) AS count FROM installed_products WHERE installation_id = ?', 'agents-1'), 0);
      const unapplied = (await call('GET', '/v1/agent-servers/agents-1/installation', { bearer: readToken })).body;
      assert.deepEqual([unapplied.release, unapplied.link.applied.sync], [null, null]);
      const retried = await syncAs('agents-1', agentSync('agents-1', 1));
      assert.deepEqual([retried.status, retried.body.acknowledged, retried.body.duplicate], [200, 1, undefined]);
      assert.equal((await syncAs('agents-1', agentSync('agents-1', 1))).body.duplicate, true);
    });
  });
});
