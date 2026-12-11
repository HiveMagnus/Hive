import { copyFileSync, existsSync, mkdtempSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { migrate } from './migrations.js';
import type { AgentObservationsRequest, AgentServerRecord, AgentSetupItemUpdate, AgentSyncRequest, CatalogEntry, Connection, ExternalProduct, InstalledEntry, ObservedHost, SetupItem, SyncRequest } from './schema.js';

export class Conflict extends Error {}
export class Missing extends Error {}
/** A refusal with its own status and code, which an Agent server's outbox acts on (docs/hive-registry-api.md, Writes and the outbox). */
export class Refusal extends Error {
  constructor(readonly status: number, readonly code: string, message: string, readonly details?: Record<string, unknown>) {
    super(message);
  }
}

export type InstallationKind = 'ops' | 'agents' | 'suite';
export type InstallationStatus = 'pending' | 'active' | 'suspended' | 'left';
export type InstallationRow = {
  id: string; self: number; kind: InstallationKind; tenant: string | null; origin: string | null; profile: string | null; release_version: string | null;
  manifest_digest: string | null; plan_digest: string | null; phase: 'activating' | 'complete' | null; revision: number; link_protocol: number | null;
  status: InstallationStatus; trust: string | null; backup_key: string | null; sync_revision: number | null; observations_revision: number | null;
  setup_revision: number | null; setup_snapshot_revision: number | null; sync_digest: string | null; link_epoch: number; history_floor: number; joined_at: string | null; last_seen_at: string | null; updated_at: string;
};
export type ProductRow = { id: string; added_by: string | null; source: 'release' | 'external'; kind: string; display_name: string; description: string; repository_url: string | null; documentation_url: string | null; license_url: string | null; license_spdx: string | null; console_section: string | null; required: number; dependencies_json: string; public: number; offered: number; updated_at: string };
export type InstalledRow = { installation_id: string; product_id: string; inventory_host: string | null; version: string | null; image: string | null; image_digest: string | null; status: 'activating' | 'installed' | 'external'; installed_at: string | null; updated_at: string; release_version: string | null; connection_json: string };
export type VersionRow = { product_id: string; version: string; image: string; image_digest: string; storage_format: string | null; release_version: string; recorded_at: string; added_by: string | null };
export type HistoryRow = { sequence: number; recorded_at: string; actor: string; operation: string; subject: string; change_json: string; installation_id: string | null };
export type WriteResult = { changes: number; revision: number };
/** An Agent server's write: `acknowledged` is the outbox revision the registry now holds for that kind of entry. */
export type AgentWriteResult = WriteResult & { acknowledged: number; duplicate?: true };
export type SetupState = { items: SetupItem[]; updatedAt: string };
export type ObservationState = { hosts: ObservedHost[]; observedAt: string };

/**
 * What the views read for one installation: the registry's own (RegistryStore itself), or one
 * Agent server's record (RegistryStore.agentServer). The catalog is the tenant's, shared by all.
 */
export interface InstallationReader {
  installation(): InstallationRow | undefined;
  installed(): InstalledRow[];
  installedProduct(id: string): InstalledRow | undefined;
  setup(): SetupState | undefined;
  observations(): ObservationState | undefined;
  products(): ProductRow[];
  product(id: string): ProductRow | undefined;
  versions(id: string): VersionRow[];
  pinnedVersions(id: string, versions: ReadonlySet<string>): VersionRow[];
}

const databaseFile = 'registry.sqlite';
const emptyConnection: Connection = { consolePath: null, browserPrefix: null, nativeApis: {}, internalEndpoints: {} };
type Recorder = (subject: string, change: unknown) => void;
// Where a write lands: the record whose revision it raises, and the history scope (NULL = own).
type Scope = { key: string; history: string | null };

export type OpenOptions = { dataDirectory: string; autoMigrate: boolean; readOnly: boolean; now?: () => string; installation?: string };

export function openDatabase(options: OpenOptions): DatabaseSync {
  const now = options.now ?? ((): string => new Date().toISOString());
  const context = options.installation ? { installation: options.installation } : {};
  if (options.readOnly) {
    // Rehearsal: the restored data is never opened for writing. A private copy of the
    // whole SQLite family, including any WAL, may be migrated in memory-backed /tmp;
    // the service then refuses all writes, so nothing can reach the restored files.
    const scratch = mkdtempSync(join(tmpdir(), 'hive-registry-'));
    const copy = join(scratch, databaseFile);
    const source = join(options.dataDirectory, databaseFile);
    if (existsSync(source)) {
      copyFileSync(source, copy);
      if (existsSync(`${source}-wal`)) copyFileSync(`${source}-wal`, `${copy}-wal`);
    }
    const db = new DatabaseSync(copy, { enableForeignKeyConstraints: true });
    migrate(db, true, now, context);
    return db;
  }
  const db = new DatabaseSync(join(options.dataDirectory, databaseFile), { enableForeignKeyConstraints: true });
  db.exec('PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA busy_timeout = 5000;');
  try {
    migrate(db, options.autoMigrate, now, context);
  } catch (error) {
    db.close();
    throw error;
  }
  return db;
}

export class RegistryStore implements InstallationReader {
  private readonly now: () => string;

  constructor(private readonly db: DatabaseSync, private readonly installationId: string, now?: () => string) {
    this.now = now ?? ((): string => new Date().toISOString());
  }

  ready(): boolean {
    this.db.prepare('SELECT 1').get();
    return true;
  }

  close(): void {
    this.db.close();
  }

  // ---------------------------------------------------------------------------------------
  // The registry's own installation: every route that existed before suite v4.

  installation(): InstallationRow | undefined {
    return this.db.prepare('SELECT * FROM installations WHERE self = 1').get() as InstallationRow | undefined;
  }

  /** The own installation's key: its record, or the configured ID before its first sync. */
  private ownKey(): string {
    return this.installation()?.id ?? this.installationId;
  }

  private get own(): Scope {
    return { key: this.ownKey(), history: null };
  }

  /**
   * The catalog as the own installation sees it: what its releases and its operator recorded.
   * A product only an Agent server added (`added_by`) is the tenant's, not listed here.
   */
  products(): ProductRow[] {
    return this.db.prepare('SELECT * FROM catalog_products WHERE added_by IS NULL ORDER BY id').all() as ProductRow[];
  }

  product(id: string): ProductRow | undefined {
    return this.db.prepare('SELECT * FROM catalog_products WHERE id = ? AND added_by IS NULL').get(id) as ProductRow | undefined;
  }

  /** The tenant's whole catalog, for Agent servers and for writes. */
  private catalog(): ProductRow[] {
    return this.db.prepare('SELECT * FROM catalog_products ORDER BY id').all() as ProductRow[];
  }

  private catalogProduct(id: string): ProductRow | undefined {
    return this.db.prepare('SELECT * FROM catalog_products WHERE id = ?').get(id) as ProductRow | undefined;
  }

  installed(): InstalledRow[] {
    return this.installedIn(this.ownKey());
  }

  installedProduct(id: string): InstalledRow | undefined {
    return this.installedProductIn(this.ownKey(), id);
  }

  private installedIn(key: string): InstalledRow[] {
    return this.db.prepare('SELECT * FROM installed_products WHERE installation_id = ? ORDER BY product_id').all(key) as InstalledRow[];
  }

  private installedProductIn(key: string, id: string): InstalledRow | undefined {
    return this.db.prepare('SELECT * FROM installed_products WHERE installation_id = ? AND product_id = ?').get(key, id) as InstalledRow | undefined;
  }

  // Every recorded image of each pinned version: a version keeps one row per image digest, as a
  // rebuilt image (a datastore's security rebuild, for example) records the same version again.
  pinnedVersions(id: string, versions: ReadonlySet<string>): VersionRow[] {
    return this.pinnedVersionsIn(null, id, versions);
  }

  versions(id: string): VersionRow[] {
    return this.versionsIn(null, id);
  }

  // Versions are recorded per installation: the own release's (NULL), or what one Agent server runs.
  // A version an Agent server reports never reaches the own installation's views, so it cannot
  // stand in for a pin of the signed release.
  private pinnedVersionsIn(scope: string | null, id: string, versions: ReadonlySet<string>): VersionRow[] {
    const read = this.db.prepare('SELECT * FROM catalog_versions WHERE product_id = ? AND version = ? AND added_by IS ? ORDER BY recorded_at, image_digest');
    return [...versions].flatMap((version) => read.all(id, version, scope) as VersionRow[]);
  }

  private versionsIn(scope: string | null, id: string): VersionRow[] {
    return this.db.prepare('SELECT * FROM catalog_versions WHERE product_id = ? AND added_by IS ? ORDER BY recorded_at, version').all(id, scope) as VersionRow[];
  }

  /**
   * The setup checklist is kept as history: each change records the whole list as `after`, so
   * the latest `setup` entry is the current list and its time is `updatedAt`. No table or column
   * holds it, so the storage format is unchanged, an older image ignores it, and a registry that
   * never received one has none. Each installation has its own (`installation_id`, NULL for this
   * registry's own).
   */
  setup(): SetupState | undefined {
    return this.setupIn(null);
  }

  /** An Agent server's entries count from its current link on: a re-join starts it afresh. */
  private floor(scope: string | null): number {
    return scope === null ? 0 : this.agentRow(scope)?.history_floor ?? 0;
  }

  private setupIn(scope: string | null): SetupState | undefined {
    const row = this.db.prepare("SELECT recorded_at, change_json FROM history WHERE subject = 'setup' AND installation_id IS ? AND sequence > ? ORDER BY sequence DESC LIMIT 1").get(scope, this.floor(scope)) as { recorded_at: string; change_json: string } | undefined;
    if (!row) return undefined;
    return { items: (JSON.parse(row.change_json) as { after: { items: SetupItem[] } }).after.items, updatedAt: row.recorded_at };
  }

  /** An operator settles one recorded item: done, skipped, or pending again. */
  updateSetupItem(id: string, status: SetupItem['status'], actor: string): WriteResult {
    return this.transaction(actor, 'setup', this.own, (record) => this.settleSetupItem(null, id, status, record));
  }

  private settleSetupItem(scope: string | null, id: string, status: SetupItem['status'], record: Recorder): void {
    const current = this.setupIn(scope);
    if (!current?.items.some((item) => item.id === id)) throw new Missing(`No setup item ${id} is recorded`);
    this.writeSetup(scope, current.items.map((item) => (item.id === id ? { ...item, status } : item)), record);
  }

  /**
   * The latest host observations, kept as history like the setup checklist, so the storage
   * format is unchanged and an older image ignores them. `observedAt` is when they were recorded.
   */
  observations(): ObservationState | undefined {
    return this.observationsIn(null);
  }

  private observationsIn(scope: string | null): ObservationState | undefined {
    const row = this.db.prepare("SELECT recorded_at, change_json FROM history WHERE subject = 'observations' AND installation_id IS ? AND sequence > ? ORDER BY sequence DESC LIMIT 1").get(scope, this.floor(scope)) as { recorded_at: string; change_json: string } | undefined;
    if (!row) return undefined;
    return { hosts: (JSON.parse(row.change_json) as { after: { hosts: ObservedHost[] } }).after.hosts, observedAt: row.recorded_at };
  }

  /**
   * Replaces the observations. An identical set observed again within the hour adds no history,
   * so frequent status checks do not grow it; a changed set, or an hour later, is recorded. The
   * installation revision is unchanged: observations are not part of the catalog.
   */
  recordObservations(hosts: ObservedHost[], actor: string): WriteResult {
    const changes = this.writeObservations(null, hosts, actor, this.now());
    return { changes, revision: this.installation()?.revision ?? 0 };
  }

  private writeObservations(scope: string | null, hosts: ObservedHost[], actor: string, timestamp: string): number {
    const current = this.observationsIn(scope);
    const next = JSON.stringify([...hosts].sort((a, b) => (a.host < b.host ? -1 : 1)));
    const fresh = current && Date.parse(timestamp) - Date.parse(current.observedAt) < 3_600_000;
    if (current && fresh && JSON.stringify(current.hosts) === next) return 0;
    this.db.prepare('INSERT INTO history (recorded_at, actor, operation, subject, change_json, installation_id) VALUES (?, ?, ?, ?, ?, ?)')
      .run(timestamp, actor, 'observe', 'observations', JSON.stringify({ after: { hosts: JSON.parse(next) as unknown } }), scope);
    return 1;
  }

  /** The whole history, every installation's: an Agent server's entries carry its ID. */
  history(after: number, limit: number): HistoryRow[] {
    return this.db.prepare('SELECT * FROM history WHERE sequence > ? ORDER BY sequence LIMIT ?').all(after, limit) as HistoryRow[];
  }

  /**
   * Reconciles the release's catalog and this installation's observed state in one
   * transaction. It writes only differences, so a retried or repeated install adds no
   * rows and no history. Externally managed products are never touched.
   */
  sync(request: SyncRequest): WriteResult {
    if (request.installation.id !== this.installationId) throw new Conflict('This registry belongs to another installation');
    const recorded = this.installation();
    if (recorded && recorded.id !== request.installation.id) throw new Conflict('This registry belongs to another installation');
    const scope: Scope = { key: request.installation.id, history: null };
    return this.transaction(request.actor, request.operation, scope, (record, timestamp) => {
      const current = this.installation();
      const samePlan = current?.plan_digest === request.release.planDigest && current.release_version === request.release.version && current.manifest_digest === request.release.manifestDigest;
      const phase = request.phase === 'complete' || (samePlan && current.phase === 'complete') ? 'complete' : 'activating';
      // `kind` and `tenant` are part of the record only once a suite v4 controller sends them, so a
      // v3 sync records exactly what it recorded before.
      const next = {
        id: request.installation.id, origin: request.installation.origin, profile: request.installation.profile, release_version: request.release.version,
        manifest_digest: request.release.manifestDigest, plan_digest: request.release.planDigest, phase,
        ...(request.installation.kind ? { kind: request.installation.kind } : {}), ...(request.installation.tenant ? { tenant: request.installation.tenant } : {}),
      } as const;
      if (!current || (Object.keys(next) as Array<keyof typeof next>).some((key) => current[key] !== next[key])) {
        record('installation', { before: current ? this.publicInstallationFields(current) : null, after: next });
        this.db.prepare(`INSERT INTO installations (id, self, kind, tenant, origin, profile, release_version, manifest_digest, plan_digest, phase, revision, status, updated_at)
          VALUES (?, 1, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'active', ?)
          ON CONFLICT (id) DO UPDATE SET kind = excluded.kind, tenant = excluded.tenant, origin = excluded.origin, profile = excluded.profile, release_version = excluded.release_version,
            manifest_digest = excluded.manifest_digest, plan_digest = excluded.plan_digest, phase = excluded.phase, updated_at = excluded.updated_at`)
          .run(next.id, request.installation.kind ?? current?.kind ?? 'suite', request.installation.tenant ?? current?.tenant ?? null, next.origin, next.profile, next.release_version, next.manifest_digest, next.plan_digest, next.phase, timestamp);
      }
      for (const entry of request.catalog) this.upsertCatalog(entry, request.release.version, timestamp, record);
      const offered = new Set(request.catalog.map((entry) => entry.id));
      for (const product of this.catalog()) {
        if (product.source === 'release' && product.offered === 1 && !offered.has(product.id)) {
          this.db.prepare('UPDATE catalog_products SET offered = 0, updated_at = ? WHERE id = ?').run(timestamp, product.id);
          record(`catalog:${product.id}`, { offered: [true, false] });
        }
      }
      for (const entry of request.installed) this.upsertInstalled(scope.key, entry, request.release.version, timestamp, record);
      if (request.setup) this.writeSetup(null, request.setup.items, record);
      if (request.phase === 'complete') this.removeAbsent(scope.key, request.installed, record);
    });
  }

  /** Adds or updates an externally managed product. Release-owned products are refused. */
  putExternal(id: string, product: ExternalProduct, actor: string): WriteResult {
    return this.transaction(actor, 'external', this.own, (record, timestamp) => {
      const existing = this.catalogProduct(id);
      // The own installation does not see it, but the tenant's catalog has that ID.
      if (existing?.added_by) throw new Conflict('An Agent server uses this product ID; choose another name');
      if (existing?.source === 'release') throw new Conflict('This product is owned by the release manifest; the installer records it');
      const links = product.links;
      const row = {
        display_name: product.displayName, description: product.description, repository_url: links.repository, documentation_url: links.documentation,
        license_url: links.license, license_spdx: links.licenseSpdx, console_section: product.consoleSection, dependencies_json: JSON.stringify(product.dependencies), public: product.public ? 1 : 0,
      };
      if (!existing || (Object.keys(row) as Array<keyof typeof row>).some((key) => existing[key] !== row[key])) {
        record(`catalog:${id}`, { externallyManaged: true, displayName: product.displayName, public: product.public });
        this.db.prepare(`INSERT INTO catalog_products (id, source, kind, display_name, description, repository_url, documentation_url, license_url, license_spdx, console_section, required, dependencies_json, public, offered, updated_at)
          VALUES (?, 'external', 'external', ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 0, ?)
          ON CONFLICT (id) DO UPDATE SET display_name = excluded.display_name, description = excluded.description, repository_url = excluded.repository_url, documentation_url = excluded.documentation_url,
            license_url = excluded.license_url, license_spdx = excluded.license_spdx, console_section = excluded.console_section, dependencies_json = excluded.dependencies_json, public = excluded.public, updated_at = excluded.updated_at`)
          .run(id, row.display_name, row.description, row.repository_url, row.documentation_url, row.license_url, row.license_spdx, row.console_section, row.dependencies_json, row.public, timestamp);
      }
      const key = this.ownKey();
      const current = this.installedProductIn(key, id);
      const connection = JSON.stringify(product.connection);
      if (!current || current.inventory_host !== product.inventoryHost || current.version !== product.version || current.image_digest !== product.imageDigest || current.connection_json !== connection) {
        record(`installed:${id}`, { inventoryHost: product.inventoryHost, version: product.version, imageDigest: product.imageDigest });
        this.db.prepare(`INSERT INTO installed_products (installation_id, product_id, inventory_host, version, image, image_digest, status, installed_at, updated_at, release_version, connection_json)
          VALUES (?, ?, ?, ?, NULL, ?, 'external', ?, ?, NULL, ?)
          ON CONFLICT (installation_id, product_id) DO UPDATE SET inventory_host = excluded.inventory_host, version = excluded.version, image_digest = excluded.image_digest, updated_at = excluded.updated_at, connection_json = excluded.connection_json`)
          .run(key, id, product.inventoryHost, product.version, product.imageDigest, timestamp, timestamp, connection);
      }
    });
  }

  deleteExternal(id: string, actor: string): WriteResult {
    return this.transaction(actor, 'external', this.own, (record) => {
      const existing = this.catalogProduct(id);
      // A product only an Agent server added is not the own installation's: as absent.
      if (!existing || existing.added_by) return;
      if (existing.source === 'release') throw new Conflict('This product is owned by the release manifest; the installer records it');
      this.db.prepare('DELETE FROM catalog_products WHERE id = ?').run(id);
      record(`catalog:${id}`, { removed: true });
    });
  }

  // ---------------------------------------------------------------------------------------
  // Agent servers (suite v4): one record each, written by that server only.

  /** Every Agent server's record, by ID. */
  agentServers(): InstallationRow[] {
    return this.db.prepare('SELECT * FROM installations WHERE self = 0 ORDER BY id').all() as InstallationRow[];
  }

  /** The reads of one Agent server's record, or undefined when the registry has none. */
  agentServer(id: string): InstallationReader | undefined {
    const row = this.agentRow(id);
    if (!row) return undefined;
    return {
      installation: () => this.agentRow(id),
      installed: () => this.installedIn(id),
      installedProduct: (product) => this.installedProductIn(id, product),
      setup: () => this.setupIn(id),
      observations: () => this.observationsIn(id),
      products: () => this.catalog(),
      product: (product) => this.catalogProduct(product),
      versions: (product) => this.versionsIn(id, product),
      pinnedVersions: (product, versions) => this.pinnedVersionsIn(id, product, versions),
    };
  }

  private agentRow(id: string): InstallationRow | undefined {
    return this.db.prepare('SELECT * FROM installations WHERE id = ? AND self = 0').get(id) as InstallationRow | undefined;
  }

  /**
   * Creates or updates an Agent server's record from the identity service's link (the Ops
   * controller's `agent-servers approve|suspend|revoke|reconcile`): its status, origin, link
   * protocol and fingerprints. The Agent server itself never writes these.
   */
  putAgentServer(id: string, update: AgentServerRecord, actor: string): WriteResult {
    if (id === this.ownKey() || id === this.installationId) throw new Conflict('This ID is the registry\'s own installation');
    const scope: Scope = { key: id, history: id };
    return this.transaction(actor, 'link', scope, (record, timestamp) => {
      const current = this.agentRow(id);
      const next = { status: update.status, origin: update.origin, link_protocol: update.linkProtocol, trust: update.trust, backup_key: update.backupKey };
      if (current && (Object.keys(next) as Array<keyof typeof next>).every((key) => current[key] === next[key])) return;
      // A new link: a server that left joins again (directly or through a pending request), or it answers at
      // another origin (a reinstall). Its outbox starts again at revision 1, so the record starts
      // afresh: no applied revisions, no release, no products, checklist or observations.
      // Suspension and resumption keep everything.
      // A record that was never active (a first approval) has nothing to clear.
      const relinked = current !== undefined && ((update.status === 'active' && (current.status === 'left' || current.status === 'pending') && current.joined_at !== null) || current.origin !== update.origin);
      const removed = relinked ? this.installedIn(id).map((row) => row.product_id) : [];
      record('agent-server', {
        before: current ? { status: current.status, origin: current.origin, linkProtocol: current.link_protocol, trust: current.trust, backupKey: current.backup_key } : null,
        after: update,
        ...(relinked ? { relinked: { epoch: current.link_epoch + 1, removed } } : {}),
      });
      const joined = relinked ? (update.status === 'active' ? timestamp : null) : current?.joined_at ?? (update.status === 'active' ? timestamp : null);
      this.db.prepare(`INSERT INTO installations (id, self, kind, status, origin, link_protocol, trust, backup_key, joined_at, revision, link_epoch, updated_at)
        VALUES (?, 0, 'agents', ?, ?, ?, ?, ?, ?, 0, 1, ?)
        ON CONFLICT (id) DO UPDATE SET status = excluded.status, origin = excluded.origin, link_protocol = excluded.link_protocol, trust = excluded.trust,
          backup_key = excluded.backup_key, joined_at = excluded.joined_at, updated_at = excluded.updated_at`)
        .run(id, update.status, update.origin, update.linkProtocol, update.trust, update.backupKey, joined, timestamp);
      if (relinked) {
        this.db.prepare('DELETE FROM installed_products WHERE installation_id = ?').run(id);
        this.db.prepare('DELETE FROM agent_setup_item_updates WHERE installation_id = ?').run(id);
        // History is append-only: the record reads its checklist and observations from after this entry.
        this.db.prepare(`UPDATE installations SET profile = NULL, release_version = NULL, manifest_digest = NULL, plan_digest = NULL, phase = NULL,
          sync_revision = NULL, observations_revision = NULL, setup_revision = NULL, setup_snapshot_revision = NULL, sync_digest = NULL, link_epoch = link_epoch + 1,
          history_floor = (SELECT max(sequence) FROM history) WHERE id = ?`).run(id);
      }
    });
  }

  /**
   * An Agent server's sync, as its controller sends it live or from its outbox. Every entry is the
   * whole installation state at `revision`, so the newest applied sync supersedes older syncs.
   * An older one is refused as stale, the same one again is acknowledged without a change,
   * and the same revision with other content is a conflict. Applied in one transaction, or not at all.
   */
  syncAgentServer(id: string, request: AgentSyncRequest): AgentWriteResult {
    if (request.installation.id !== id) throw new Refusal(409, 'installation_mismatch', 'The sync names another installation than its record');
    const row = this.writableAgent(id, request.epoch);
    if (row.origin !== request.installation.origin) throw new Refusal(409, 'origin_mismatch', 'The sync names another origin than the linked one');
    const digest = createHash('sha256').update(JSON.stringify(request)).digest('hex');
    const duplicate = this.checkRevision(row, row.sync_revision, request.revision, row.sync_digest === digest);
    if (duplicate) return duplicate;
    const scope: Scope = { key: id, history: id };
    const result = this.transaction(request.actor, request.operation, scope, (record, timestamp) => {
      const current = this.agentRow(id)!;
      const samePlan = current.plan_digest === request.release.planDigest && current.release_version === request.release.version && current.manifest_digest === request.release.manifestDigest;
      const phase = request.phase === 'complete' || (samePlan && current.phase === 'complete') ? 'complete' : 'activating';
      const next = { profile: request.installation.profile, release_version: request.release.version, manifest_digest: request.release.manifestDigest, plan_digest: request.release.planDigest, phase } as const;
      if ((Object.keys(next) as Array<keyof typeof next>).some((key) => current[key] !== next[key])) {
        record('installation', { before: this.publicInstallationFields(current), after: { id, ...next } });
        this.db.prepare('UPDATE installations SET profile = ?, release_version = ?, manifest_digest = ?, plan_digest = ?, phase = ?, updated_at = ? WHERE id = ?')
          .run(next.profile, next.release_version, next.manifest_digest, next.plan_digest, next.phase, timestamp, id);
      }
      // The catalog is the tenant's, owned by the Ops release: an Agent server only adds products it
      // does not know yet, and records the versions it runs under its own ID.
      for (const entry of request.catalog) this.addCatalog(id, entry, request.release.version, timestamp, record);
      for (const entry of request.installed) this.upsertInstalled(id, entry, request.release.version, timestamp, record);
      if (request.setup) this.applyAgentSetupSnapshot(id, request.setup.items, request.revision, record);
      if (request.phase === 'complete') this.removeAbsent(id, request.installed, record);
      this.db.prepare('UPDATE installations SET sync_revision = ?, sync_digest = ?, last_seen_at = ? WHERE id = ?')
        .run(request.revision, digest, timestamp, id);
    });
    return { ...result, acknowledged: request.revision };
  }

  /** An Agent server's host observations, with the same revision rule as its sync. */
  recordAgentObservations(id: string, { hosts, revision, epoch }: AgentObservationsRequest, actor: string): AgentWriteResult {
    const row = this.writableAgent(id, epoch);
    const duplicate = this.checkRevision(row, row.observations_revision, revision, true);
    if (duplicate) return duplicate;
    const timestamp = this.now();
    this.db.exec('BEGIN IMMEDIATE');
    let changes: number;
    try {
      changes = this.writeObservations(id, hosts, actor, timestamp);
      this.db.prepare('UPDATE installations SET observations_revision = ?, last_seen_at = ? WHERE id = ?').run(revision, timestamp, id);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    return { changes, revision: this.agentRow(id)!.revision, acknowledged: revision };
  }

  /** An Agent server settles one item of its own checklist; ordered with its syncs' checklists. */
  updateAgentSetupItem(id: string, item: string, { status, revision, epoch }: AgentSetupItemUpdate, actor: string): AgentWriteResult {
    const row = this.writableAgent(id, epoch);
    const prior = this.db.prepare('SELECT revision, status FROM agent_setup_item_updates WHERE installation_id = ? AND item_id = ?')
      .get(id, item) as { revision: number; status: SetupItem['status'] } | undefined;
    const applied = Math.max(row.setup_snapshot_revision ?? 0, prior?.revision ?? 0);
    const duplicate = this.checkRevision(row, applied, revision, prior?.revision !== revision || prior.status === status);
    if (duplicate) return duplicate;
    const result = this.transaction(actor, 'setup', { key: id, history: id }, (record, timestamp) => {
      this.settleSetupItem(id, item, status, record);
      this.db.prepare(`INSERT INTO agent_setup_item_updates (installation_id, item_id, revision, status) VALUES (?, ?, ?, ?)
        ON CONFLICT (installation_id, item_id) DO UPDATE SET revision = excluded.revision, status = excluded.status`)
        .run(id, item, revision, status);
      this.db.prepare('UPDATE installations SET setup_revision = max(COALESCE(setup_revision, 0), ?), last_seen_at = ? WHERE id = ?')
        .run(revision, timestamp, id);
    });
    return { ...result, acknowledged: revision };
  }

  private writableAgent(id: string, epoch: number): InstallationRow {
    const row = this.agentRow(id);
    if (!row) throw new Refusal(404, 'unknown_agent_server', 'No Agent server with this ID is linked');
    if (row.status !== 'active') throw new Refusal(409, 'agent_server_inactive', `This Agent server is ${row.status}`, { status: row.status });
    if (epoch !== row.link_epoch) throw new Refusal(409, 'link_epoch_mismatch', 'The write names a different Agent server link epoch', { epoch: row.link_epoch });
    return row;
  }

  /** Undefined when the write applies; the acknowledgement of a duplicate; throws for an older or conflicting one. */
  private checkRevision(row: InstallationRow, applied: number | null, revision: number, sameContent: boolean): AgentWriteResult | undefined {
    if (applied === null || revision > applied) return undefined;
    if (revision < applied) throw new Refusal(409, 'stale_revision', 'A newer revision of this entry is already applied', { applied });
    if (!sameContent) throw new Refusal(409, 'revision_conflict', 'This revision was applied with other content', { applied });
    this.db.prepare('UPDATE installations SET last_seen_at = ? WHERE id = ?').run(this.now(), row.id);
    return { changes: 0, revision: row.revision, acknowledged: applied, duplicate: true };
  }

  // ---------------------------------------------------------------------------------------

  /** A snapshot supplies the checklist and picks up later status edits for the items it contains. */
  private applyAgentSetupSnapshot(id: string, items: SetupItem[], revision: number, record: Recorder): void {
    const newer = this.db.prepare('SELECT item_id, status FROM agent_setup_item_updates WHERE installation_id = ? AND revision > ?')
      .all(id, revision) as Array<{ item_id: string; status: SetupItem['status'] }>;
    const statuses = new Map(newer.map(({ item_id, status }) => [item_id, status]));
    this.writeSetup(id, items.map((item) => ({ ...item, status: statuses.get(item.id) ?? item.status })), record);
    this.db.prepare('DELETE FROM agent_setup_item_updates WHERE installation_id = ? AND revision <= ?').run(id, revision);
    this.db.prepare('UPDATE installations SET setup_snapshot_revision = ?, setup_revision = max(COALESCE(setup_revision, 0), ?) WHERE id = ?')
      .run(revision, revision, id);
  }

  /** Records the list only when it differs, so a retried sync adds no history. */
  private writeSetup(scope: string | null, items: SetupItem[], record: Recorder): void {
    const next = items.map(canonicalSetupItem);
    const current = this.setupIn(scope);
    if (current && JSON.stringify(current.items.map(canonicalSetupItem)) === JSON.stringify(next)) return;
    record('setup', { before: current ? current.items : null, after: { items: next } });
  }

  private publicInstallationFields(row: InstallationRow) {
    return { id: row.id, release_version: row.release_version, manifest_digest: row.manifest_digest, plan_digest: row.plan_digest, phase: row.phase };
  }

  /** A completed sync removes the release products it no longer lists. */
  private removeAbsent(key: string, installed: InstalledEntry[], record: Recorder): void {
    const present = new Set(installed.map((entry) => entry.id));
    for (const row of this.installedIn(key)) {
      const product = this.catalogProduct(row.product_id);
      if (product?.source === 'release' && !present.has(row.product_id)) {
        this.db.prepare('DELETE FROM installed_products WHERE installation_id = ? AND product_id = ?').run(key, row.product_id);
        record(`installed:${row.product_id}`, { removed: { inventoryHost: row.inventory_host, version: row.version, imageDigest: row.image_digest } });
      }
    }
  }

  private upsertCatalog(entry: CatalogEntry, release: string, timestamp: string, record: Recorder): void {
    const existing = this.catalogProduct(entry.id);
    if (existing?.source === 'external') throw new Conflict(`Product ${entry.id} is externally managed; remove it before a release can own that name`);
    const row = {
      kind: entry.kind, display_name: entry.displayName, description: entry.description, repository_url: entry.links.repository, documentation_url: entry.links.documentation,
      license_url: entry.links.license, license_spdx: entry.links.licenseSpdx, console_section: entry.consoleSection, required: entry.required ? 1 : 0,
      dependencies_json: JSON.stringify(entry.dependencies), public: entry.kind === 'datastore' ? 0 : 1, offered: 1,
    };
    // The own release takes over a product an Agent server added: from then on it is the own one's.
    if (!existing || existing.added_by || (Object.keys(row) as Array<keyof typeof row>).some((key) => existing[key] !== row[key])) {
      record(`catalog:${entry.id}`, { displayName: entry.displayName, kind: entry.kind, required: entry.required, offered: true });
      this.db.prepare(`INSERT INTO catalog_products (id, source, kind, display_name, description, repository_url, documentation_url, license_url, license_spdx, console_section, required, dependencies_json, public, offered, updated_at)
        VALUES (?, 'release', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?)
        ON CONFLICT (id) DO UPDATE SET added_by = NULL, kind = excluded.kind, display_name = excluded.display_name, description = excluded.description, repository_url = excluded.repository_url, documentation_url = excluded.documentation_url,
          license_url = excluded.license_url, license_spdx = excluded.license_spdx, console_section = excluded.console_section, required = excluded.required, dependencies_json = excluded.dependencies_json, public = excluded.public, offered = 1, updated_at = excluded.updated_at`)
        .run(entry.id, row.kind, row.display_name, row.description, row.repository_url, row.documentation_url, row.license_url, row.license_spdx, row.console_section, row.required, row.dependencies_json, row.public, timestamp);
    }
    this.addVersion(entry, release, timestamp, record);
  }

  /**
   * An Agent server's catalog entry: the product is added when unknown and never changed; it is the
   * tenant's, not offered by the own release, and the own installation's views do not list it
   * (`added_by`). Its versions are that server's own.
   */
  private addCatalog(installation: string, entry: CatalogEntry, release: string, timestamp: string, record: Recorder): void {
    const existing = this.catalogProduct(entry.id);
    if (existing?.source === 'external') throw new Conflict(`Product ${entry.id} is externally managed on the Ops installation`);
    if (!existing) {
      record(`catalog:${entry.id}`, { displayName: entry.displayName, kind: entry.kind, required: entry.required, offered: false });
      this.db.prepare(`INSERT INTO catalog_products (id, added_by, source, kind, display_name, description, repository_url, documentation_url, license_url, license_spdx, console_section, required, dependencies_json, public, offered, updated_at)
        VALUES (?, ?, 'release', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)`)
        .run(entry.id, installation, entry.kind, entry.displayName, entry.description, entry.links.repository, entry.links.documentation, entry.links.license, entry.links.licenseSpdx, entry.consoleSection, entry.required ? 1 : 0, JSON.stringify(entry.dependencies), entry.kind === 'datastore' ? 0 : 1, timestamp);
    }
    // The versions it runs are its own: recorded under its ID, never in the own release's list.
    this.addVersion(entry, release, timestamp, record, installation);
  }

  private addVersion(entry: CatalogEntry, release: string, timestamp: string, record: Recorder, scope: string | null = null): void {
    const version = entry.version;
    const inserted = this.db.prepare('INSERT OR IGNORE INTO catalog_versions (product_id, version, image, image_digest, storage_format, release_version, recorded_at, added_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .run(entry.id, version.version, version.image, version.imageDigest, version.storageFormat, release, timestamp, scope);
    if (inserted.changes) {
      record(`catalog:${entry.id}`, { versionAdded: version.version, imageDigest: version.imageDigest, storageFormat: version.storageFormat, release });
      return;
    }
    // The suite declares the storage format and can revise it while keeping the image pinned.
    const revised = this.db.prepare(`UPDATE catalog_versions SET storage_format = ?, release_version = ?, recorded_at = ?
      WHERE product_id = ? AND version = ? AND image_digest = ? AND image = ? AND added_by IS ? AND storage_format IS NOT ?`)
      .run(version.storageFormat, release, timestamp, entry.id, version.version, version.imageDigest, version.image, scope, version.storageFormat);
    if (revised.changes) record(`catalog:${entry.id}`, { storageFormatRevised: version.version, imageDigest: version.imageDigest, storageFormat: version.storageFormat, release });
  }

  private upsertInstalled(key: string, entry: InstalledEntry, release: string, timestamp: string, record: Recorder): void {
    if (entry.status === 'external') return this.upsertExternalUse(key, entry, release, timestamp, record);
    const current = this.installedProductIn(key, entry.id);
    const sameDeployment = current?.inventory_host === entry.inventoryHost && current.version === entry.version && current.image_digest === entry.imageDigest;
    // An interrupted retry of an already installed product must not look like new work.
    const status = entry.status === 'activating' && sameDeployment && current.status === 'installed' ? 'installed' : entry.status;
    const installedAt = status === 'installed' ? (sameDeployment && current.status === 'installed' ? current.installed_at : timestamp) : (sameDeployment ? (current.installed_at ?? null) : null);
    const connection = JSON.stringify(entry.connection);
    if (current && sameDeployment && current.status === status && current.connection_json === connection && current.release_version === release) return;
    record(`installed:${entry.id}`, {
      before: current ? { inventoryHost: current.inventory_host, version: current.version, imageDigest: current.image_digest, status: current.status } : null,
      after: { inventoryHost: entry.inventoryHost, version: entry.version, imageDigest: entry.imageDigest, status },
      release,
    });
    this.db.prepare(`INSERT INTO installed_products (installation_id, product_id, inventory_host, version, image, image_digest, status, installed_at, updated_at, release_version, connection_json)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT (installation_id, product_id) DO UPDATE SET inventory_host = excluded.inventory_host, version = excluded.version, image = excluded.image, image_digest = excluded.image_digest, status = excluded.status,
        installed_at = excluded.installed_at, updated_at = excluded.updated_at, release_version = excluded.release_version, connection_json = excluded.connection_json`)
      .run(key, entry.id, entry.inventoryHost, entry.version, entry.image, entry.imageDigest, status, installedAt, timestamp, release, connection);
  }

  /** A release product the installation uses but runs elsewhere: installed, with no host or image. */
  private upsertExternalUse(key: string, entry: Extract<InstalledEntry, { status: 'external' }>, release: string, timestamp: string, record: Recorder): void {
    const current = this.installedProductIn(key, entry.id);
    const connection = JSON.stringify(entry.connection);
    const same = current?.status === 'external' && current.inventory_host === null && current.image_digest === null;
    if (same && current.connection_json === connection && current.release_version === release) return;
    record(`installed:${entry.id}`, {
      before: current ? { inventoryHost: current.inventory_host, version: current.version, imageDigest: current.image_digest, status: current.status } : null,
      after: { inventoryHost: null, version: null, imageDigest: null, status: 'external' },
      release,
    });
    this.db.prepare(`INSERT INTO installed_products (installation_id, product_id, inventory_host, version, image, image_digest, status, installed_at, updated_at, release_version, connection_json)
      VALUES (?, ?, NULL, NULL, NULL, NULL, 'external', ?, ?, ?, ?)
      ON CONFLICT (installation_id, product_id) DO UPDATE SET inventory_host = NULL, version = NULL, image = NULL, image_digest = NULL, status = 'external',
        installed_at = excluded.installed_at, updated_at = excluded.updated_at, release_version = excluded.release_version, connection_json = excluded.connection_json`)
      .run(key, entry.id, same ? current.installed_at : timestamp, timestamp, release, connection);
  }

  private transaction(actor: string, operation: string, scope: Scope, work: (record: Recorder, timestamp: string) => void): WriteResult {
    const timestamp = this.now();
    let changes = 0;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      work((subject, change) => {
        changes += 1;
        this.db.prepare('INSERT INTO history (recorded_at, actor, operation, subject, change_json, installation_id) VALUES (?, ?, ?, ?, ?, ?)').run(timestamp, actor, operation, subject, JSON.stringify(change), scope.history);
      }, timestamp);
      if (changes) this.db.prepare('UPDATE installations SET revision = revision + 1, updated_at = ? WHERE id = ?').run(timestamp, scope.key);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    const row = this.db.prepare('SELECT revision FROM installations WHERE id = ?').get(scope.key) as { revision: number } | undefined;
    return { changes, revision: row?.revision ?? 0 };
  }
}

/** Fixed field order, and optional fields only when set. */
export function canonicalSetupItem(item: SetupItem): SetupItem {
  return {
    id: item.id, title: item.title, status: item.status, command: item.command, docs: item.docs,
    ...(item.product ? { product: item.product } : {}), ...(item.check ? { check: item.check } : {}),
  };
}

export { emptyConnection };
