// The requests behind registry-1x.json: writes that populate a 1.x registry the way hive.sh does
// (install, checklist, observations, external products, upgrade), every existing read with each
// kind of caller, and later writes (a rollback) replayed on the migrated copy. Fake data only.
const digest = (fill) => 'sha256:' + fill.repeat(64);
const image = (id, fill) => `registry.example.com/${id}@${digest(fill)}`;
const links = (id) => ({ repository: `https://example.com/${id}`, documentation: `https://example.com/${id}/docs`, license: `https://example.com/${id}/license`, licenseSpdx: 'Apache-2.0' });
const entry = (id, kind, version, fill, extra = {}) => ({
  id, kind, displayName: id.toUpperCase(), description: `Fixture ${id}`, links: links(id),
  consoleSection: kind === 'application' ? 'models' : null, required: id === 'hive-registry', dependencies: kind === 'application' && id !== 'hive-registry' ? ['hive-registry'] : [],
  version: { version, image: image(id, fill), imageDigest: digest(fill), storageFormat: `${id}-v1` }, ...extra,
});
const connection = (id, extra = {}) => ({ consolePath: `/${id}`, browserPrefix: `/api/${id}`, nativeApis: { [id]: `https://hive.example.com/api/${id}` }, internalEndpoints: { [id]: `https://${id}.internal.example.com:8443` }, ...extra });
const deployed = (id, version, fill, status, extra = {}) => ({ id, inventoryHost: 'control', version, image: image(id, fill), imageDigest: digest(fill), status, connection: connection(id, extra) });
const emberpathCapabilities = { capabilities: { 'events.v1': { path: '/hive/events' } }, serviceCapabilities: [{ name: 'retry-signal.v1', since: '2.6.0' }, { name: 'audit.v1', since: '9.0.0' }] };

const setupItems = (status) => [
  { id: 'magnus-agent-enrolled', title: 'Enroll the Magnus agent', status, command: './hive.sh magnus-agent install', docs: 'deployment/QUICKSTART.md#magnus-agent', product: 'magnus', check: 'magnus.agent' },
  { id: 'certificate-renewal', title: 'Renew the console certificate', status: 'pending', command: './hive.sh tls-refresh', docs: 'deployment/README.md' },
];
const release = (version, plan) => ({ version, manifestDigest: 'c'.repeat(64), planDigest: plan.repeat(64) });
const sync = (phase, operation, version, plan, catalog, installed, setup) => ({
  schema: 1, phase, operation, actor: 'hive.sh', installation: { id: 'fixture', origin: 'https://hive.example.com', profile: 'custom' },
  release: release(version, plan), catalog, installed, ...(setup ? { setup: { items: setup } } : {}),
});
const catalogV1 = [
  entry('hive-registry', 'application', '1.8.3', 'a'), entry('emberpath', 'application', '2.5.0', 'b'), entry('hivemem', 'application', '1.15.2', 'd'),
  entry('hivemem-qdrant', 'datastore', '1.12.0', 'e'), entry('hivexui', 'static-ui', '0.22.2', 'f'), entry('magnus', 'application', '4.5.5', '1'), entry('not-selected', 'application', '1.0.0', '2'),
];
const installedV1 = (status) => [
  deployed('hive-registry', '1.8.3', 'a', status), deployed('emberpath', '2.5.0', 'b', status), deployed('hivemem', '1.15.2', 'd', status),
  deployed('hivemem-qdrant', '1.12.0', 'e', status), deployed('hivexui', '0.22.2', 'f', status), { id: 'magnus', status: 'external', connection: connection('magnus') },
];
const catalogV2 = catalogV1.filter((item) => item.id !== 'not-selected').map((item) => (item.id === 'emberpath' ? entry('emberpath', 'application', '2.6.1', '3') : item));
const installedV2 = (status) => installedV1(status).filter((item) => item.id !== 'hivemem').map((item) => (item.id === 'emberpath' ? deployed('emberpath', '2.6.1', '3', status, emberpathCapabilities) : item));
const service = (name, fill, extra = {}) => ({ service: name, image: image(name, fill), runningImage: image(name, fill), imageId: digest('9'), imageMatches: true, state: 'running', health: 'healthy', ...extra });
const observations = (receipt) => ({
  schema: 1,
  hosts: [{
    host: 'control', active: true, unreachable: false, receipt: { version: receipt, digest: '227d003449ae500d6dbf5e20c2b7139c6a1af92a0e642c3a84a01a0093bd9824' }, transactionPhase: 'complete',
    catalog: [{ id: 'hive-registry', version: '1.8.3', image: image('hive-registry', 'a') }, { id: 'not-selected', version: '1.0.0', image: image('not-selected', '2') }],
    services: [service('hive-registry', 'a'), service('emberpath', '3', { health: '' }), service('hivexui', 'f', { runningImage: image('hivexui', '7'), imageMatches: false })],
  }, { host: 'worker', active: false, unreachable: true, services: [] }],
});
const external = (displayName, isPublic) => ({
  displayName, description: 'Operator recorded', public: isPublic, inventoryHost: 'worker', version: '0.3.0', imageDigest: digest('4'),
  connection: { consolePath: null, browserPrefix: null, nativeApis: {}, internalEndpoints: { api: 'https://external.internal.example.com:9000' } },
});

const write = (method, path, body, auth = 'write') => ({ method, path, auth, ...(body !== undefined ? { body } : {}) });

export const scenario = {
  installation: 'fixture',
  tokens: { public: undefined, read: 'r'.repeat(40), write: 'w'.repeat(40), user: 'u'.repeat(40) },
  setupWrites: [
    write('POST', '/v1/sync', sync('begin', 'install', '3.25.8', 'b', catalogV1, installedV1('activating'), setupItems('pending'))),
    write('POST', '/v1/sync', sync('complete', 'install', '3.25.8', 'b', catalogV1, installedV1('installed'))),
    write('PUT', '/v1/observations', observations('3.25.8')),
    write('PUT', '/v1/setup/items/certificate-renewal', { status: 'skipped' }),
    write('PUT', '/v1/products/fixture-external', external('Fixture External', true)),
    write('PUT', '/v1/products/private-external', external('Private External', false)),
    write('POST', '/v1/sync', sync('begin', 'upgrade', '3.25.9', 'd', catalogV2, installedV2('activating'))),
    write('POST', '/v1/sync', sync('complete', 'upgrade', '3.25.9', 'd', catalogV2, installedV2('installed'), setupItems('done'))),
    write('PUT', '/v1/observations', observations('3.25.9')),
  ],
  laterWrites: [
    write('POST', '/v1/sync', sync('begin', 'rollback', '3.25.8', 'b', catalogV1, installedV1('activating'))),
    write('POST', '/v1/sync', sync('begin', 'rollback', '3.25.8', 'b', catalogV1, installedV1('activating'))),
    write('POST', '/v1/sync', sync('complete', 'rollback', '3.25.8', 'b', catalogV1, installedV1('installed'))),
    write('PUT', '/v1/observations', observations('3.25.8')),
    write('PUT', '/v1/observations', observations('3.25.8')),
    write('PUT', '/v1/setup/items/magnus-agent-enrolled', { status: 'pending' }),
    write('PUT', '/v1/setup/items/unknown-item', { status: 'done' }),
    write('DELETE', '/v1/products/private-external'),
    write('PUT', '/v1/products/hivemem', external('Not Allowed', false)),
    write('POST', '/v1/sync', { ...sync('complete', 'install', '3.25.8', 'b', catalogV1, installedV1('installed')), installation: { id: 'another', origin: 'https://hive.example.com', profile: 'custom' } }),
    write('POST', '/v1/sync', sync('complete', 'install', '3.25.8', 'b', catalogV1, installedV1('installed')), 'read'),
  ],
  reads() {
    const paths = [
      '/health/ready', '/v1/installation', '/v1/products', '/v1/products?installed=true', '/v1/products?installed=false',
      '/v1/products/emberpath', '/v1/products/hivemem', '/v1/products/hivemem-qdrant', '/v1/products/fixture-external', '/v1/products/private-external', '/v1/products/not-selected',
      '/v1/products/emberpath/connection', '/v1/products/magnus/connection', '/v1/products/hivemem-qdrant/connection', '/v1/products/unknown',
      '/v1/products?capability=retry-signal.v1', '/v1/products/emberpath/connection?capability=retry-signal.v1', '/v1/products/hivexui/connection?capability=retry-signal.v1',
      '/v1/products?versions=pinned&pin=emberpath%402.5.0&pin=emberpath%402.6.1&pin=hive-registry%401.8.3', '/v1/history', '/v1/history?after=3&limit=4',
      '/v1/inventory', '/v1/nope', '/v1/products/emberpath/other',
    ];
    // The write credential reads exactly as the read credential does.
    return ['public', 'read', 'user'].flatMap((auth) => paths.map((path) => ({ method: 'GET', path, auth })));
  },
};
