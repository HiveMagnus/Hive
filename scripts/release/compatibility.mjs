import { execFileSync } from 'node:child_process';
import { verify } from 'node:crypto';
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

process.chdir(fileURLToPath(new URL('../../', import.meta.url)));
const publisher = readFileSync('trust/publisher.pub');
const versions = readdirSync('releases')
  .filter(name => /^\d+\.\d+\.\d+\.json$/.test(name))
  .map(name => name.slice(0, -5))
  .sort((a, b) => b.localeCompare(a, 'en', { numeric: true }))
  .slice(0, 2);

function load(version) {
  const paths = execFileSync('bash', ['scripts/release/release-manifests.sh', 'list', 'releases/' + version + '.json'],
    { encoding: 'utf8' }).trim().split('\n');
  if (paths.length !== 2) throw new Error('Expected a release pair for ' + version);
  return paths.map(path => {
    const data = readFileSync(path);
    if (!verify(null, data, publisher, readFileSync(path + '.sig'))) throw new Error('Invalid signature on ' + path);
    const manifest = JSON.parse(data);
    if (manifest.version !== version) throw new Error('Wrong version in ' + path);
    return manifest;
  });
}

const pairs = versions.map(load);
const lines = [
  '# Hive compatibility',
  '',
  'Each column lists the pins from one signed release pair. A dash means the component is absent',
  'from that manifest. Optional components appear even when a profile leaves them out.',
  'Follow the [upgrade guide](../UPGRADING.md) before changing versions.',
  '',
  '| Installation | Component | ' + versions.map(v => 'Hive ' + v).join(' | ') + ' |',
  '| --- | --- | --- | --- |',
];
function row(kind, label, values) {
  lines.push('| ' + [kind, label, ...values].join(' | ') + ' |');
}
for (const [index, kind] of ['Ops', 'Agents'].entries()) {
  const manifests = pairs.map(pair => pair[index]);
  row(kind, 'Link protocol', manifests.map(m => m.link.protocol));
  const components = new Set(manifests.flatMap(m => Object.keys(m.components)));
  for (const name of [...components].sort()) {
    row(kind, name, manifests.map(m => m.components[name]?.version ?? '—'));
  }
}
row('Agent host', 'Magnus agent package', pairs.map(([, agent]) => agent.agentPackage.version));
lines.push('', '## Signed manifests and image digests', '');
for (const version of versions) {
  lines.push('- Hive ' + version + ' ([Ops](../releases/' + version + '.json), [Agents](../releases/agents/' + version + '.json))');
}
lines.push('', 'Regenerate with `node scripts/release/compatibility.mjs --write` after signing both manifests.', '');
const page = 'docs/COMPATIBILITY.md';
const content = lines.join('\n');
if (process.argv[2] === '--write') writeFileSync(page, content);
else if (readFileSync(page, 'utf8') !== content) {
  throw new Error('Stale ' + page + '. Run node scripts/release/compatibility.mjs --write');
}
