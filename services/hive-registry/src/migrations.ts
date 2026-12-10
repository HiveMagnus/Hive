import { createHash } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';

// Immutable: an applied migration's checksum is verified on every open. Never edit an
// entry; append a new one. A pinned checksum test fails if an entry changes.
export const migrations: ReadonlyArray<{ id: string; sql: string }> = [
  {
    id: '0001_initial',
    sql: `
CREATE TABLE installation (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  id TEXT NOT NULL,
  origin TEXT NOT NULL,
  profile TEXT NOT NULL,
  release_version TEXT NOT NULL,
  manifest_digest TEXT NOT NULL,
  plan_digest TEXT NOT NULL,
  phase TEXT NOT NULL CHECK (phase IN ('activating', 'complete')),
  revision INTEGER NOT NULL,
  updated_at TEXT NOT NULL
) STRICT;
CREATE TABLE catalog_products (
  id TEXT PRIMARY KEY,
  source TEXT NOT NULL CHECK (source IN ('release', 'external')),
  kind TEXT NOT NULL,
  display_name TEXT NOT NULL,
  description TEXT NOT NULL,
  repository_url TEXT,
  documentation_url TEXT,
  license_url TEXT,
  license_spdx TEXT,
  console_section TEXT,
  required INTEGER NOT NULL CHECK (required IN (0, 1)),
  dependencies_json TEXT NOT NULL,
  public INTEGER NOT NULL CHECK (public IN (0, 1)),
  offered INTEGER NOT NULL CHECK (offered IN (0, 1)),
  updated_at TEXT NOT NULL
) STRICT;
CREATE TABLE catalog_versions (
  product_id TEXT NOT NULL REFERENCES catalog_products(id) ON DELETE CASCADE,
  version TEXT NOT NULL,
  image TEXT NOT NULL,
  image_digest TEXT NOT NULL,
  storage_format TEXT,
  release_version TEXT NOT NULL,
  recorded_at TEXT NOT NULL,
  PRIMARY KEY (product_id, version, image_digest)
) STRICT;
CREATE TABLE installed_products (
  product_id TEXT PRIMARY KEY REFERENCES catalog_products(id) ON DELETE CASCADE,
  inventory_host TEXT,
  version TEXT,
  image TEXT,
  image_digest TEXT,
  status TEXT NOT NULL CHECK (status IN ('activating', 'installed', 'external')),
  installed_at TEXT,
  updated_at TEXT NOT NULL,
  release_version TEXT,
  connection_json TEXT NOT NULL
) STRICT;
CREATE TABLE history (
  sequence INTEGER PRIMARY KEY AUTOINCREMENT,
  recorded_at TEXT NOT NULL,
  actor TEXT NOT NULL,
  operation TEXT NOT NULL,
  subject TEXT NOT NULL,
  change_json TEXT NOT NULL
) STRICT;
CREATE TRIGGER history_append_only_update BEFORE UPDATE ON history BEGIN SELECT RAISE(ABORT, 'history is append-only'); END;
CREATE TRIGGER history_append_only_delete BEFORE DELETE ON history BEGIN SELECT RAISE(ABORT, 'history is append-only'); END;
`,
  },
  {
    // Suite v4: the tenant's one registry keeps a record per installation. The registry's own
    // installation (self = 1) is the former singleton, unchanged; every other record is an Agent
    // server. Installed products are keyed by installation; history rows of an Agent server carry
    // its ID (NULL is the registry's own installation, so every existing row keeps its meaning).
    // The catalog stays global; a product or version an Agent server added names it (`added_by`),
    // and the own installation's views read only its own (NULL). The own installation's ID comes from the singleton, or from the
    // configured installation (temp.registry_migration_context) when it never synced.
    id: '0002_installations',
    sql: `
CREATE TABLE installations (
  id TEXT PRIMARY KEY,
  self INTEGER NOT NULL CHECK (self IN (0, 1)),
  kind TEXT NOT NULL CHECK (kind IN ('ops', 'agents', 'suite')),
  tenant TEXT,
  origin TEXT,
  profile TEXT,
  release_version TEXT,
  manifest_digest TEXT,
  plan_digest TEXT,
  phase TEXT CHECK (phase IN ('activating', 'complete')),
  revision INTEGER NOT NULL DEFAULT 0,
  link_protocol INTEGER,
  status TEXT NOT NULL CHECK (status IN ('pending', 'active', 'suspended', 'left')),
  trust TEXT,
  backup_key TEXT,
  sync_revision INTEGER,
  observations_revision INTEGER,
  setup_revision INTEGER,
  setup_snapshot_revision INTEGER,
  sync_digest TEXT,
  link_epoch INTEGER NOT NULL DEFAULT 0,
  history_floor INTEGER NOT NULL DEFAULT 0,
  joined_at TEXT,
  last_seen_at TEXT,
  updated_at TEXT NOT NULL,
  CHECK ((self = 1 AND kind <> 'agents') OR (self = 0 AND kind = 'agents'))
) STRICT;
CREATE UNIQUE INDEX installations_self ON installations (self) WHERE self = 1;
CREATE TABLE agent_setup_item_updates (
  installation_id TEXT NOT NULL REFERENCES installations(id) ON DELETE CASCADE,
  item_id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('pending', 'done', 'skipped')),
  PRIMARY KEY (installation_id, item_id)
) STRICT;
INSERT INTO installations (id, self, kind, origin, profile, release_version, manifest_digest, plan_digest, phase, revision, status, updated_at)
  SELECT id, 1, 'suite', origin, profile, release_version, manifest_digest, plan_digest, phase, revision, 'active', updated_at FROM installation WHERE singleton = 1;
CREATE TABLE installed_products_scoped (
  installation_id TEXT NOT NULL,
  product_id TEXT NOT NULL REFERENCES catalog_products(id) ON DELETE CASCADE,
  inventory_host TEXT,
  version TEXT,
  image TEXT,
  image_digest TEXT,
  status TEXT NOT NULL CHECK (status IN ('activating', 'installed', 'external')),
  installed_at TEXT,
  updated_at TEXT NOT NULL,
  release_version TEXT,
  connection_json TEXT NOT NULL,
  PRIMARY KEY (installation_id, product_id)
) STRICT;
INSERT INTO installed_products_scoped (installation_id, product_id, inventory_host, version, image, image_digest, status, installed_at, updated_at, release_version, connection_json)
  SELECT COALESCE((SELECT id FROM installation WHERE singleton = 1), (SELECT installation FROM temp.registry_migration_context)),
    product_id, inventory_host, version, image, image_digest, status, installed_at, updated_at, release_version, connection_json
  FROM installed_products;
DROP TABLE installed_products;
ALTER TABLE installed_products_scoped RENAME TO installed_products;
DROP TABLE installation;
ALTER TABLE catalog_products ADD COLUMN added_by TEXT;
CREATE TABLE catalog_versions_scoped (
  product_id TEXT NOT NULL REFERENCES catalog_products(id) ON DELETE CASCADE,
  version TEXT NOT NULL,
  image TEXT NOT NULL,
  image_digest TEXT NOT NULL,
  storage_format TEXT,
  release_version TEXT NOT NULL,
  recorded_at TEXT NOT NULL,
  added_by TEXT
) STRICT;
INSERT INTO catalog_versions_scoped (product_id, version, image, image_digest, storage_format, release_version, recorded_at)
  SELECT product_id, version, image, image_digest, storage_format, release_version, recorded_at FROM catalog_versions ORDER BY rowid;
DROP TABLE catalog_versions;
ALTER TABLE catalog_versions_scoped RENAME TO catalog_versions;
CREATE UNIQUE INDEX catalog_versions_identity ON catalog_versions (product_id, version, image_digest, COALESCE(added_by, ''));
ALTER TABLE history ADD COLUMN installation_id TEXT;
CREATE INDEX history_scope ON history (installation_id, subject, sequence);
`,
  },
];

export const checksum = (sql: string): string => createHash('sha256').update(sql).digest('hex');

export class PendingMigrations extends Error {
  constructor(public readonly pending: string[]) {
    super(`Hive Registry schema has pending migrations: ${pending.join(', ')}`);
  }
}

function applied(db: DatabaseSync): Map<string, string> {
  db.exec('CREATE TABLE IF NOT EXISTS schema_migrations (id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, applied_at TEXT NOT NULL) STRICT');
  const rows = db.prepare('SELECT id, sha256 FROM schema_migrations').all() as Array<{ id: string; sha256: string }>;
  return new Map(rows.map((row) => [row.id, row.sha256]));
}

/**
 * Verifies recorded migrations and applies pending ones. An empty database always gets
 * its baseline: a release that adds the registry to an existing installation starts it
 * with automatic migrations disabled. Existing data changes only when explicitly allowed.
 */
export function migrate(db: DatabaseSync, allowExisting: boolean, now = (): string => new Date().toISOString(), context: MigrationContext = {}): string[] {
  const recorded = applied(db);
  const known = new Map(migrations.map((entry) => [entry.id, checksum(entry.sql)]));
  for (const [id, sha] of recorded) {
    const expected = known.get(id);
    if (!expected) throw new Error(`Hive Registry data has an unknown migration ${id}; this image is older than the data`);
    if (expected !== sha) throw new Error(`Hive Registry migration ${id} changed after it was applied`);
  }
  const pending = migrations.filter((entry) => !recorded.has(entry.id));
  if (pending.length && recorded.size && !allowExisting) throw new PendingMigrations(pending.map((entry) => entry.id));
  if (!pending.length) return [];
  // Values a migration may read but that are not data: the configured installation. A temp
  // table lives only on this connection and is never part of the database file.
  db.exec('CREATE TEMP TABLE IF NOT EXISTS registry_migration_context (installation TEXT)');
  db.exec('DELETE FROM temp.registry_migration_context');
  db.prepare('INSERT INTO temp.registry_migration_context VALUES (?)').run(context.installation ?? null);
  try {
    for (const entry of pending) {
      db.exec('BEGIN IMMEDIATE');
      try {
        db.exec(entry.sql);
        db.prepare('INSERT INTO schema_migrations VALUES (?, ?, ?)').run(entry.id, checksum(entry.sql), now());
        db.exec('COMMIT');
      } catch (error) {
        db.exec('ROLLBACK');
        if (entry.id === '0002_installations' && error instanceof Error && /NOT NULL constraint failed: installed_products_scoped\.installation_id/.test(error.message))
          throw new Error('Hive Registry migration 0002_installations needs the configured installation ID: the data records products but no installation');
        throw error;
      }
    }
  } finally {
    db.exec('DROP TABLE IF EXISTS temp.registry_migration_context');
  }
  return pending.map((entry) => entry.id);
}

export type MigrationContext = { installation?: string };
