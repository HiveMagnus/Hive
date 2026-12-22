// Workstation metadata only. Keep historical ranges stable when adding pins.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { compareVersions } from '../suite/suite-catalog.mjs';

const repo = 'https://github.com/HiveMagnus/Lucent';

function preview(version, sha256) {
  const tag = 'codex-memory-v' + version;
  return Object.freeze({
    version,
    installation: 'manual-opt-in',
    platform: 'linux/amd64',
    archive: `${repo}/releases/download/${tag}/lucent-codex-memory-${version}.tar.gz`,
    sha256,
    guide: `${repo}/blob/${tag}/integrations/codex-memory/README.md`,
  });
}

const rc1 = preview('0.1.0-rc.1', '7c69f206ab4ec4edb79de7cd773bedff9d9b5763970ee67ea71e8768d3bf30d5');
const rc2 = preview('0.1.0-rc.2', 'bb90c5433bdea572e70751379210d4a099fe133974f6a85e8cf1c89bfe4837dc');

function forSuite(suite) {
  if (!suite.startsWith('4.') || compareVersions(suite, '4.0.12') <= 0) return undefined;
  return compareVersions(suite, '4.1.0') < 0 ? rc1 : rc2;
}

export function optionalIntegrations(suite) {
  const entry = forSuite(suite);
  return entry ? { optionalIntegrations: { 'lucent-codex-memory': entry } } : {};
}

// Fetch only the reviewed URL, never an input or manifest supplied URL.
// Check compressed bytes without unpacking or executing the preview.
export function verifyCodexMemory(suite, download = (url) => execFileSync('curl', [
  '-q', '--fail', '--silent', '--show-error', '--location', '--proto', '=https',
  '--proto-redir', '=https', '--max-time', '60', '--max-filesize', '1048576', url,
], { maxBuffer: 1048576 })) {
  const entry = forSuite(suite);
  assert(entry, 'No reviewed Codex Memory archive for this suite');
  const actual = createHash('sha256').update(download(entry.archive)).digest('hex');
  assert.equal(actual, entry.sha256, 'Lucent Codex Memory archive differs from the reviewed SHA-256');
}
