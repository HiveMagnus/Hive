import { existsSync, readFileSync } from 'node:fs';
import { request as httpsRequest } from 'node:https';
import { Readable } from 'node:stream';
import { createOathweaveVerifier, OathweaveError, type OathweaveVerifier } from '@hivemagnus/hive-common/oathweave';
import { z } from 'zod';

/**
 * Oathweave sign-in for the inventory view. hive.sh writes `identity.json` beside the registry
 * credentials (config/hive-registry, mounted at /config); a registry without one accepts only
 * its shared credentials there. The file holds URLs and the audience, never a secret, so the
 * environment file the registry started with stays unchanged.
 */
export const INVENTORY_AUDIENCE = 'hive-registry';
export const INVENTORY_PERMISSION = 'registry:inventory';
/** Suite v4: an Agent server's machine client writes its own record with this permission. */
export const INSTALLATION_WRITE_PERMISSION = 'registry:installation:write';
/**
 * The access-token claim that names the installation a machine client belongs to (suite v4). The
 * identity service sets it on the token of a client an Agent server owns, from the link record;
 * the registry lets that token write the record with this ID only.
 */
export const INSTALLATION_CLAIM = 'hive_installation';
const SERVER_ID = /^(?!.*--)[a-z](?:[a-z0-9-]{0,46}[a-z0-9])?$/;

const httpsUrl = z.string().max(2048).refine((value) => {
  try {
    const url = new URL(value);
    return url.protocol === 'https:' && !url.username && !url.password && !url.search && !url.hash;
  } catch {
    return false;
  }
}, 'Expected a plain https URL');
export const identityFile = z.strictObject({
  schema: z.literal(1),
  issuer: httpsUrl,
  jwksUrl: httpsUrl,
  userinfoUrl: httpsUrl,
  audience: z.literal(INVENTORY_AUDIENCE),
  // The installation's internal authority, which signs Oathweave's internal certificate.
  authorityFile: z.string().regex(/^\/config\/[A-Za-z0-9._-]+\.pem$/).optional(),
});
export type IdentityFile = z.infer<typeof identityFile>;

export function loadIdentity(path: string): IdentityFile | undefined {
  if (!existsSync(path)) return undefined;
  const parsed = identityFile.safeParse(JSON.parse(readFileSync(path, 'utf8')));
  if (!parsed.success) throw new Error(`Hive Registry identity file ${path} is not valid: ${parsed.error.issues.map((issue) => issue.path.join('.') || '$').join(', ')}`);
  return parsed.data;
}

/** The largest identity answer this transport hands on; the verifier's own bounds are smaller. */
const IDENTITY_RESPONSE_MAX_BYTES = 1024 * 1024;
// Statuses whose answer has no body (the Fetch standard refuses a Response with one).
const NULL_BODY_STATUS = new Set([101, 103, 204, 205, 304]);

/**
 * fetch over node:https with the internal authority. Node's global fetch takes no CA, and the
 * registry's environment (and so NODE_EXTRA_CA_CERTS) is fixed when it was first provisioned.
 * The authority is read per request, so one published after the registry started is used.
 *
 * The answer is handed on as it arrives, never collected first: the verifier reads a key set up
 * to its own bound (256 KiB) and stops, which closes the connection. Whatever reads it, the body
 * ends with an error after a megabyte.
 */
export function authorityFetch(authorityFile: string | undefined): typeof fetch {
  return (async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url = new URL(input instanceof Request ? input.url : input.toString());
    if (url.protocol !== 'https:') throw new TypeError('Only https is supported');
    const headers = new Headers(init?.headers ?? (input instanceof Request ? input.headers : undefined));
    const ca = authorityFile && existsSync(authorityFile) ? readFileSync(authorityFile, 'utf8') : undefined;
    return await new Promise<Response>((resolve, reject) => {
      const outgoing = httpsRequest(url, { method: init?.method ?? 'GET', headers: Object.fromEntries(headers), ...(ca ? { ca } : {}), signal: init?.signal ?? undefined }, (incoming) => {
        const responseHeaders = new Headers();
        for (const [name, value] of Object.entries(incoming.headers)) if (typeof value === 'string') responseHeaders.set(name, value);
        const status = incoming.statusCode ?? 502;
        if (NULL_BODY_STATUS.has(status)) {
          incoming.resume();
          resolve(new Response(null, { status, headers: responseHeaders }));
          return;
        }
        let size = 0;
        const limited = new TransformStream<Uint8Array, Uint8Array>({
          transform(chunk, controller) {
            size += chunk.byteLength;
            if (size > IDENTITY_RESPONSE_MAX_BYTES) {
              incoming.destroy();
              controller.error(new Error('Identity response is too large'));
            } else controller.enqueue(chunk);
          },
        });
        // A reader that stops (cancel) or fails ends the stream from node, which closes the connection.
        resolve(new Response((Readable.toWeb(incoming) as ReadableStream<Uint8Array>).pipeThrough(limited), { status, headers: responseHeaders }));
      });
      outgoing.on('error', reject);
      outgoing.end();
    });
  }) as typeof fetch;
}

type AuthorizationFailure = { ok: false; status: number; code: string; message: string };

/** A token Oathweave refused keeps its status and reason; anything else means Oathweave is unreachable. */
function verificationFailure(error: unknown): AuthorizationFailure {
  if (error instanceof OathweaveError) return { ok: false, status: error.status, code: error.reason, message: error.message };
  return { ok: false, status: 503, code: 'identity_unavailable', message: 'Oathweave could not be reached' };
}

export type InventoryAuthorizer = (header: string) => Promise<{ ok: true } | AuthorizationFailure>;

/** Checks a person's Oathweave token: audience hive-registry and the inventory permission. */
export function inventoryAuthorizer(verifier: OathweaveVerifier): InventoryAuthorizer {
  return async (header) => {
    try {
      const principal = await verifier.verifyAuthorization(header, { accept: 'user' });
      if (!principal.permissions.includes(INVENTORY_PERMISSION)) return { ok: false, status: 403, code: 'insufficient_permission', message: `The inventory needs ${INVENTORY_PERMISSION}` };
      return { ok: true };
    } catch (error) {
      return verificationFailure(error);
    }
  };
}

/** Who an Oathweave token on an Agent server route is: an administrator, or one Agent server. */
export type AgentServerCaller = { kind: 'administrator' } | { kind: 'installation'; installation: string };
export type AgentServerAuthorizer = (header: string) => Promise<{ ok: true; caller: AgentServerCaller } | AuthorizationFailure>;

/**
 * A person with the inventory permission reads Agent server records like the inventory. A machine
 * client with the installation write permission and an installation claim acts for that Agent
 * server only; the claim on a person's token is ignored.
 */
export function agentServerAuthorizer(verifier: OathweaveVerifier): AgentServerAuthorizer {
  return async (header) => {
    try {
      const principal = await verifier.verifyAuthorization(header, { accept: 'any' });
      if (principal.kind === 'user') {
        if (!principal.permissions.includes(INVENTORY_PERMISSION)) return { ok: false, status: 403, code: 'insufficient_permission', message: `Agent servers need ${INVENTORY_PERMISSION}` };
        return { ok: true, caller: { kind: 'administrator' } };
      }
      if (!principal.permissions.includes(INSTALLATION_WRITE_PERMISSION)) return { ok: false, status: 403, code: 'insufficient_permission', message: `An Agent server needs ${INSTALLATION_WRITE_PERMISSION}` };
      const installation = principal.claims[INSTALLATION_CLAIM];
      if (typeof installation !== 'string' || !SERVER_ID.test(installation)) return { ok: false, status: 403, code: 'installation_claim_missing', message: `The token names no installation (${INSTALLATION_CLAIM})` };
      return { ok: true, caller: { kind: 'installation', installation } };
    } catch (error) {
      return verificationFailure(error);
    }
  };
}

function verifierFor(identity: IdentityFile): OathweaveVerifier {
  return createOathweaveVerifier({
    issuer: identity.issuer,
    audience: identity.audience,
    jwksUrl: identity.jwksUrl,
    userinfoUrl: identity.userinfoUrl,
    fetch: authorityFetch(identity.authorityFile),
  });
}

export function createInventoryAuthorizer(identity: IdentityFile): InventoryAuthorizer {
  return inventoryAuthorizer(verifierFor(identity));
}

/** Both authorizers over one verifier, so they share its key set cache. */
export function createAuthorizers(identity: IdentityFile): { inventoryAuthorizer: InventoryAuthorizer; agentServerAuthorizer: AgentServerAuthorizer } {
  const verifier = verifierFor(identity);
  return { inventoryAuthorizer: inventoryAuthorizer(verifier), agentServerAuthorizer: agentServerAuthorizer(verifier) };
}
