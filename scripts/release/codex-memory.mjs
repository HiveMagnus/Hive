// Workstation metadata only. Keep historical ranges stable when adding pins.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { compareVersions } from '../suite/suite-catalog.mjs';

const version = '0.1.0-rc.1';
const tag = 'codex-memory-v' + version;
const repo = 'https://github.com/HiveMagnus/Lucent';
const preview = Object.freeze({
  version,
  installation: 'manual-opt-in',
  platform: 'linux/amd64',
  archive: `${repo}/releases/download/${tag}/lucent-codex-memory-${version}.tar.gz`,
  sha256: '7c69f206ab4ec4edb79de7cd773bedff9d9b5763970ee67ea71e8768d3bf30d5',
  guide: `${repo}/blob/${tag}/integrations/codex-memory/README.md`,
});

export function optionalIntegrations(suite) {
  if (!suite.startsWith('4.') || compareVersions(suite, '4.0.12') <= 0) return {};
  return { optionalIntegrations: { 'lucent-codex-memory': preview } };
}

// Fetch only the reviewed URL, never an input or manifest supplied URL.
// Check compressed bytes without unpacking or executing the preview.
export function verifyCodexMemory(download = (url) => execFileSync('curl', [
  '-q', '--fail', '--silent', '--show-error', '--location', '--proto', '=https',
  '--proto-redir', '=https', '--max-time', '60', '--max-filesize', '1048576', url,
], { maxBuffer: 1048576 })) {
  const actual = createHash('sha256').update(download(preview.archive)).digest('hex');
  assert.equal(actual, preview.sha256, 'Lucent Codex Memory archive differs from the reviewed SHA-256');
}
