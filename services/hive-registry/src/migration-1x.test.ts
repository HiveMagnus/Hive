// Migration 0002 on a populated Hive Registry 1.x database. test-fixtures/registry-1x holds the
// rows of a 1.x database and the answers the 1.x code (registry-1x.json names its revision) gave to
// every existing route; generate.mjs rebuilds it. This code must migrate a copy of those rows and
// answer every read, and every later write, exactly as the 1.x code did.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { after, describe, it } from 'node:test';
import { createApp } from './app.js';
import { checksum, migrations, PendingMigrations } from './migrations.js';
import { openDatabase, RegistryStore } from './store.js';

type Request = { method: string; path: string; auth: 'public' | 'read' | 'write' | 'user'; body?: unknown };
type Answer = Omit<Request, 'body'> & { request?: unknown; status: number; body: unknown };
type Fixture = { revision: string; installation: string; clock: number; rows: Record<string, Array<Record<string, unknown>>>; reads: Answer[]; writes: Answer[]; readsAfter: Answer[] };

const fixture = JSON.parse(readFileSync(new URL('../test-fixtures/registry-1x/registry-1x.json', import.meta.url), 'utf8')) as Fixture;
const tokens = { read: 'r'.repeat(40), write: 'w'.repeat(40), user: 'u'.repeat(40) } as const;
const tables = ['schema_migrations', 'installation', 'catalog_products', 'catalog_versions', 'installed_products', 'history'];
const fileHash = (path: string): string => createHash('sha256').update(readFileSync(path)).digest('hex');

/** Writes the 1.x database from its rows, as a 1.x image left it: migration 0001 only. */
function write1x(directory: string, rows = fixture.rows): string {
  const path = join(directory, 'registry.sqlite');
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: true });
  db.exec('PRAGMA journal_mode = WAL');
  db.exec(migrations[0]!.sql);
  db.exec('CREATE TABLE schema_migrations (id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT');
  for (const table of tables) {
    for (const row of rows[table] ?? []) {
      const columns = Object.keys(row);
      db.prepare(`INSERT INTO ${table} (${columns.join(', ')}) VALUES (${columns.map(() => '?').join(', ')})`).run(...(Object.values(row) as Array<string | number | null>));
    }
  }
  db.close();
  return path;
}

describe('migration 0002 on a populated 1.x database', () => {
  const directories: string[] = [];
  const servers: Array<{ server: Server; store: RegistryStore }> = [];
  const directory = (): string => { const path = mkdtempSync(join(tmpdir(), 'hive-registry-1x-')); directories.push(path); return path; };
  after(async () => {
    for (const { server, store } of servers) { await new Promise((done) => server.close(done)); store.close(); }
    for (const path of directories) rmSync(path, { recursive: true, force: true });
  });

  async function serve(data: string, readOnly = false) {
    let tick = fixture.clock;
    const now = (): string => new Date(Date.parse('2026-11-20T10:00:00.000Z') + 60_000 * tick++).toISOString();
    const store = new RegistryStore(openDatabase({ dataDirectory: data, autoMigrate: true, readOnly, installation: fixture.installation, now: () => '2026-12-10T09:00:00.000Z' }), fixture.installation, now);
    const server = createServer(createApp({
      store, installation: fixture.installation, readToken: tokens.read, writeToken: tokens.write, readOnly,
      inventoryAuthorizer: async (header) => (header === `Bearer ${tokens.user}` ? { ok: true } : { ok: false, status: 401, code: 'invalid_token', message: 'Invalid token' }),
    }));
    await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
    servers.push({ server, store });
    const base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    const replay = async (request: Request) => {
      const token = request.auth === 'public' ? undefined : tokens[request.auth];
      const response = await fetch(base + request.path, {
        method: request.method, headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'Content-Type': 'application/json' },
        ...(request.body !== undefined ? { body: JSON.stringify(request.body) } : {}),
      });
      return { status: response.status, body: await response.json() as unknown };
    };
    return { store, replay };
  }

  const same = async (replay: (request: Request) => Promise<{ status: number; body: unknown }>, answers: Answer[]) => {
    for (const { status, body, request, ...call } of answers) {
      assert.deepEqual(await replay({ ...call, ...(request !== undefined ? { body: request } : {}) }), { status, body }, `${call.auth} ${call.method} ${call.path}`);
    }
  };

  it('runs the fixture archive tools directly without a shell', () => {
    const source = readFileSync(new URL('../test-fixtures/registry-1x/generate.mjs', import.meta.url), 'utf8');
    assert.match(source, /execFileSync\('git', \['-C', repository, 'archive',/);
    assert.match(source, /execFileSync\('tar', \['-xf', archive, '-C', work\]/);
    assert.doesNotMatch(source, /execFileSync\(['"](?:sh|bash)['"]|shell\s*:\s*true/);
  });

  it('is the fixture of an unchanged migration 0001', () => {
    assert.equal(fixture.rows['schema_migrations']![0]!['sha256'], checksum(migrations[0]!.sql));
    assert.ok(fixture.reads.length > 60 && fixture.writes.length > 5 && (fixture.rows['history']?.length ?? 0) > 20);
  });

  it('answers every existing read and later write exactly as 1.x did', async () => {
    const data = directory();
    write1x(data);
    const { replay } = await serve(data);
    await same(replay, fixture.reads);
    await same(replay, fixture.writes);
    await same(replay, fixture.readsAfter);
  });

  it('keeps every row: the singleton becomes the own installation, products and history keep their meaning', async () => {
    const data = directory();
    write1x(data);
    openDatabase({ dataDirectory: data, autoMigrate: true, readOnly: false, installation: fixture.installation }).close();
    const db = new DatabaseSync(join(data, 'registry.sqlite'), { readOnly: true });
    try {
      const singleton = fixture.rows['installation']![0]!;
      const own = db.prepare('SELECT * FROM installations').all() as Array<Record<string, unknown>>;
      assert.equal(own.length, 1);
      const { singleton: _singleton, ...fields } = singleton;
      assert.deepEqual(Object.fromEntries(Object.keys(fields).map((key) => [key, own[0]![key]])), fields);
      assert.deepEqual({ self: own[0]!['self'], kind: own[0]!['kind'], status: own[0]!['status'], tenant: own[0]!['tenant'] }, { self: 1, kind: 'suite', status: 'active', tenant: null });
      const installed = db.prepare('SELECT * FROM installed_products ORDER BY rowid').all() as Array<Record<string, unknown>>;
      assert.deepEqual(installed.map(({ installation_id: _id, ...row }) => row), fixture.rows['installed_products']);
      assert.ok(installed.every((row) => row['installation_id'] === singleton['id']));
      const history = db.prepare('SELECT * FROM history ORDER BY sequence').all() as Array<Record<string, unknown>>;
      assert.deepEqual(history.map(({ installation_id: _id, ...row }) => row), fixture.rows['history']);
      assert.ok(history.every((row) => row['installation_id'] === null));
      const catalog = db.prepare('SELECT * FROM catalog_products ORDER BY rowid').all() as Array<Record<string, unknown>>;
      assert.deepEqual(catalog.map(({ added_by: _by, ...row }) => row), fixture.rows['catalog_products']);
      assert.ok(catalog.every((row) => row['added_by'] === null));
      const versions = db.prepare('SELECT * FROM catalog_versions ORDER BY rowid').all() as Array<Record<string, unknown>>;
      assert.deepEqual(versions.map(({ added_by: _by, ...row }) => row), fixture.rows['catalog_versions']);
      assert.ok(versions.every((row) => row['added_by'] === null));
      assert.equal(db.prepare("SELECT count(*) AS count FROM sqlite_master WHERE name = 'installation'").get()!['count'], 0);
      assert.equal(db.prepare('PRAGMA integrity_check').get()!['integrity_check'], 'ok');
      assert.deepEqual(db.prepare('PRAGMA foreign_key_check').all(), []);
      // History stays append-only.
      assert.throws(() => new DatabaseSync(join(data, 'registry.sqlite')).exec('DELETE FROM history'), /append-only/);
    } finally { db.close(); }
  });

  it('holds the migration on 1.x data unless it is explicitly allowed', () => {
    const data = directory();
    const path = write1x(data);
    const before = fileHash(path);
    assert.throws(() => openDatabase({ dataDirectory: data, autoMigrate: false, readOnly: false, installation: fixture.installation }),
      (error: unknown) => error instanceof PendingMigrations && error.pending.join() === '0002_installations');
    assert.equal(fileHash(path), before);
  });

  it('migrates a rehearsal copy and leaves the restored 1.x files untouched', async () => {
    const data = directory();
    const path = write1x(data);
    const before = fileHash(path);
    const { replay } = await serve(data, true);
    // A rehearsal says so on its readiness answer; everything else reads as 1.x did.
    await same(replay, fixture.reads.filter((answer) => answer.path !== '/health/ready'));
    assert.equal((await replay({ method: 'POST', path: '/v1/sync', auth: 'write', body: {} })).status, 503);
    assert.equal(fileHash(path), before);
  });

  it('keys products recorded before any sync under the configured installation', () => {
    const data = directory();
    const rows = { ...fixture.rows, installation: [], installed_products: fixture.rows['installed_products']!.slice(0, 2) };
    write1x(data, rows);
    assert.throws(() => openDatabase({ dataDirectory: data, autoMigrate: true, readOnly: false }), /needs the configured installation ID/);
    openDatabase({ dataDirectory: data, autoMigrate: true, readOnly: false, installation: fixture.installation }).close();
    const db = new DatabaseSync(join(data, 'registry.sqlite'), { readOnly: true });
    try {
      assert.deepEqual(db.prepare('SELECT DISTINCT installation_id AS id FROM installed_products').all().map((row) => row['id']), [fixture.installation]);
      assert.equal(db.prepare('SELECT count(*) AS count FROM installations').get()!['count'], 0);
    } finally { db.close(); }
  });

  it('lists no Agent server on a migrated registry', async () => {
    const data = directory();
    write1x(data);
    const { replay } = await serve(data);
    assert.deepEqual(await replay({ method: 'GET', path: '/v1/agent-servers', auth: 'read' }), { status: 200, body: { schema: 1, agentServers: [] } });
    assert.equal((await replay({ method: 'GET', path: '/v1/agent-servers', auth: 'public' })).status, 401);
  });
});
