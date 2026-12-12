import { createHash, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';

// Runs in the Oathweave container. Its native HTTPS endpoint uses the installed suite trust.
const base = 'https://oathweave:4200/api/v1/installations';
const serverId = /^(?!.*--)[a-z](?:[a-z0-9-]{0,46}[a-z0-9])?$/;
const keyFingerprint = /^(?:[a-f0-9]{4}(?::[a-f0-9]{4}){3}|[a-f0-9]{64})$/;
const transitions = new Set(['approve', 'suspend', 'resume', 'revoke']);
const terminalStatuses = new Set(['left', 'revoked']);
const statuses = new Set(['pending', 'active', 'suspended', ...terminalStatuses]);
class OperationError extends Error {}

function registryRecord(link) {
  if (!link || typeof link.id !== 'string' || !serverId.test(link.id) || !statuses.has(link.status) ||
      typeof link.origin !== 'string' || typeof link.ca !== 'string' || !Number.isInteger(link.linkProtocol))
    throw new OperationError('Ops returned an invalid Agent server record');
  const endpoint = new URL(link.origin);
  if (endpoint.origin !== link.origin || endpoint.protocol !== 'https:') throw new OperationError('Ops returned an invalid Agent HTTPS origin');
  const trust = createHash('sha256').update(new X509Certificate(link.ca).raw).digest('hex');
  return { id: link.id, record: { schema: 1, status: terminalStatuses.has(link.status) ? 'left' : link.status,
    origin: link.origin, linkProtocol: link.linkProtocol, trust: 'sha256:' + trust } };
}

export async function agentServerOperation(input, transport = fetch) {
  const { operation, id, fingerprint, operatorToken } = input;
  if (typeof operatorToken !== 'string' || !/^[A-Za-z0-9_.-]{1,16384}$/.test(operatorToken))
    throw new OperationError('A protected Ops operator access token is required');
  const call = async (suffix = '', content, method = content === undefined ? 'GET' : 'POST') => {
    const response = await transport(base + suffix, { method,
      headers: { authorization: 'Bearer ' + operatorToken, ...(content === undefined ? {} : { 'content-type': 'application/json' }) },
      redirect: 'error', signal: AbortSignal.timeout(15_000),
      ...(content === undefined ? {} : { body: JSON.stringify(content) }) });
    if (!response.ok) {
      await response.body?.cancel();
      throw new OperationError(`Ops installation endpoint returned HTTP ${response.status}`);
    }
    if (method === 'PUT') {
      if (response.status !== 204) throw new OperationError('Ops did not confirm the access mode');
      return;
    }
    return response.json();
  };
  if (operation === 'access-mode') {
    const accessMode = input.accessMode;
    if (typeof id !== 'string' || !serverId.test(id) || !['explicit', 'tenant-wide'].includes(accessMode))
      throw new OperationError('Supply an Agent server ID and explicit or tenant-wide');
    await call('/' + id + '/access-mode', { accessMode }, 'PUT');
    return { output: { id, accessMode }, records: [] };
  }
  if (operation === 'token') {
    const receipt = await call('/join-tokens', {});
    if (!receipt || typeof receipt.token !== 'string' || !/^hjt_[A-Za-z0-9._-]{1,512}$/.test(receipt.token) ||
        typeof receipt.expiresAt !== 'string' || !Number.isFinite(Date.parse(receipt.expiresAt)))
      throw new OperationError('Ops returned an invalid join token receipt');
    return { output: { token: receipt.token, expiresAt: receipt.expiresAt }, records: [] };
  }
  if (transitions.has(operation)) {
    if (typeof id !== 'string' || !serverId.test(id) || (operation === 'approve' && !keyFingerprint.test(fingerprint)))
      throw new OperationError('Use an exact Agent server ID and its reviewed fingerprint for approval');
    const link = await call('/' + id + '/' + operation, operation === 'approve' ? { keyFingerprint: fingerprint } : {});
    const { record, id: linkedId } = registryRecord(link);
    if (linkedId !== id) throw new OperationError('Ops returned a different Agent server');
    return { output: { id, status: link.status, keyFingerprint: link.keyFingerprint }, records: [{ id, record }] };
  }
  if (operation !== 'list' && operation !== 'reconcile') throw new OperationError('Unsupported Ops Agent server action');
  const records = new Map();
  const links = [];
  let cursor;
  do {
    const page = await call(cursor ? '?cursor=' + encodeURIComponent(cursor) : '');
    if (!Array.isArray(page?.data) || (page.nextCursor !== null && (typeof page.nextCursor !== 'string' || !serverId.test(page.nextCursor))))
      throw new OperationError('Ops returned an invalid Agent server directory');
    for (const link of page.data) {
      const view = registryRecord(link);
      const { id } = view;
      if (records.has(id) || (cursor && id <= cursor)) throw new OperationError('Ops repeated an Agent server record');
      records.set(id, view);
      links.push({ id, status: link.status, origin: link.origin, products: link.products, keyFingerprint: link.keyFingerprint });
    }
    if (page.nextCursor && (!records.has(page.nextCursor) || cursor && page.nextCursor <= cursor))
      throw new OperationError('Ops returned an invalid directory cursor');
    cursor = page.nextCursor;
  } while (cursor);
  return { output: operation === 'list' ? { agentServers: links } : { reconciled: records.size },
    records: operation === 'reconcile' ? [...records.values()] : [] };
}

if (!process.argv[1]) {
  try {
    const input = JSON.parse(readFileSync(0, 'utf8'));
    console.log(JSON.stringify(await agentServerOperation(input)));
  } catch (error) {
    console.error(error instanceof OperationError ? error.message : 'Could not read the Ops Agent server response over HTTPS');
    process.exitCode = 1;
  }
}
