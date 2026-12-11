import { constants, closeSync, fstatSync, fsyncSync, lstatSync, mkdirSync, openSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { z } from 'zod';
import { parseJsonBytes, readBodyBounded } from '@hivemagnus/hive-common/fetch';
import { agentSyncRequest, agentObservationsRequest, agentSetupItemUpdate, setupItemId } from './schema.js';
import { findSecret } from './secrets.js';

const maximumBody = 1024 * 1024;
const positive = z.int().positive();
const counter = z.strictObject({ epoch: positive, revision: z.int().nonnegative() });
const kindSchema = z.union([z.literal('sync'), z.literal('observations'), z.templateLiteral(['setup-', setupItemId])]);
type Kind = z.infer<typeof kindSchema>;
type Entry = { kind: Kind; file: string; epoch: number; revision: number; body: string };
type Desired = { kind: Kind; body: Record<string, unknown> };
const desiredSchema = z.array(z.strictObject({ kind: kindSchema, body: z.record(z.string(), z.unknown()) })).min(1).max(34);
type Counter = z.infer<typeof counter>;
export type AgentRegistryWriter = (method: 'POST' | 'PUT', suffix: string, body: string) => Promise<Response>;

function validatePayload(kind: Kind, payload: unknown) {
  if (findSecret(payload)) throw new Error('Agent Registry outbox refuses credential fields');
  if (kind === 'sync') return agentSyncRequest.parse(payload);
  if (kind === 'observations') return agentObservationsRequest.parse(payload);
  return agentSetupItemUpdate.parse(payload);
}

/** The host holds a per-installation flock around every read, enqueue and flush. */
export class AgentRegistryOutbox {
  constructor(private readonly directory: string) {
    mkdirSync(directory, { mode: 0o700, recursive: true });
    const info = lstatSync(directory);
    if (!info.isDirectory() || info.uid !== process.getuid?.() || (info.mode & 0o777) !== 0o700)
      throw new Error('Agent Registry outbox needs an operator-owned private directory');
  }

  private syncDirectory(): void {
    const handle = openSync(this.directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    try { fsyncSync(handle); } finally { closeSync(handle); }
  }

  private write(file: string, contents: string): void {
    if (Buffer.byteLength(contents) > maximumBody) throw new Error('Agent Registry outbox entry exceeds the Registry write limit');
    const temporary = join(this.directory, '.write-' + randomUUID());
    try {
      writeFileSync(temporary, contents, { flag: 'wx', mode: 0o600, flush: true });
      renameSync(temporary, file);
      this.syncDirectory();
    } finally {
      rmSync(temporary, { force: true });
    }
  }

  private read(file: string): string | null {
    const path = join(this.directory, file);
    let handle: number;
    try { handle = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return null;
      throw error;
    }
    try {
      const stat = fstatSync(handle);
      if (!stat.isFile() || stat.uid !== process.getuid?.() || (stat.mode & 0o777) !== 0o600 || stat.size > maximumBody)
        throw new Error('Agent Registry outbox needs operator-owned private recording files');
      return readFileSync(handle, 'utf8');
    } finally { closeSync(handle); }
  }

  private metadata(): Counter | null {
    const body = this.read('counter.json');
    return body === null ? null : counter.parse(JSON.parse(body));
  }

  private entries(): Entry[] {
    return readdirSync(this.directory).flatMap((file) => {
      const parts = /^(\d+)-([a-z0-9-]+)\.json$/.exec(file);
      if (!parts) return [];
      const kind = kindSchema.parse(parts[2]);
      const body = this.read(file);
      if (body === null) throw new Error('Agent Registry outbox entry disappeared during the host lock');
      const { epoch, revision } = validatePayload(kind, JSON.parse(body));
      if (String(revision) !== parts[1]) throw new Error('Agent Registry outbox entry has the wrong revision');
      return [{ kind, file, body, epoch, revision }];
    }).sort((a, b) => a.revision - b.revision);
  }

  /** Call after reading the signed server's Registry record. Newer epochs invalidate the old spool. */
  reconcile(epoch: number, applied: number): void {
    const remote = counter.parse({ epoch, revision: applied });
    const local = this.metadata();
    if (local && local.epoch > epoch) throw new Error('The Ops Registry link epoch is older than the local outbox');
    const pending = this.entries();
    if (pending.some(entry => entry.epoch > epoch)) throw new Error('A newer local outbox entry is waiting for its Registry epoch');
    const revision = pending.reduce((latest, entry) => entry.epoch === epoch ? Math.max(latest, entry.revision) : latest,
      Math.max(remote.revision, local?.epoch === epoch ? local.revision : 0));
    this.write(join(this.directory, 'counter.json'), JSON.stringify({ epoch, revision }));
    for (const entry of pending) if (entry.epoch !== epoch) rmSync(join(this.directory, entry.file));
    this.syncDirectory();
  }

  enqueue(entries: Desired[]): number[] {
    const local = this.metadata();
    if (!local) throw new Error('The Agent Registry outbox has not read an active Registry record yet');
    const largest = this.entries().reduce((current, entry) => entry.epoch === local.epoch ? Math.max(current, entry.revision) : current, local.revision);
    const prepared = entries.map(({ kind: requestedKind, body }, index) => {
      const kind = kindSchema.parse(requestedKind);
      const revision = positive.parse(largest + index + 1);
      const value = validatePayload(kind, { ...body, epoch: local.epoch, revision });
      return { kind, value, revision };
    });
    for (const { kind, value, revision } of prepared) this.write(join(this.directory, `${revision}-${kind}.json`), JSON.stringify(value));
    const revision = prepared.at(-1)?.revision ?? largest;
    this.write(join(this.directory, 'counter.json'), JSON.stringify({ epoch: local.epoch, revision }));
    return prepared.map(entry => entry.revision);
  }

  /** A fresh local snapshot is retained before attempting to contact Ops, even before its first epoch read. */
  saveDesired(entries: Desired[]): void {
    const batch = desiredSchema.parse(entries);
    for (const entry of batch) validatePayload(entry.kind, { ...entry.body, epoch: 1, revision: 1 });
    this.write(join(this.directory, 'desired.json'), JSON.stringify(batch));
  }

  hasPending(): boolean {
    return this.read('desired.json') !== null || this.entries().length > 0;
  }

  stageDesired(): void {
    const body = this.read('desired.json');
    if (body === null) return;
    this.enqueue(desiredSchema.parse(JSON.parse(body)));
    rmSync(join(this.directory, 'desired.json'));
    this.syncDirectory();
  }

  async flush(send: AgentRegistryWriter): Promise<{ remaining: number; held?: string }> {
    const local = this.metadata();
    if (!local) throw new Error('Read the Registry link epoch before flushing the outbox');
    const pending = this.entries();
    for (const [index, entry] of pending.entries()) {
      if (entry.epoch !== local.epoch) return { remaining: pending.length - index, held: 'link_epoch_mismatch' };
      const method = entry.kind === 'sync' ? 'POST' : 'PUT';
      const path = entry.kind.startsWith('setup-') ? 'setup/items/' + entry.kind.slice(6) : entry.kind;
      const response = await send(method, path, entry.body).catch(() => null);
      if (!response) return { remaining: pending.length - index, held: 'unreachable' };
      const outcome = await this.checkReply(response, entry.revision);
      if (outcome) return { remaining: pending.length - index, held: outcome };
      rmSync(join(this.directory, entry.file));
      this.syncDirectory();
    }
    return { remaining: 0 };
  }

  private async checkReply(response: Response, revision: number): Promise<string | undefined> {
    const data = await readBodyBounded(response, 16 * 1024).then(parseJsonBytes).catch(() => null);
    if (response.status === 200) {
      const ack = z.object({ schema: z.literal(1), acknowledged: positive }).safeParse(data);
      return ack.success && ack.data.acknowledged >= revision ? undefined : 'invalid_acknowledgement';
    }
    const refused = z.object({ error: z.object({ code: z.string().regex(/^[a-z_]{1,64}$/), applied: positive.optional() }) }).safeParse(data);
    if (response.status === 409 && refused.success && refused.data.error.code === 'stale_revision')
      return (refused.data.error.applied ?? 0) > revision ? undefined : 'invalid_acknowledgement';
    return response.status < 500 && refused.success ? refused.data.error.code : `http_${response.status}`;
  }
}
