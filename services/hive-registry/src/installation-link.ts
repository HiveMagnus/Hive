import { constants, closeSync, fstatSync, fsyncSync, linkSync, lstatSync, mkdirSync, mkdtempSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createPrivateKey, randomBytes, randomUUID, X509Certificate } from 'node:crypto';
import { join } from 'node:path';
import { z } from 'zod';
import { parseJsonBytes, readBodyBounded } from '@hivemagnus/hive-common/fetch';
import {
  createLinkJoinRequest, generateLinkKey, linkPublicKeyOf, linkRequestBodySha256, signLinkProof, isLinkCa, isLinkOrigin, isLinkPublicKey, isServerId,
  linkCertificateSha256, linkKeyFingerprint, linkKeyId, parseLinkJoinToken, signLinkRequest, validateLinkDocument,
} from '@hivemagnus/hive-common/link';
import { createCaFetch } from '@hivemagnus/hive-common/registry';
import { sha256Hex } from '@hivemagnus/hive-common/secrets';
import { AgentRegistryOutbox } from './agent-outbox.js';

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
type LinkStatus = { serverId: string; status: 'pending' | 'active' | 'left'; keyFingerprint: string };
const REQUEST_TIMEOUT_MS = 15_000;
export class InstallationLinkError extends Error {}

function privateDirectory(directory: string): void {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const stat = lstatSync(directory);
  if (!stat.isDirectory() || (stat.mode & 0o777) !== 0o700 || stat.uid !== process.getuid?.())
    throw new InstallationLinkError('Agent link state needs an operator-owned private directory');
}

function readState(directory: string, file = 'agent-link.json'): LinkState | null {
  let descriptor: number;
  try {
    descriptor = openSync(join(directory, file), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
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

// Never interpolate response bodies or transport messages. They may echo credentials.
// Oathweave deliberately gives revoked, suspended and unknown callers the same 401.
export function linkHttpFailure(status: number, joining = false): InstallationLinkError {
  const steps: Record<number, string> = {
    202: 'Approval is pending. Compare the Agent fingerprint and approve it in Ops.',
    400: 'Ops rejected the link settings. Check the Agent origin and product selection.',
    401: joining
      ? 'The join token may be expired or already used. Issue a new one with hive.sh agent-servers token on Ops.'
      : 'Ops could not authenticate this link. Check the tenant and run hive.sh agent-servers list on Ops. Resume a suspended server or join with a new ID after revocation.',
    403: 'Access denied. Check the Ops tenant and the allowed Agent source network.',
    404: 'Link record or route missing. Check the tenant and run hive.sh agent-servers list on Ops. If the link is active but missing from Registry, run hive.sh agent-servers reconcile on Ops.',
    409: 'Conflicting registration or link state. Run hive.sh agent-servers list before retrying with a unique ID and origin.',
    413: 'The link request is too large. Check the certificate and product configuration.',
    429: 'Ops rate limit reached. Wait before retrying hive.sh link status.',
  };
  return new InstallationLinkError(`HTTP ${status}. ${steps[status] ?? 'Check Ops availability with hive.sh doctor and retry hive.sh link status.'}`);
}

export function linkTransportMessage(error: unknown, ca?: string): string {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  switch (code) {
    case 'ENOTFOUND': case 'EAI_AGAIN': return 'Cannot resolve the Ops name. Check DNS and the configured Ops origin.';
    case 'ECONNREFUSED': return 'Ops refused the connection. Check the HTTPS listener and firewall.';
    case 'ETIMEDOUT': case 'ABORT_ERR': return 'Ops timed out. Check routing and retry hive.sh link status.';
    case 'ERR_TLS_CERT_ALTNAME_INVALID': return 'Ops certificate name mismatch. Check the configured HTTPS origin.';
    case 'CERT_HAS_EXPIRED': case 'CERT_NOT_YET_VALID': return 'Ops certificate is outside its validity period. Check the clock and renew the certificate.';
    case 'DEPTH_ZERO_SELF_SIGNED_CERT': case 'SELF_SIGNED_CERT_IN_CHAIN': case 'UNABLE_TO_VERIFY_LEAF_SIGNATURE':
    case 'UNABLE_TO_GET_ISSUER_CERT': case 'UNABLE_TO_GET_ISSUER_CERT_LOCALLY': {
      const pin = ca ? ' Expected CA SHA-256 ' + linkCertificateSha256(ca) + '.' : '';
      return 'Ops certificate chain does not match the trusted CA.' + pin + ' Confirm the public CA with the Ops operator.';
    }
  }
  if (error instanceof Error && error.name === 'TimeoutError') return 'Ops timed out. Check routing and retry hive.sh link status.';
  return 'Agent link request failed. Check the link files and run hive.sh link status.';
}

function opsFetch(state: LinkState, url: URL, options: RequestInit): Promise<Response> {
  return createCaFetch({ ca: state.opsCa })(url, options).catch((error: unknown) => {
    throw new InstallationLinkError(linkTransportMessage(error, state.opsCa));
  });
}

async function body(response: Response, status: number): Promise<unknown> {
  if (response.status !== status) {
    await response.body?.cancel().catch(() => {});
    throw linkHttpFailure(response.status, status === 202);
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
  if (!token.ok) throw new InstallationLinkError('Invalid join token. Issue a new one with hive.sh agent-servers token on Ops.');
  if (token.value.origin !== config.opsOrigin)
    throw new InstallationLinkError('The join token does not match the Ops origin. Confirm the tenant and request a new token.');
  if (token.value.caSha256 !== linkCertificateSha256(pinnedCa))
    throw new InstallationLinkError(`The CA does not match the join token. Expected CA SHA-256 ${token.value.caSha256}. Confirm the public CA with Ops.`);
  privateDirectory(directory);
  const state = prepare(directory, { ...config, opsCa: pinnedCa, products: [...config.products].sort() });
  const request = createLinkJoinRequest(createPrivateKey(state.privateKey), {
    token: joinToken, serverId: state.serverId, origin: state.origin, ca: state.ca, products: state.products,
    clientSecretHashes: Object.fromEntries(Object.entries(state.clientSecrets).map(([product, secret]) => [product, sha256Hex(secret)])),
  });
  try {
    const response = await opsFetch(state, new URL('/api/oathweave/installations/join', state.opsOrigin), {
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
  return signedAgentRequest(state, 'GET', route, new URL('/api/oathweave' + route, state.opsOrigin));
}

function signedAgentRequest(state: LinkState, method: 'GET' | 'POST', pathWithQuery: string, url: URL): Promise<Response> {
  const headers = signLinkRequest(createPrivateKey(state.privateKey), {
    method, pathWithQuery, audience: state.opsOrigin, serverId: state.serverId,
  });
  return opsFetch(state, url, { method, headers, redirect: 'error', signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS) });
}

function ownLinkDocument(value: unknown, state: LinkState) {
  const result = validateLinkDocument(value);
  if (!result.ok || result.value.serverId !== state.serverId || result.value.registry.recordId !== state.serverId ||
      JSON.stringify(Object.keys(result.value.audiences).sort()) !== JSON.stringify(state.products) ||
      [result.value.issuer, ...Object.values(result.value.endpoints), ...(result.value.registry.url ? [result.value.registry.url] : [])]
        .some((url) => new URL(url).origin !== state.opsOrigin))
    throw new InstallationLinkError('The link document does not match this Agent server and its configured Ops origin');
  return result.value;
}

async function readLinkDocument(response: Response, state: LinkState) {
  return ownLinkDocument(await body(response, 200), state);
}

async function fetchAgentLinkStatus(state: LinkState): Promise<LinkStatus> {
  const response = await fetchAgentLink(state);
  if (response.status === 202) return verifyPendingReceipt(await body(response, 202), state);
  await readLinkDocument(response, state);
  return { serverId: state.serverId, status: 'active', keyFingerprint: linkKeyFingerprint(linkKeyId(state.publicKey)) };
}

function writeLinkReceipt(directory: string, file: string, receipt: object): void {
  const pending = join(directory, '.receipt-' + randomUUID());
  try {
    writeFileSync(pending, JSON.stringify(receipt), { flag: 'wx', mode: 0o600, flush: true });
    renameSync(pending, join(directory, file));
    const handle = openSync(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    try { fsyncSync(handle); } finally { closeSync(handle); }
  } finally { rmSync(pending, { force: true }); }
}

function left(directory: string, state: LinkState): boolean {
  let handle: number;
  try { handle = openSync(join(directory, 'left.json'), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK); }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return false;
    throw error;
  }
  try {
    const metadata = fstatSync(handle);
    if (!metadata.isFile() || metadata.uid !== process.getuid?.() || (metadata.mode & 0o777) !== 0o600 || metadata.size > 1024 ||
        JSON.parse(readFileSync(handle, 'utf8')).serverId !== state.serverId)
      throw new InstallationLinkError('Invalid local Agent leave receipt');
    return true;
  } finally { closeSync(handle); }
}

export async function readAgentLinkStatus(directory: string): Promise<LinkStatus> {
  const state = requireState(directory);
  if (left(directory, state))
    return { serverId: state.serverId, status: 'left', keyFingerprint: linkKeyFingerprint(linkKeyId(state.publicKey)) };
  return fetchAgentLinkStatus(state);
}

// The host holds the same exclusive lock used by leave and Registry delivery.
// A durable replacement survives a crash on either side of the Ops transaction.
export async function rotateAgentLink(directory: string, action: 'rotate-key' | 'rotate-secret'): Promise<LinkStatus> {
  const state = requireState(directory);
  if (left(directory, state)) throw new InstallationLinkError('A departed Agent server cannot rotate credentials');
  const file = 'rotation.json';
  let next = readState(directory, file);
  if (!next) {
    const current = await fetchAgentLinkStatus(state);
    if (current.status !== 'active') throw new InstallationLinkError('Approve the Agent server in Ops before rotating credentials');
    if (action === 'rotate-key') {
      const key = generateLinkKey();
      next = { ...state, publicKey: key.publicKey, privateKey: key.privateKey.export({ type: 'pkcs8', format: 'pem' }).toString() };
    } else {
      next = { ...state, clientSecrets: Object.fromEntries(state.products.map(name => [name, randomBytes(32).toString('base64url')])) };
    }
    writeLinkReceipt(directory, file, next);
  }
  const rotatingKey = next.publicKey !== state.publicKey;
  if (rotatingKey !== (action === 'rotate-key'))
    throw new InstallationLinkError('Finish the pending rotation with hive.sh link ' + (rotatingKey ? 'rotate-key' : 'rotate-secret'));
  if (JSON.stringify(stateWithoutKeys(next)) !== JSON.stringify(stateWithoutKeys(state)) ||
      linkPublicKeyOf(createPrivateKey(next.privateKey)) !== next.publicKey ||
      (rotatingKey && JSON.stringify(next.clientSecrets) !== JSON.stringify(state.clientSecrets)) ||
      (!rotatingKey && (next.privateKey !== state.privateKey ||
        JSON.stringify(Object.keys(next.clientSecrets).sort()) !== JSON.stringify([...state.products].sort()))))
    throw new InstallationLinkError('Pending rotation does not match this Agent installation');
  const path = '/installations/self/' + action;
  const send = async (value: object, expected: number) => {
    const contents = JSON.stringify(value);
    const headers = signLinkRequest(createPrivateKey(state.privateKey), {
      method: 'POST', pathWithQuery: path, audience: state.opsOrigin, serverId: state.serverId, body: contents,
    });
    const response = await opsFetch(state, new URL('/api/oathweave' + path, state.opsOrigin), {
      method: 'POST', headers: { ...headers, 'content-type': 'application/json' }, body: contents,
      redirect: 'error', signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
    await response.body?.cancel().catch(() => {});
    if (response.status !== expected)
      throw new InstallationLinkError(`Ops refused ${action} (HTTP ${response.status}). Retry hive.sh link ${action}.`);
  };
  if (rotatingKey) {
    // A successful signed read with the replacement proves a lost reply was committed.
    const recovered = await fetchAgentLinkStatus(next).catch(() => null);
    if (!recovered) {
      const proposal = { publicKey: next.publicKey };
      const proof = signLinkProof(createPrivateKey(next.privateKey), {
        purpose: 'rotate', serverId: state.serverId, origin: state.origin, requestSha256: linkRequestBodySha256(proposal),
      });
      await send({ ...proposal, proof }, 200);
    }
  } else {
    // Reapplying a hash is idempotent even after a partial multi-product update.
    for (const product of state.products)
      await send({ product, sha256: sha256Hex(next.clientSecrets[product]!) }, 204);
  }
  const verified = await fetchAgentLinkStatus(next);
  if (verified.status !== 'active') throw new InstallationLinkError('Ops did not confirm the active link after rotation');
  renameSync(join(directory, file), join(directory, 'agent-link.json'));
  const fd = openSync(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
  try { fsyncSync(fd); } finally { closeSync(fd); }
  return verified;
}

/** Leave over the pinned link. A second signed request confirms an already completed leave. */
export async function leaveAgentServer(directory: string) {
  const state = requireState(directory);
  if (left(directory, state)) return { serverId: state.serverId, status: 'left' as const };
  const path = '/installations/self/leave';
  const response = await signedAgentRequest(state, 'POST', path, new URL('/api/oathweave' + path, state.opsOrigin));
  if (response.status !== 204) {
    await response.body?.cancel().catch(() => {});
    throw linkHttpFailure(response.status);
  }
  const result = { serverId: state.serverId, status: 'left' as const };
  writeLinkReceipt(directory, 'left.json', result);
  return result;
}

/** Fresh initialization consumes only public connection details. A verified active reply can be
 * used again after a local interruption even if Ops is offline by then. */
export async function readAgentBootstrapLink(directory: string) {
  const state = requireState(directory);
  if (left(directory, state)) throw new InstallationLinkError('The Agent server has left its Ops installation');
  const snapshot = join(directory, 'bootstrap-link.json');
  const describe = (link: ReturnType<typeof ownLinkDocument>) => ({
    link, opsCa: state.opsCa, agentCa: state.ca, agentOrigin: state.origin, opsOrigin: state.opsOrigin,
  });
  let response: Response;
  try {
    response = await fetchAgentLink(state);
  } catch {
    // A transport failure may use the previously authorized local configuration. HTTP refusals
    // and invalid link replies cannot manufacture a local approval.
    const handle = openSync(snapshot, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const stat = fstatSync(handle);
      if (!stat.isFile() || stat.uid !== process.getuid?.() || (stat.mode & 0o777) !== 0o600 || stat.size > 128 * 1024)
        throw new InstallationLinkError('Invalid protected Agent bootstrap receipt');
      return describe(ownLinkDocument(JSON.parse(readFileSync(handle, 'utf8')), state));
    } finally { closeSync(handle); }
  }
  const link = await readLinkDocument(response, state);
  writeLinkReceipt(directory, 'bootstrap-link.json', link);
  return describe(link);
}

const syncInput = z.strictObject({ inventory: z.record(z.string(), z.unknown()), observations: z.record(z.string(), z.unknown()) });
const linkCounter = z.object({ status: z.string(), epoch: z.int().positive(),
  applied: z.object({ sync: z.int().positive().nullable(), observations: z.int().positive().nullable(), setup: z.int().positive().nullable() }),
});

export async function syncAgentRegistry(directory: string, input: unknown) {
  const state = requireState(directory);
  if (left(directory, state)) throw new InstallationLinkError('The Agent server has left its Ops installation');
  const { inventory, observations } = syncInput.parse(input);
  const installation = z.object({ id: serverId, origin: linkOrigin }).parse(inventory['installation']);
  if (installation.id !== state.serverId || installation.origin !== state.origin)
    throw new InstallationLinkError('The Registry snapshot names a different Agent installation');
  const outbox = new AgentRegistryOutbox(join(directory, 'outbox'));
  outbox.saveDesired([{ kind: 'sync', body: inventory }, { kind: 'observations', body: observations }]);
  return deliverAgentRegistry(state, outbox);
}

export function flushAgentRegistry(directory: string) {
  const state = requireState(directory);
  if (left(directory, state)) return { status: 'left' as const };
  const outbox = new AgentRegistryOutbox(join(directory, 'outbox'));
  return deliverAgentRegistry(state, outbox);
}

async function openAgentRegistry(state: LinkState) {
  const link = await readLinkDocument(await fetchAgentLink(state), state);
  const endpoint = link.endpoints['registry_token'];
  const registry = link.registry.url;
  const expectedRegistry = new URL('/api/registry/v1/agent-servers/' + state.serverId, state.opsOrigin).href;
  const path = '/installations/self/registry-token';
  if (!endpoint || new URL(endpoint).href !== new URL('/api/oathweave' + path, state.opsOrigin).href || registry !== expectedRegistry)
    throw new InstallationLinkError('The signed link does not name this Agent installation’s Registry routes');
  const issued = z.object({ access_token: z.string().min(1).max(16384).regex(/^[A-Za-z0-9_.-]+$/), token_type: z.literal('Bearer') });
  const { access_token: token } = issued.parse(await body(await signedAgentRequest(state, 'POST', path, new URL(endpoint)), 200));
  const request = (method: string, suffix: string, contents?: string) => opsFetch(state, new URL(registry + '/' + suffix), {
    method, redirect: 'error', signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    headers: { authorization: 'Bearer ' + token, ...(contents === undefined ? {} : { 'content-type': 'application/json' }) },
    ...(contents === undefined ? {} : { body: contents }),
  });
  const view = z.object({ id: serverId, origin: linkOrigin, link: linkCounter, opsRelease: z.string().regex(/^[0-9A-Za-z][0-9A-Za-z._+-]{0,63}$/).nullish() }).parse(await body(await request('GET', 'installation'), 200));
  if (view.id !== state.serverId || view.origin !== state.origin || view.link.status !== 'active')
    throw new InstallationLinkError('The Ops Registry record needs the current active Agent installation');
  return { request, record: view.link, linkProtocol: link.linkProtocol, opsRelease: view.opsRelease ?? null };
}

export async function inspectAgentConnection(directory: string) {
  const state = requireState(directory);
  if (left(directory, state)) throw new InstallationLinkError('This server left Ops. Join with a new ID.');
  const { linkProtocol, opsRelease } = await openAgentRegistry(state);
  return { status: 'active', serverId: state.serverId, linkProtocol, opsRelease };
}

async function deliverAgentRegistry(state: LinkState, outbox: AgentRegistryOutbox) {
  if (!outbox.hasPending()) return { status: 'synchronized', remaining: 0 };
  let record: z.infer<typeof linkCounter>;
  let request: (method: string, suffix: string, contents?: string) => Promise<Response>;
  try {
    ({ record, request } = await openAgentRegistry(state));
  } catch (error) {
    return { status: 'queued', reason: error instanceof InstallationLinkError ? error.message : 'Cannot reach the linked Registry' };
  }
  outbox.reconcile(record.epoch, Math.max(0, ...Object.values(record.applied).map(value => value ?? 0)));
  outbox.stageDesired();
  const result = await outbox.flush(request);
  return { status: result.held ? 'queued' : 'synchronized', ...result };
}
