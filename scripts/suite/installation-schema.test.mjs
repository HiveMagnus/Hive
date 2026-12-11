// examples/installation.schema.json and the controller's hive_validate accept the same keys.
// Guided-setup output is checked against the schema by interactive.test.py; this covers the
// hand-written shapes (native migration, sudo password files) and refusals on both sides.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { validateInstallation } from './installation-schema.mjs';

const root = resolve(import.meta.dirname, '../..');
const example = JSON.parse(readFileSync(join(root, 'examples/installation.json'), 'utf8'));
const opsBootstrap = { ...example.bootstrap, opsLinkCaFile: '/opt/hive/config/ops-ca.pem' };

function controllerAccepts(config) {
  const directory = mkdtempSync(join(tmpdir(), 'hive schema-'));
  try {
    const file = join(directory, 'installation.json');
    writeFileSync(file, JSON.stringify(config));
    return spawnSync('bash', ['scripts/suite/test-installation-schema-controller.sh', file], {
      cwd: root,
      encoding: 'utf8',
    }).status === 0;
  } finally { rmSync(directory, { recursive: true, force: true }); }
}

const native = {
  schema: 1, installation: 'primary', release: '0.1.0', profile: 'custom', origin: 'https://hive.example.com',
  hosts: { control: { target: 'deploy@hive.example.com', directory: '/opt/hive-suite', sudoPasswordFile: '/secure/primary-sudo-password' } },
  components: { 'hive-registry': { host: 'control' }, hivexui: { host: 'control' },
    ingress: { host: 'control', envFile: '/opt/hive-suite/config/ingress.env', configDirectory: '/opt/hive-suite/config/ingress' } },
  agents: [], inference: [],
  console: { host: 'control', bindAddress: '0.0.0.0', httpsPort: 443, runtimeFile: '/opt/hive-suite/config/runtime.json',
    nativeListeners: [{ port: 4020, component: 'emberpath' }, { port: 4200, component: 'oathweave' }],
    networkSubnet: '10.200.0.0/24', edgeSubnet: '10.201.0.0/24' },
  nativeMigration: { schema: 1, expectedHost: 'hive', machineIdSHA256: 'a'.repeat(64),
    source: { root: '/', serviceManager: 'systemd', qdrantContainer: 'qdrant' },
    browserIssuer: 'https://hive.example.com/api/oathweave', reviewedLinksFile: '/secure/primary-links.json',
    adminAccount: { subject: 'user-1', username: 'admin', tokenFile: '/secure/primary-reset-token' },
    dataAliases: { hiveskills: '/opt/hive-skills/shared/data' },
    imageRegistry: { server: 'ghcr.io', username: 'deploy', passwordFile: '/root/registry-token' } },
};

test('the published example matches the schema and the controller', () => {
  assert.deepEqual(validateInstallation(example), []);
  assert.ok(controllerAccepts(example));
});

test('native migration, sudo password files and edge subnets are in the schema', () => {
  assert.deepEqual(validateInstallation(native), []);
  assert.ok(controllerAccepts(native), 'the controller refused the native-migration sample');
});

test('container limits are in the schema', () => {
  const config = { ...structuredClone(example), containerLimits: { '*': { pids: 2048 }, [Object.keys(example.components)[0]]: { memory: '512m', cpus: 1.5 } } };
  assert.deepEqual(validateInstallation(config), []);
  assert.ok(controllerAccepts(config));
  config.containerLimits['*'].swap = '1g';
  assert.notDeepEqual(validateInstallation(config), []);
  assert.equal(controllerAccepts(config), false);
});

test('suite 4 kinds, the tenant and the Ops link are in the schema', () => {
  const ops = { ...structuredClone(example), kind: 'ops', tenant: 'example', bootstrap: opsBootstrap };
  const link = { url: 'https://ops.example.com', installation: 'ops', agentServerId: 'agents-1', linkProtocol: 1, caFile: '/opt/hive/config/ops-ca.pem' };
  const agents = { ...structuredClone(example), kind: 'agents', tenant: 'example', ops: link };
  const accepted = [ops, agents,
    { ...structuredClone(example), kind: 'agents' },
    { ...agents, ops: { url: 'https://ops.example.com:8443', installation: 'ops', linkProtocol: 2 } }];
  for (const config of accepted) {
    assert.deepEqual(validateInstallation(config), [], JSON.stringify(config.ops ?? config.kind));
    assert.ok(controllerAccepts(config), JSON.stringify(config.ops ?? config.kind));
  }
  // A file without a kind is a suite 3 installation and takes none of the new keys.
  assert.equal('kind' in example || 'tenant' in example || 'ops' in example, false);
  for (const mutate of [
    (c) => { c.kind = 'suite'; },
    (c) => { c.kind = 'agent-servers'; },
    (c) => { delete c.kind; },
    (c) => { delete c.kind; delete c.ops; },
    (c) => { delete c.kind; delete c.tenant; },
    (c) => { c.kind = 'ops'; },
    (c) => { c.hosts.extra = { ...c.hosts.control }; },
    (c) => { c.tenant = 'Example Tenant'; },
    (c) => { c.ops = 'https://ops.example.com'; },
    (c) => { c.ops.url = 'http://ops.example.com'; },
    (c) => { c.ops.url = 'https://ops.example.com/api'; },
    (c) => { delete c.ops.url; },
    (c) => { delete c.ops.installation; },
    (c) => { delete c.ops.linkProtocol; },
    (c) => { c.ops.linkProtocol = 0; },
    (c) => { c.ops.linkProtocol = '1'; },
    (c) => { c.ops.linkProtocol = 1.5; },
    (c) => { c.ops.agentServerId = 'Agents 1'; },
    (c) => { c.ops.caFile = '/opt/hive/../ops-ca.pem'; },
    (c) => { c.ops.token = 'x'; },
    (c) => { c.ops.agentServer = 'agents-1'; },
  ]) {
    const config = structuredClone(agents); mutate(config);
    const shown = JSON.stringify({ kind: config.kind, tenant: config.tenant, ops: config.ops });
    assert.notDeepEqual(validateInstallation(config), [], shown);
    assert.equal(controllerAccepts(config), false, shown);
  }
  // The existing external Magnus block is unchanged by a kind.
  const external = structuredClone(example);
  external.external = { magnus: { url: 'https://magnus.example.com' } };
  assert.deepEqual(validateInstallation(external), []);
  assert.deepEqual(validateInstallation({ ...external, kind: 'ops', bootstrap: opsBootstrap }), []);
});

test('fresh Ops needs a link trust anchor and other installation kinds refuse that field', () => {
  for (const config of [
    { ...structuredClone(example), kind: 'ops' },
    { ...structuredClone(example), bootstrap: opsBootstrap },
    { ...structuredClone(example), kind: 'agents', bootstrap: opsBootstrap },
  ]) {
    assert.notDeepEqual(validateInstallation(config), []);
    assert.equal(controllerAccepts(config), false);
  }
});

test('unknown keys are refused by both', () => {
  for (const mutate of [
    (c) => { c.unknown = true; },
    (c) => { c.hosts.control.password = 'x'; },
    (c) => { c.console.listeners = []; },
    (c) => { c.nativeMigration.sourceRoot = '/'; },
  ]) {
    const config = structuredClone(native); mutate(config);
    assert.notDeepEqual(validateInstallation(config), [], JSON.stringify(config));
    assert.equal(controllerAccepts(config), false, JSON.stringify(config));
  }
});

test('accepts a Hive 4 ingress CIDR policy and rejects it on suite 3', () => {
  const policy = { operators: ['192.0.2.0/24'], signIn: ['2001:db8::/64'], nodes: ['198.51.100.5/32'] };
  const ops = { ...structuredClone(example), kind: 'ops', firewall: policy, bootstrap: opsBootstrap };
  assert.deepEqual(validateInstallation(ops), []);
  assert.ok(controllerAccepts(ops));
  const legacy = { ...structuredClone(example), firewall: policy };
  assert.notDeepEqual(validateInstallation(legacy), []);
  assert.equal(controllerAccepts(legacy), false);
  assert.equal(controllerAccepts({ ...ops, firewall: { ...policy, clients: [] } }), false);
  const invalid = { ...ops, firewall: { operators: ['192.0.2.0/24 -j ACCEPT'] } };
  assert.notDeepEqual(validateInstallation(invalid), []);
  assert.equal(controllerAccepts(invalid), false);
});

test('the schema validator refuses keywords it does not implement', () => {
  const directory = mkdtempSync(join(tmpdir(), 'hive-schema-'));
  try {
    const schema = join(directory, 'schema.json');
    writeFileSync(schema, JSON.stringify({ type: 'object', oneOf: [] }));
    assert.throws(() => validateInstallation({}, schema), /Unsupported JSON Schema keyword oneOf/);
  } finally { rmSync(directory, { recursive: true, force: true }); }
});

test('the CLI accepts the example and fails on an invalid file', () => {
  const cli = join(root, 'scripts/suite/installation-schema.mjs');
  execFileSync('node', [cli, join(root, 'examples/installation.json')]);
  const directory = mkdtempSync(join(tmpdir(), 'hive-schema-'));
  try {
    const invalid = join(directory, 'invalid.json');
    writeFileSync(invalid, JSON.stringify({ ...example, profile: 'everything' }));
    assert.equal(spawnSync('node', [cli, invalid], { encoding: 'utf8' }).status, 1);
  } finally { rmSync(directory, { recursive: true, force: true }); }
});
