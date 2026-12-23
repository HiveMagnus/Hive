import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync, readdirSync, writeFileSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { call, installPair, scopedReads } from './split-harness.mjs';

async function upgradeAgent({ ops, agent }, { output, from, to, rollback = true }) {
  const old = join(output, 'previous/controller');
  const current = join(output, 'controller');
  const recovery = join(output, 'recovery-config.json');
  const reviewIngress = from === '4.0.20' && ['4.1.0', '4.1.1'].includes(to);
  function command(directory, version, ...args) {
    const config = reviewIngress && args[0] === 'rehearse' ? recovery : agent.config;
    const result = spawnSync('./hive.sh', [...args, '--config', config, '--release', version, '--non-interactive', '--yes'],
      { cwd: directory, encoding: 'utf8', timeout: 1200000, env: { ...process.env, HIVE_SETUP_LOCAL: 'no' } });
    // The disposable recovery fixture has no external credentials. Keep its
    // controller diagnostics on stderr and machine-readable results private.
    if (result.status !== 0 && args[0] === 'rehearse') process.stderr.write(result.stderr ?? '');
    if (result.status !== 0) throw new Error('Agent ' + args[0] + ' failed for ' + version);
    return result.stdout;
  }
  const link = (dir, version) => {
    const status = JSON.parse(command(dir, version, 'link', 'status'));
    assert.equal(status.status, 'active');
    assert.equal(status.serverId, agent.id);
    return status.keyFingerprint;
  };
  const fingerprint = link(old, from);
  const marker = 'upgrade_fixture';
  const auth = token => ({ Authorization: 'Bearer ' + token });
  const before = await scopedReads(ops, agent);
  await call(agent, '/api/hivemem/agents/register', { method: 'POST', expected: 201, headers: auth(before.tokens.hivemem),
    data: { agent_id: marker, display_name: 'Upgrade fixture', token_scopes: ['agents:read'] } });
  const stores = () => ['hivemem', 'hivemem-qdrant', 'hiveskills', 'emberpath'].map(name => {
    const stat = statSync(join(agent.directory, 'data', name));
    assert(stat.isDirectory());
    return [stat.dev, stat.ino];
  });
  const original = stores();
  async function verify(dir, version, restored = false) {
    assert.equal(JSON.parse(readFileSync(join(agent.directory, 'receipt.json'), 'utf8')).version, version);
    // An in-place upgrade retains every store. Restore extracts verified data
    // into new directories and keeps the pre-restore copies alongside them.
    if (restored) {
      assert.notDeepEqual(stores(), original);
      assert(readdirSync(agent.directory).some(name => name.startsWith('pre-restore-data.')));
    } else assert.deepEqual(stores(), original);
    assert.equal(link(dir, version), fingerprint);
    command(dir, version, 'doctor');
    const session = await scopedReads(ops, agent);
    const { body } = await call(agent, '/api/hivemem/agents', { headers: auth(session.tokens.hivemem) });
    assert(body.some(item => item.agent_id === marker), 'HiveMem lost the registered fixture');
    console.log('Agent stores and approved link verified on', version);
  }
  await verify(old, from);
  const backups = join(agent.directory, 'backups');
  const existing = new Set(readdirSync(backups));
  command(current, to, 'upgrade', '--allow-migrations');
  await verify(current, to);
  if (rollback) {
    // Published Agent controllers recover the stopped pre-upgrade archive.
    // The generic code-only rollback command is restricted to Ops and Suite.
    const added = readdirSync(backups).filter(name => !existing.has(name) && /^pre-upgrade-\d{14}-[a-f0-9]{8}$/.test(name));
    assert.equal(added.length, 1);
    const archive = added[0];
    const receipt = JSON.parse(readFileSync(join(backups, archive, 'receipt.json')));
    const identity = JSON.parse(readFileSync(join(agent.directory, 'installation.json')));
    assert(receipt.verified && receipt.release.version === from && identity.installation === agent.id);
    // The older controller checks the live Agent ingress even for an
    // isolated rehearsal. Give only rehearsal a new reviewed plan. Restore
    // and reconciliation require the original archived configuration.
    if (reviewIngress) {
      execFileSync('bash', [join(import.meta.dirname, '../ci/split/review-agent-recovery.sh'),
        output, agent.id, archive, to], { stdio: 'inherit' });
      const source = JSON.parse(readFileSync(agent.config, 'utf8'));
      writeFileSync(recovery, JSON.stringify({ ...source, configurationRevision: 'archive-' + archive }),
        { mode: 0o600, flag: 'wx' });
    }
    command(old, from, 'rehearse', '--archive', archive);
    const review = command(old, from, 'restore', '--archive', archive, '--prepare-reconciliation');
    // This command only accepts a new output directory. The fixture registered
    // its sole test record before the backup and made only read probes since.
    const previews = review.match(/^\{\n  "hosts": [\s\S]*?^\}/gm);
    assert.equal(previews?.length, 1);
    const approval = JSON.parse(previews[0]);
    assert.deepEqual(Object.keys(approval.hosts), ['control']);
    const host = approval.hosts.control;
    assert.equal(host.installationUUID, identity.uuid);
    assert.equal(host.archiveSHA256, receipt.sha256);
    assert.match(host.currentDataSHA256, /^[a-f0-9]{64}$/);
    assert.deepEqual(host.currentProfileSHA256, {});
    assert.equal(host.subsequentWritesReconciled, false);
    host.subsequentWritesReconciled = true;
    const file = join(output, 'restore-review.json');
    writeFileSync(file, JSON.stringify(approval), { flag: 'wx', mode: 0o600 });
    // Show only the controller's errors, so a refused restore says why.
    const quiet = { stdio: ['ignore', 'ignore', 'inherit'], timeout: 1200000 };
    let restored;
    if (host.linkedAgent) {
      // Controllers with linked restore review (4.0.15 and later) hold the Registry lock
      // themselves and keep the newer outbox counter and identity receipt. The approval
      // carries their held view unchanged.
      assert.equal(host.linkedAgent.pendingWrites, 0);
      assert(host.linkedAgent.retainedRevision >= host.linkedAgent.archivedRevision);
      restored = spawnSync('./hive.sh', ['restore', '--archive', archive, '--release', from, '--config', agent.config,
        '--non-interactive', '--yes', '--reconciliation', file], { ...quiet, cwd: old, env: { ...process.env, HIVE_SETUP_LOCAL: 'no' } });
    } else {
      restored = spawnSync('bash', [join(import.meta.dirname, 'restore-agent-fixture.sh'), output, agent.config, archive, from], quiet);
    }
    assert.equal(restored.status, 0, 'Original controller did not restore the reviewed archive');
    const sync = JSON.parse(command(old, from, 'link', 'sync'));
    assert.equal(sync.status, 'synchronized');
    await verify(old, from, true);
  }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [, , output, from, to, address, rollback, keep] = process.argv;
  const pair = await installPair({ output, version: to, agentVersion: from, address });
  try { await upgradeAgent(pair, { output, from, to, rollback: rollback === 'true' }); }
  finally {
    if (keep !== 'true') {
      for (const site of [pair.agent, pair.ops]) {
        const result = spawnSync('docker', ['compose', '-f', join(site.directory, 'compose.json'), 'down', '--volumes'],
          { timeout: 120000, stdio: 'ignore' });
        if (result.status !== 0) process.exitCode = 1;
      }
    }
  }
}
