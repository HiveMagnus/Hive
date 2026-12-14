#!/usr/bin/env node
// Writes registry-1x.json: a populated Hive Registry 1.x database (every row of every table, as
// JSON, never a database file) and the answers the 1.x code gave to every existing route, before
// and after more writes. migration-1x.test.ts loads the rows, migrates them with this code and
// requires the same answers. Regenerate only from a revision before migration 0002:
//   node services/hive-registry/test-fixtures/registry-1x/generate.mjs --revision <git revision>
// The fixture data is fake (example.com, repeated-letter digests).
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { scenario } from './scenario.mjs';

const here = dirname(new URL(import.meta.url).pathname);
const service = resolve(here, '../..');
const repository = resolve(service, '../..');
const index = process.argv.indexOf('--revision');
const revision = index > 0 ? process.argv[index + 1] : undefined;
if (!revision) throw new Error('--revision GIT_REVISION (one before migration 0002) is required');
const commit = execFileSync('git', ['-C', repository, 'rev-parse', '--verify', `${revision}^{commit}`], { encoding: 'utf8' }).trim();

const work = mkdtempSync(join(tmpdir(), 'hive-registry-1x-'));
try {
  const archive = join(work, 'registry.tar');
  execFileSync('git', ['-C', repository, 'archive', '--format=tar', '--output', archive, commit, 'services/hive-registry']);
  execFileSync('tar', ['-xf', archive, '-C', work]);
  const old = join(work, 'services/hive-registry');
  symlinkSync(join(service, 'node_modules'), join(old, 'node_modules'));
  execFileSync(join(service, 'node_modules/.bin/tsc'), ['-p', join(old, 'tsconfig.json')], { stdio: 'inherit' });
  const { migrations } = await import(join(old, 'dist/migrations.js'));
  if (migrations.some((entry) => entry.id !== '0001_initial')) throw new Error(`${commit} already has migrations after 0001`);
  const { createApp } = await import(join(old, 'dist/app.js'));
  const { openDatabase, RegistryStore } = await import(join(old, 'dist/store.js'));
  const data = join(work, 'data');
  mkdirSync(data);

  let tick = 0;
  const now = () => new Date(Date.parse('2026-11-20T10:00:00.000Z') + 60_000 * tick++).toISOString();
  const db = openDatabase({ dataDirectory: data, autoMigrate: false, readOnly: false, now: () => '2026-11-20T09:00:00.000Z' });
  const store = new RegistryStore(db, scenario.installation, now);
  const server = createServer(createApp({
    store, installation: scenario.installation, readToken: scenario.tokens.read, writeToken: scenario.tokens.write, readOnly: false,
    inventoryAuthorizer: async (header) => (header === `Bearer ${scenario.tokens.user}` ? { ok: true } : { ok: false, status: 401, code: 'invalid_token', message: 'Invalid token' }),
  }));
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  const base = `http://127.0.0.1:${server.address().port}`;
  const call = async ({ method, path, auth, body }) => {
    const response = await fetch(base + path, {
      method, headers: { ...(scenario.tokens[auth] ? { Authorization: `Bearer ${scenario.tokens[auth]}` } : {}), 'Content-Type': 'application/json' },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });
    return { status: response.status, body: await response.json() };
  };
  const replay = async (requests) => {
    const answers = [];
    // `request` is the body sent, `body` the answer.
    for (const { body, ...request } of requests) answers.push({ ...request, ...(body !== undefined ? { request: body } : {}), ...(await call({ ...request, body })) });
    return answers;
  };

  const setupWrites = await replay(scenario.setupWrites);
  for (const write of setupWrites) if (write.status !== 200) throw new Error(`${write.method} ${write.path} answered ${write.status}: ${JSON.stringify(write.body)}`);
  const reads = await replay(scenario.reads());
  // The populated 1.x database, as its rows. sqlite_sequence follows from the history rows.
  const tables = ['schema_migrations', 'installation', 'catalog_products', 'catalog_versions', 'installed_products', 'history'];
  const rows = Object.fromEntries(tables.map((table) => [table, db.prepare(`SELECT * FROM ${table} ORDER BY rowid`).all().map((row) => ({ ...row }))]));
  const clock = tick;
  const writes = await replay(scenario.laterWrites);
  const readsAfter = await replay(scenario.reads());
  await new Promise((done) => server.close(done));
  store.close();
  // The database file reads back the same through a fresh connection.
  const check = new DatabaseSync(join(data, 'registry.sqlite'));
  if (check.prepare('SELECT count(*) AS count FROM history').get().count <= rows.history.length) throw new Error('Later writes recorded no history');
  check.close();
  // One row or answer per line, so a regenerated fixture diffs by request.
  const lines = (items) => `[\n${items.map((item) => JSON.stringify(item)).join(',\n')}\n]`;
  const document = [
    `"revision": ${JSON.stringify(commit)}`, `"installation": ${JSON.stringify(scenario.installation)}`, `"clock": ${clock}`,
    `"rows": {\n${Object.entries(rows).map(([table, items]) => `${JSON.stringify(table)}: ${lines(items)}`).join(',\n')}\n}`,
    `"reads": ${lines(reads)}`, `"writes": ${lines(writes)}`, `"readsAfter": ${lines(readsAfter)}`,
  ];
  writeFileSync(join(here, 'registry-1x.json'), `{\n${document.join(',\n')}\n}\n`);
  console.log(`registry-1x.json from ${commit}: ${reads.length} reads, ${writes.length} later writes`);
} finally {
  rmSync(work, { recursive: true, force: true });
}
