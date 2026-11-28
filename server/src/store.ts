// Sessions as JSON files (one per session, atomic writes) plus media JPEGs per session.
// Layout under the data dir:
//   sessions/<id>.json   media/<sessionId>/<file>.jpg   tmp/  (in-flight uploads; wiped at start)
import { randomUUID } from "node:crypto";
import { mkdir, open, readdir, readFile, rename, rm, unlink } from "node:fs/promises";
import path from "node:path";
import type { Session, SessionRecord } from "./types.ts";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const isUuid = (s: string) => UUID_RE.test(s);

export function toPublicSession(rec: SessionRecord): Session {
  const s: Session = {
    id: rec.id,
    createdAt: rec.createdAt,
    lights: rec.lights,
    media: rec.media.map((m) => ({ id: m.id, kind: m.kind, createdAt: m.createdAt, frames: m.frames })),
    refinements: rec.refinements,
  };
  if (rec.name !== undefined) s.name = rec.name;
  if (rec.look !== undefined) s.look = rec.look;
  if (rec.plan !== undefined) s.plan = rec.plan;
  return s;
}

/** Write a file so readers see either the old or the new content, never a torn one. */
export async function writeFileAtomic(file: string, data: string): Promise<void> {
  const tmp = `${file}.${randomUUID()}.tmp`;
  const fh = await open(tmp, "wx", 0o640);
  try {
    await fh.writeFile(data);
    await fh.sync();
  } catch (err) {
    await fh.close();
    await unlink(tmp).catch(() => undefined); // best effort; the original error is what matters
    throw err;
  }
  await fh.close();
  try {
    await rename(tmp, file);
  } catch (err) {
    await unlink(tmp).catch(() => undefined);
    throw err;
  }
}

export class Store {
  readonly dataDir: string;
  readonly sessionsDir: string;
  readonly mediaRoot: string;
  readonly tmpDir: string;
  private sessions = new Map<string, SessionRecord>();
  private locks = new Map<string, Promise<unknown>>();
  private log: (msg: string) => void;

  constructor(dataDir: string, log: (msg: string) => void = (m) => console.error(m)) {
    this.dataDir = dataDir;
    this.sessionsDir = path.join(dataDir, "sessions");
    this.mediaRoot = path.join(dataDir, "media");
    this.tmpDir = path.join(dataDir, "tmp");
    this.log = log;
  }

  async init(): Promise<void> {
    await mkdir(this.sessionsDir, { recursive: true, mode: 0o750 });
    await mkdir(this.mediaRoot, { recursive: true, mode: 0o750 });
    // Anything in tmp/ is a leftover from a crash mid-upload: nothing references it.
    await rm(this.tmpDir, { recursive: true, force: true });
    await mkdir(this.tmpDir, { recursive: true, mode: 0o750 });
    for (const name of await readdir(this.sessionsDir)) {
      const file = path.join(this.sessionsDir, name);
      if (name.endsWith(".tmp")) {
        await unlink(file);
        continue;
      }
      if (!name.endsWith(".json")) continue;
      try {
        const rec = JSON.parse(await readFile(file, "utf8")) as SessionRecord;
        if (typeof rec.id !== "string" || !isUuid(rec.id)) throw new Error("missing or invalid id");
        this.sessions.set(rec.id, rec);
      } catch (err) {
        this.log(`store: skipping unreadable session file ${name}: ${(err as Error).message}`);
      }
    }
  }

  get(id: string): SessionRecord | undefined {
    return isUuid(id) ? this.sessions.get(id) : undefined;
  }

  /** Newest first. */
  list(limit: number): SessionRecord[] {
    return [...this.sessions.values()].sort((a, b) => b.createdAt.localeCompare(a.createdAt)).slice(0, limit);
  }

  mediaDir(sessionId: string): string {
    return path.join(this.mediaRoot, sessionId);
  }

  tmpPath(suffix: string): string {
    return path.join(this.tmpDir, `${randomUUID()}${suffix}`);
  }

  async create(rec: SessionRecord): Promise<void> {
    await this.withLock(rec.id, async () => {
      await mkdir(this.mediaDir(rec.id), { recursive: true, mode: 0o750 });
      await this.persist(rec);
      this.sessions.set(rec.id, rec);
    });
  }

  /**
   * Read-modify-write under the session's lock. The mutation runs on a copy; memory is only
   * updated after the file is safely on disk, so a failed write leaves both unchanged.
   */
  async update<T>(id: string, mutate: (rec: SessionRecord) => T): Promise<{ rec: SessionRecord; result: T }> {
    return this.withLock(id, async () => {
      const current = this.sessions.get(id);
      if (current === undefined) throw new Error(`session ${id} vanished`);
      const next = structuredClone(current);
      const result = mutate(next);
      await this.persist(next);
      this.sessions.set(id, next);
      return { rec: next, result };
    });
  }

  private async persist(rec: SessionRecord): Promise<void> {
    await writeFileAtomic(path.join(this.sessionsDir, `${rec.id}.json`), JSON.stringify(rec, null, 1));
  }

  private async withLock<T>(id: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.locks.get(id) ?? Promise.resolve();
    const run = prev.then(fn, fn);
    const tail = run.catch(() => undefined); // the caller sees the error through `run`
    this.locks.set(id, tail);
    try {
      return await run;
    } finally {
      if (this.locks.get(id) === tail) this.locks.delete(id);
    }
  }
}
