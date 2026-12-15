// Run on a disposable runner with Playwright and Chromium installed.
import { createHash, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { chromium } from 'playwright';
import { credentials, installPair } from './split-harness.mjs';

function spki(site) {
  const key = new X509Certificate(readFileSync(site.ca)).publicKey;
  return createHash('sha256').update(key.export({ type: 'spki', format: 'der' })).digest('base64');
}

export async function browserSignIn({ ops, agent }) {
  // Trust just this fixture's two self-signed certificates.
  const browser = await chromium.launch({ args: ['--ignore-certificate-errors-spki-list=' + [ops, agent].map(spki).join(',')] });
  let stage = 'open Agent console';
  try {
    const context = await browser.newContext();
    const page = await context.newPage();
    const session = '__Host-oathweave_sso';
    const authorization = new URL('/auth/authorize', ops.origin);
    const target = agent.origin + '/?page=memories';
    let leaked = false;
    let inspectionFailed = false;
    await context.route(agent.origin + '/**', async route => {
      try {
        const cookie = await route.request().headerValue('cookie');
        if (cookie?.includes(session + '=')) leaked = true;
        await route.continue();
      } catch {
        inspectionFailed = true;
        await route.abort().catch(() => {});
      }
    });
    await page.goto(target);
    stage = 'redirect to Ops';
    await page.getByRole('button', { name: 'Continue to Ops sign-in', exact: true }).click();
    await page.waitForURL(url => url.origin === authorization.origin && url.pathname === authorization.pathname);
    const params = new URL(page.url()).searchParams;
    if (params.get('code_challenge_method') !== 'S256' || !params.get('code_challenge') ||
        params.get('redirect_uri') !== agent.origin + '/auth/callback') throw new Error();
    stage = 'sign in at Ops';
    const admin = credentials(ops);
    await page.getByLabel('Username', { exact: true }).fill(admin.username);
    await page.getByLabel('Password', { exact: true }).fill(admin.password);
    const memory = page.waitForResponse(r => r.url() === agent.origin + '/api/hivemem/stats' && r.ok()).catch(() => null);
    await page.getByRole('button', { name: 'Sign in', exact: true }).click();
    stage = 'return to Agent and load memory';
    await page.waitForURL(target);
    if (!await memory) throw new Error();
    stage = 'check host-only session';
    const opsCookie = (await context.cookies(ops.origin)).find(cookie => cookie.name === session);
    const agentCookies = await context.cookies(agent.origin);
    // Drain requests from the landing page before checking the final leak flag
    // and closing the browser. Never treat an unreadable header as a pass.
    await context.unrouteAll({ behavior: 'wait' });
    if (!opsCookie?.secure || opsCookie.domain !== new URL(ops.origin).hostname ||
        inspectionFailed || leaked || agentCookies.some(cookie => cookie.name === session)) throw new Error();
    console.log('Browser PKCE and host-only Ops session passed');
  } catch {
    // Playwright exceptions can include callback URLs and form values.
    throw new Error('Split browser failed to ' + stage);
  } finally { await browser.close(); }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [, , output, version, address] = process.argv;
  const pair = await installPair({ output, version, address });
  await browserSignIn(pair);
}
