import { constants, closeSync, fstatSync, fsyncSync, linkSync, lstatSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createPrivateKey, randomBytes, X509Certificate } from 'node:crypto';
import { join } from 'node:path';
import { z } from 'zod';
import { parseJsonBytes, readBodyBounded } from '@hivemagnus/hive-common/fetch';
import {
  createLinkJoinRequest, generateLinkKey, isLinkCa, isLinkOrigin, isLinkPublicKey, isServerId,
  linkCertificateSha256, linkKeyFingerprint, linkKeyId, parseLinkJoinToken, signLinkRequest, validateLinkDocument,
} from '@hivemagnus/hive-common/link';
import { createCaFetch } from '@hivemagnus/hive-common/registry';
import { sha256Hex } from '@hivemagnus/hive-common/secrets';

const linkOrigin = z.string().refine(isLinkOrigin);
const serverId = z.string().refine(isServerId);
const certificates = z.string().refine(isLinkCa);
const products = z.array(z.enum(['emberpath', 'hivemem', 'hiveskills', 'chattermost', 'emberfold']))
  .min(1).refine((value) => new Set(value).size === value.length);
const configuration = z.strictObject({ serverId, opsOrigin: linkOrigin, origin: linkOrigin, opsCa: certificates, ca: certificates, products });
const savedState = configuration.extend({
  privateKey: z.string().max(4096),
  publicKey: z.string().refine(isLinkPublicKey),
  clientSecrets: z.record(z.string(), z.string().regex(/^[A-Za-z0-9_-]{43}$/)),
});
const pendingReceipt = z.object({ id: serverId, status: z.literal('pending'), keyId: z.string() });
type LinkConfiguration = z.input<typeof configuration>;
type LinkState = z.infer<typeof savedState>;
type LinkStatus = { serverId: string; status: 'pending' | 'active'; keyFingerprint: string };
const REQUEST_TIMEOUT_MS = 15_000;
export class InstallationLinkError extends Error {}

function privateDirectory(directory: string): void {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const stat = lstatSync(directory);
  if (!stat.isDirectory() || (stat.mode & 0o777) !== 0o700 || stat.uid !== process.getuid?.())
    throw new InstallationLinkError('Agent link state needs an operator-owned private directory');
}

function readState(directory: string): LinkState | null {
  let descriptor: number;
  try {
    descriptor = openSync(join(directory, 'agent-link.json'), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return null;
    throw new InstallationLinkError('Agent link state is not a readable regular file');
  }
  try {
    const stat = fstatSync(descriptor);
    if (!stat.isFile() || stat.uid !== process.getuid?.() || (stat.mode & 0o777) !== 0o600 || stat.size > 128 * 1024)
      throw new InstallationLinkError('Agent link state must be a private regular file of the operator');
    return savedState.parse(JSON.parse(readFileSync(descriptor, 'utf8')));
  } finally {
    closeSync(descriptor);
  }
}

/** Save the key and product credentials before sending the one-time join request. Never replace
 * a prepared identity, including when this process lost the reply to a previous join. */
function prepare(directory: string, config: LinkConfiguration): LinkState {
  let state = readState(directory);
  if (!state) {
    const key = generateLinkKey();
    state = {
      ...config, privateKey: key.privateKey.export({ type: 'pkcs8', format: 'pem' }).toString(), publicKey: key.publicKey,
      clientSecrets: Object.fromEntries(config.products.map((product) => [product, randomBytes(32).toString('base64url')])),
    };
    const temporary = mkdtempSync(join(directory, '.prepare-'));
    try {
      const pending = join(temporary, 'agent-link.json');
      writeFileSync(pending, JSON.stringify(state), { mode: 0o600, flush: true });
      try {
        linkSync(pending, join(directory, 'agent-link.json'));
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'EEXIST') throw error;
        state = readState(directory);
      }
      const descriptor = openSync(directory, constants.O_RDONLY | constants.O_DIRECTORY);
      try { fsyncSync(descriptor); } finally { closeSync(descriptor); }
    } finally {
      rmSync(temporary, { recursive: true, force: true });
    }
  }
  if (!state || JSON.stringify(configuration.parse(stateWithoutKeys(state))) !== JSON.stringify(config))
    throw new InstallationLinkError('The Agent server already has prepared credentials for different link settings');
  return state;
}

function stateWithoutKeys(state: LinkState): LinkConfiguration {
  const { serverId, opsOrigin, origin, opsCa, ca, products } = state;
  return { serverId, opsOrigin, origin, opsCa, ca, products };
}

async function body(response: Response, status: number): Promise<unknown> {
  if (response.status !== status) {
    await response.body?.cancel().catch(() => {});
    throw new InstallationLinkError(`The Ops installation link returned HTTP ${response.status}`);
  }
  return parseJsonBytes(await readBodyBounded(response, 128 * 1024));
}

function verifyPendingReceipt(value: unknown, state: LinkState): LinkStatus {
  const receipt = pendingReceipt.parse(value);
  const keyId = linkKeyId(state.publicKey);
  if (receipt.id !== state.serverId || receipt.keyId !== keyId) throw new InstallationLinkError('The Ops join receipt names a different installation or key');
  return { serverId: state.serverId, status: receipt.status, keyFingerprint: linkKeyFingerprint(keyId) };
}

export async function joinAgentServer(directory: string, input: LinkConfiguration, joinToken: string): Promise<LinkStatus> {
  const token = parseLinkJoinToken(joinToken);
  const config = configuration.parse(input);
  // Trust the one certificate named by the token, even if the supplied file is a bundle.
  const pinnedCa = new X509Certificate(config.opsCa).toString();
  if (!token.ok || token.value.origin !== config.opsOrigin || token.value.caSha256 !== linkCertificateSha256(pinnedCa))
    throw new InstallationLinkError('The join token does not match the Ops origin and its certificate');
  privateDirectory(directory);
  const state = prepare(directory, { ...config, opsCa: pinnedCa, products: [...config.products].sort() });
  const request = createLinkJoinRequest(createPrivateKey(state.privateKey), {
    token: joinToken, serverId: state.serverId, origin: state.origin, ca: state.ca, products: state.products,
    clientSecretHashes: Object.fromEntries(Object.entries(state.clientSecrets).map(([product, secret]) => [product, sha256Hex(secret)])),
  });
  try {
    const response = await createCaFetch({ ca: state.opsCa })(new URL('/api/oathweave/installations/join', state.opsOrigin), {
      method: 'POST', redirect: 'error', signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      headers: { 'content-type': 'application/json' }, body: JSON.stringify(request),
    });
    return verifyPendingReceipt(await body(response, 202), state);
  } catch (error) {
    // Ops may have spent the join token before the connection lost the reply.
    const recovered = await fetchAgentLinkStatus(state).catch(() => null);
    if (recovered) return recovered;
    throw error;
  }
}

function requireState(directory: string): LinkState {
  privateDirectory(directory);
  const state = readState(directory);
  if (!state) throw new InstallationLinkError('No Agent server link is prepared yet');
  return state;
}

function fetchAgentLink(state: LinkState): Promise<Response> {
  const route = '/installations/self';
  const headers = signLinkRequest(createPrivateKey(state.privateKey), {
    method: 'GET', pathWithQuery: route, audience: state.opsOrigin, serverId: state.serverId,
  });
  return createCaFetch({ ca: state.opsCa })(new URL('/api/oathweave' + route, state.opsOrigin), {
    headers, redirect: 'error', signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
}

async function readLinkDocument(response: Response, state: LinkState) {
  const result = validateLinkDocument(await body(response, 200));
  if (!result.ok || result.value.serverId !== state.serverId || result.value.registry.recordId !== state.serverId ||
      [result.value.issuer, ...Object.values(result.value.endpoints), ...(result.value.registry.url ? [result.value.registry.url] : [])]
        .some((url) => new URL(url).origin !== state.opsOrigin))
    throw new InstallationLinkError('The link document does not match this Agent server and its configured Ops origin');
  return result.value;
}

async function fetchAgentLinkStatus(state: LinkState): Promise<LinkStatus> {
  const response = await fetchAgentLink(state);
  if (response.status === 202) return verifyPendingReceipt(await body(response, 202), state);
  await readLinkDocument(response, state);
  return { serverId: state.serverId, status: 'active', keyFingerprint: linkKeyFingerprint(linkKeyId(state.publicKey)) };
}

export function readAgentLinkStatus(directory: string): Promise<LinkStatus> {
  return fetchAgentLinkStatus(requireState(directory));
}
