import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { prepare } from './split-harness.mjs';

test('rejects invalid split fixtures before checking out a controller or installing anything', t => {
  const directory = mkdtempSync(join(tmpdir(), 'split-test-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const fixture = { output: join(directory, 'run'), version: '4.0.9', address: '172.17.0.1' };
  for (const invalid of [{ address: '0.0.0.0' }, { address: '172.17.0.999' }, { version: 'main' },
    { version: '3.25.9' }, { agentName: 'ops.example.com' }, { output: directory }]) {
    assert.throws(() => prepare({ ...fixture, ...invalid }));
    assert.equal(existsSync(fixture.output), false);
  }
});
