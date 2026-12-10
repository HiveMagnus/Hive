import type { Capabilities, Connection } from './schema.js';
import { capabilityVersion } from './schema.js';
import { canonicalSetupItem, emptyConnection, type HistoryRow, type InstallationReader, type InstallationRow, type InstalledRow, type ProductRow, type VersionRow } from './store.js';

// Field exposure lives here and only here. These are explicit allowlists: a new column
// reaches a response only by being named below. The public view carries no more than the
// kind of information the console's public runtime.json already holds: product names,
// same-origin paths and public links. Versions, digests, inventory hosts, internal
// endpoints and timestamps need a registry credential.
const connectionOf = (row: InstalledRow | undefined): Connection => (row ? (JSON.parse(row.connection_json) as Connection) : emptyConnection);
const dependenciesOf = (row: ProductRow): string[] => JSON.parse(row.dependencies_json) as string[];
// Products that offer no capability omit the field. A connection stored before capabilities
// existed has none.
const capabilitiesOf = (connection: Connection): { capabilities?: Capabilities } =>
  connection.capabilities && Object.keys(connection.capabilities).length
    ? { capabilities: Object.fromEntries(Object.entries(connection.capabilities).map(([name, capability]) => [name, { path: capability.path }])) }
    : {};

// Dotted numeric versions, compared part by part; a missing part counts as 0.
function compareVersions(left: string, right: string): number {
  const a = left.split('.').map(Number), b = right.split('.').map(Number);
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? 0) - (b[index] ?? 0);
    if (difference) return Math.sign(difference);
  }
  return 0;
}

export type ServiceCapabilityView = { name: string; since: string; confirmed: boolean };

/**
 * The service capabilities a product's connection offers. With a recorded numeric version, only
 * those whose `since` it reaches. They are `confirmed: true` only once the controller recorded the
 * product as running that version: `installed` (a sync's completion, after hive.sh observed the
 * signed image running and healthy) or `external` (an externally managed product, whose version
 * the operator records). While it is `activating` (an install, upgrade or rollback that has not
 * completed, or one that failed and is held) the product may still run its previous version, so
 * they are `confirmed: false`. Without a comparable version (an external product, an externally
 * managed product without a version, or a version such as 3.3.0-rc.1), every declared one,
 * `confirmed: false`. Unconfirmed, the reader compares `since` with the version the product
 * reports. `name` narrows the list to that capability; an unconfirmed entry is still offered.
 */
export function serviceCapabilitiesOf(installed: InstalledRow | undefined, name?: string): ServiceCapabilityView[] {
  const declared = connectionOf(installed).serviceCapabilities ?? [];
  const version = installed?.version && capabilityVersion.safeParse(installed.version).success ? installed.version : null;
  const running = version !== null && (installed?.status === 'installed' || installed?.status === 'external');
  return declared
    .filter((capability) => (version === null || compareVersions(version, capability.since) >= 0) && (name === undefined || capability.name === name))
    .map((capability) => ({ name: capability.name, since: capability.since, confirmed: running }));
}

export function publicProductVisible(row: ProductRow): boolean {
  return row.public === 1;
}

function productDetails(row: ProductRow, installed: InstalledRow | undefined) {
  return {
    id: row.id,
    displayName: row.display_name,
    description: row.description,
    links: { repository: row.repository_url, documentation: row.documentation_url, license: row.license_url, licenseSpdx: row.license_spdx },
    consoleSection: row.console_section,
    required: row.required === 1,
    installed: installed?.status === 'installed' || installed?.status === 'external',
    ...capabilitiesOf(connectionOf(installed)),
  };
}

export function publicProduct(row: ProductRow, installed: InstalledRow | undefined, store: InstallationReader) {
  return {
    ...productDetails(row, installed),
    dependencies: dependenciesOf(row).filter((name) => {
      const dependency = store.product(name);
      return dependency ? publicProductVisible(dependency) : false;
    }),
  };
}

const versionView = (row: VersionRow) => ({ version: row.version, image: row.image, imageDigest: row.image_digest, storageFormat: row.storage_format, release: row.release_version, recordedAt: row.recorded_at });

export function privateProduct(row: ProductRow, installed: InstalledRow | undefined, store: InstallationReader, pins?: ReadonlySet<string>) {
  return {
    ...productDetails(row, installed),
    dependencies: dependenciesOf(row),
    kind: row.kind,
    source: row.source,
    public: row.public === 1,
    offered: row.offered === 1,
    versions: (pins ? store.pinnedVersions(row.id, pins) : store.versions(row.id)).map(versionView),
    installation: installed
      ? { inventoryHost: installed.inventory_host, version: installed.version, image: installed.image, imageDigest: installed.image_digest, status: installed.status, installedAt: installed.installed_at, updatedAt: installed.updated_at, release: installed.release_version }
      : null,
  };
}

function connectionDetails(row: ProductRow, connection: Connection) {
  return { id: row.id, consolePath: connection.consolePath, browserPrefix: connection.browserPrefix, nativeApis: connection.nativeApis, documentation: row.documentation_url, ...capabilitiesOf(connection) };
}

export function publicConnection(row: ProductRow, installed: InstalledRow | undefined) {
  return connectionDetails(row, connectionOf(installed));
}

// Service capabilities are private like internal endpoints and versions: their `since` and
// `confirmed` tell the product version apart. A product that offers none omits the field.
export function privateConnection(row: ProductRow, installed: InstalledRow | undefined, capability?: string) {
  const connection = connectionOf(installed);
  const offered = serviceCapabilitiesOf(installed, capability);
  return {
    ...connectionDetails(row, connection), inventoryHost: installed?.inventory_host ?? null, internalEndpoints: connection.internalEndpoints,
    ...(offered.length ? { serviceCapabilities: offered } : {}),
  };
}

// The setup checklist tells a reader what is still unfinished on this installation, such as an
// administrator whose first password is not yet changed, so only an authenticated caller gets
// it: a signed-in administrator (HiveXUI) or the installer credentials. Its items carry titles,
// hive.sh command lines and repository doc anchors only, which the schema enforces, and its
// `updatedAt` is the one timestamp these views carry. A registry that never received a checklist
// omits the field, as the public view always does.
function setupOf(store: InstallationReader) {
  const setup = store.setup();
  return setup ? { setup: { items: setup.items.map(canonicalSetupItem), updatedAt: setup.updatedAt } } : {};
}

/**
 * Suite v4 fields: the installation's kind and the tenant. A v3 installation (`suite`, no tenant)
 * omits both, so it answers exactly as before. An Agent server's record carries the tenant of the
 * registry it is linked to.
 */
export function kindOf(installation: InstallationRow | undefined, tenant: string | null | undefined) {
  if (!installation || (installation.kind === 'suite' && !tenant)) return {};
  return { kind: installation.kind, ...(tenant ? { tenant } : {}) };
}

export function publicInstallation(installation: InstallationRow | undefined, configured: string, store: InstallationReader, tenant = installation?.tenant) {
  return {
    schema: 1,
    id: installation?.id ?? configured,
    ...kindOf(installation, tenant),
    products: store.installed().filter((row) => {
      const product = store.product(row.product_id);
      return product !== undefined && publicProductVisible(product) && row.status !== 'activating';
    }).map((row) => row.product_id),
  };
}

/** The public summary with the setup checklist, for a signed-in administrator. */
export function signedInInstallation(installation: InstallationRow | undefined, configured: string, store: InstallationReader, tenant = installation?.tenant) {
  return { ...publicInstallation(installation, configured, store, tenant), ...setupOf(store) };
}

// A record has a release once its installation synced: the own one from its first sync on, an
// Agent server's only after its first sync, not when the link created it.
const releaseOf = (installation: InstallationRow | undefined) =>
  installation?.release_version != null && installation.manifest_digest !== null && installation.plan_digest !== null
    ? { version: installation.release_version, manifestDigest: installation.manifest_digest, planDigest: installation.plan_digest }
    : null;

export function privateInstallation(installation: InstallationRow | undefined, configured: string, store: InstallationReader, tenant = installation?.tenant) {
  const hosts = [...new Set(store.installed().flatMap((row) => (row.inventory_host ? [row.inventory_host] : [])))].sort();
  return {
    ...signedInInstallation(installation, configured, store, tenant),
    origin: installation?.origin ?? null,
    profile: installation?.profile ?? null,
    release: releaseOf(installation),
    phase: installation?.phase ?? null,
    revision: installation?.revision ?? 0,
    updatedAt: installation?.updated_at ?? null,
    hosts,
    ...(installation?.kind === 'agents' ? { link: linkOf(installation) } : {}),
  };
}

/**
 * An Agent server's link as the Ops controller recorded it, and the outbox revisions applied.
 * `epoch` counts the links: it rises when the server joins again or answers at another origin,
 * which clears the record and its applied revisions.
 */
function linkOf(row: InstallationRow) {
  return {
    status: row.status, protocol: row.link_protocol, epoch: row.link_epoch, trust: row.trust, backupKey: row.backup_key, joinedAt: row.joined_at, lastSeenAt: row.last_seen_at,
    applied: { sync: row.sync_revision, observations: row.observations_revision, setup: row.setup_revision },
  };
}

/** GET /v1/agent-servers: one entry per Agent server (see inventory-contract.ts). */
export function agentServerSummary(row: InstallationRow, reader: InstallationReader) {
  const release = releaseOf(row);
  return {
    id: row.id,
    kind: 'agents' as const,
    status: row.status,
    origin: row.origin,
    release: release ? { version: release.version, manifestDigest: release.manifestDigest } : null,
    phase: row.phase,
    revision: row.revision,
    linkProtocol: row.link_protocol,
    products: reader.installed().filter((installed) => installed.status !== 'activating').map((installed) => installed.product_id),
    joinedAt: row.joined_at,
    lastSeenAt: row.last_seen_at,
    updatedAt: row.updated_at,
  };
}

const digestOf = (image: string): string => image.slice(image.indexOf('@') + 1);

/**
 * GET /v1/inventory: the signed release's pins beside what each host reports (see
 * inventory-contract.ts). Its own allowlist: internal endpoints, origins and plan digests stay out.
 */
export function inventoryView(installation: InstallationRow | undefined, configured: string, store: InstallationReader, tenant = installation?.tenant, scope: 'own' | 'agent' = 'own') {
  const observed = store.observations();
  const hosts = observed?.hosts ?? [];
  // Pins from the manifest the hosts keep, for products the installation does not run itself.
  const manifestPin = (id: string) => {
    for (const host of hosts) {
      const pin = host.catalog?.find((entry) => entry.id === id);
      if (pin) return { version: pin.version, image: pin.image, imageDigest: digestOf(pin.image) };
    }
    return null;
  };
  // The catalog is the tenant's: an Agent server's inventory lists what that server runs.
  const listed = (row: ProductRow): boolean => (scope === 'agent' ? store.installedProduct(row.id) !== undefined : row.source === 'external' || row.offered === 1);
  const components = store.products().filter(listed).map((row) => {
    const installed = store.installedProduct(row.id);
    const deployed = row.source === 'release' && installed && installed.status !== 'external' && installed.image && installed.image_digest;
    return {
      id: row.id,
      displayName: row.display_name,
      kind: row.kind,
      source: row.source,
      status: installed ? installed.status : 'not-installed',
      inventoryHost: installed?.inventory_host ?? null,
      pinned: row.source === 'external' ? null : deployed ? { version: installed.version, image: installed.image!, imageDigest: installed.image_digest! } : manifestPin(row.id),
      recorded: row.source === 'external' ? { version: installed?.version ?? null, imageDigest: installed?.image_digest ?? null } : null,
    };
  });
  return {
    schema: 1,
    installationId: installation?.id ?? configured,
    ...kindOf(installation, tenant),
    release: releaseOf(installation) ? { version: installation!.release_version!, manifestDigest: installation!.manifest_digest! } : null,
    phase: installation?.phase ?? null,
    observedAt: observed?.observedAt ?? null,
    components,
    hosts: hosts.map((host) => ({
      host: host.host, active: host.active, unreachable: host.unreachable, receipt: host.receipt, transactionPhase: host.transactionPhase, catalog: host.catalog,
      services: host.services.map((service) => ({ service: service.service, image: service.image, runningImage: service.runningImage, imageId: service.imageId, imageMatches: service.imageMatches, state: service.state, health: service.health })),
    })),
  };
}

// An Agent server's entry names it; the registry's own entries read as before.
export const historyView = (row: HistoryRow) => ({
  sequence: row.sequence, recordedAt: row.recorded_at, actor: row.actor, operation: row.operation, subject: row.subject, change: JSON.parse(row.change_json) as unknown,
  ...(row.installation_id !== null ? { installation: row.installation_id } : {}),
});
