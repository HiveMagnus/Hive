// CI exercises requests against the last signed ingress. Check the next image's
// dependency floor independently, before its first build and vulnerability scan.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

test('Caddy pins a patched x/net module for CVE-2026-97044 and CVE-2026-97047', () => {
  const manifest = readFileSync(new URL('../../deployment/caddy/go.mod', import.meta.url), 'utf8');
  const pin = manifest.match(/^\s*golang\.org\/x\/net v(\d+)\.(\d+)\.\d+(?:\s|$)/m);
  assert.ok(pin && (Number(pin[1]) > 0 || Number(pin[2]) >= 64), 'ingress requires golang.org/x/net v0.64.0 or later');
});
