// Run by candidate.py accept. Credentials arrive on stdin and stay out of proof files.
import { readFileSync, statSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import assert from 'node:assert/strict';
import { isIPv4 } from 'node:net';

const { settings, proofs } = JSON.parse(readFileSync(0, 'utf8'));
const { ops, agents, passkeyFile } = settings;
const origins = [ops, agents];
assert.notEqual(ops, agents);
for (const kind of ['ops', 'agents']) {
  const origin = settings[kind];
  assert.equal(new URL(origin).protocol, 'https:');
  assert.equal(new URL(origin).origin, origin);
  assert.equal(proofs[kind].origin, origin);
}
const { chromium } = createRequire(join(settings.playwrightRoot, 'package.json'))('playwright');
const args = [];
if (settings.opsIP) {
  assert(isIPv4(settings.opsIP));
  args.push('--host-resolver-rules=MAP ' + new URL(ops).hostname + ' ' + settings.opsIP);
}
if (passkeyFile) {
  const info = statSync(passkeyFile);
  assert(info.uid === process.getuid() && !(info.mode & 0o077));
}
const browser = await chromium.launch({ headless: true, channel: settings.channel, args,
  env: settings.chromeHome ? { ...process.env, HOME: settings.chromeHome } : process.env });
let stage = 'open';
try {
  for (const origin of origins) {
    const context = await browser.newContext({ serviceWorkers: 'block', acceptDownloads: false });
    await context.route('**/*', route => origins.includes(new URL(route.request().url()).origin)
      ? route.continue() : route.abort());
    const page = await context.newPage();
    let cdp, authenticatorId;
    if (passkeyFile) {
      cdp = await context.newCDPSession(page);
      await cdp.send('WebAuthn.enable');
      ({ authenticatorId } = await cdp.send('WebAuthn.addVirtualAuthenticator', { options: {
        protocol: 'ctap2', transport: 'internal', hasResidentKey: true,
        hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true
      } }));
      await cdp.send('WebAuthn.addCredential', { authenticatorId,
        credential: JSON.parse(readFileSync(passkeyFile, 'utf8')) });
    }
    stage = origin === ops ? 'Ops navigation' : 'Agent redirect';
    assert((await page.goto(origin + '/')).ok());
    const runtime = await page.evaluate(async () => (await fetch('/runtime.json')).json());
    assert.equal(runtime.edition, origin === ops ? 'ops' : 'agents');
    if (origin === agents) {
      assert.equal(runtime.identity.linkedInstallationId, proofs.agents.installation);
      await page.getByRole('button', { name: 'Continue to Ops sign-in', exact: true }).click();
      await page.waitForURL(url => url.origin === ops && url.pathname === '/auth/authorize');
      const query = new URL(page.url()).searchParams;
      assert.equal(query.get('redirect_uri'), agents + '/auth/callback');
      assert.equal(query.get('code_challenge_method'), 'S256');
      assert.equal(query.get('client_id'), 'hivexui-agents--' + proofs.agents.installation);
    }
    stage = 'Ops authentication';
    assert.equal(new URL(page.url()).origin, ops);
    if (passkeyFile) {
      await page.getByRole('button', { name: /Sign in with a passkey/i }).click();
    } else {
      await page.getByLabel('Username', { exact: true }).fill(settings.username);
      assert.equal(new URL(page.url()).origin, ops);
      await page.getByLabel('Password', { exact: true }).fill(settings.password);
      await page.getByRole('button', { name: 'Sign in', exact: true }).click();
    }
    stage = 'authenticated console';
    await page.getByRole('button', { name: 'Sign out', exact: true }).waitFor();
    if (passkeyFile) {
      const { credentials } = await cdp.send('WebAuthn.getCredentials', { authenticatorId });
      writeFileSync(passkeyFile, JSON.stringify(credentials[0]), { mode: 0o600 });
    }
    assert.equal(page.url(), origin + '/');
    const cookies = (await context.cookies(origins)).filter(c => c.name === '__Host-oathweave_sso');
    assert.equal(cookies.length, 1);
    assert(cookies[0].httpOnly && cookies[0].secure && cookies[0].domain === new URL(ops).hostname);
    await context.close();
  }
  console.log(JSON.stringify({ ops: true, agents: true, callback: true, scopedCookie: true }));
} catch {
  console.error('Candidate browser check failed during ' + stage);
  process.exitCode = 1;
} finally {
  await browser.close();
}
