// HTTP layer: auth, routing, body handling and the session workflow from docs/api.md.
import { randomUUID } from "node:crypto";
import { createReadStream } from "node:fs";
import { readFile, unlink } from "node:fs/promises";
import { createServer } from "node:http";
import type { IncomingMessage, Server, ServerResponse } from "node:http";
import path from "node:path";
import { clampSetting, sanitizeGuideTick, sanitizePlan, sanitizeRefinement } from "./clamp.ts";
import { ClientAbortedError, HttpError, ModelError } from "./errors.ts";
import type { ModelClient, ImageInput, ModelRequest } from "./llm.ts";
import { DEFAULT_MEDIA_CONFIG, Semaphore, extractVideoFrames, normaliseImage, receiveToFile } from "./media.ts";
import type { MediaConfig } from "./media.ts";
import { GUIDE_ASK, GUIDE_SYSTEM, PLAN_ASK, PLAN_SYSTEM, REFINE_ASK, REFINE_SYSTEM, guideIntro, planIntro, refineIntro } from "./prompts.ts";
import { applySideRule, judgeSide, measuredFacts } from "./measure.ts";
import type { SideRuleContext } from "./measure.ts";
import { GUIDE_SCHEMA, GUIDE_SCHEMA_MEASURED, PLAN_SCHEMA, REFINEMENT_SCHEMA } from "./schemas.ts";
import { Store, toPublicSession } from "./store.ts";
import type { MediaKind, MediaRecord, MediaSource, Plan, SessionRecord } from "./types.ts";
import { parseCreateSession, parseGuideRequest, parsePlanRequest, parsePlanSettingsRequest, parseRefineRequest } from "./validate.ts";

export const VERSION = "0.1.0";

export type AppOptions = {
  dataDir: string;
  ownerLogins: string[];
  model: ModelClient;
  /** The fast model for POST guide (default: `model`). */
  guideModel?: ModelClient;
  /** How the guide call is made (thinking, effort, tokens, caching). */
  guideCall?: Partial<GuideCall>;
  media?: Partial<MediaConfig>;
  limits?: Partial<Limits>;
  log?: (msg: string) => void;
};

export type Limits = {
  photoBytes: number;
  videoBytes: number;
  jsonBytes: number;
  listSessions: number;
  mediaPerSession: number;
  planImages: number;
  refineScoutImages: number;
  refineHistory: number;
  ffmpegConcurrency: number;
  /** Decoded size of one guide frame (and of the baseline). */
  guideFrameBytes: number;
  guideLongEdge: number;
  guideHistory: number;
  /** Hard deadline for a guide tick, then 504 guide_timeout. */
  guideTimeoutMs: number;
};

export type GuideCall = Pick<ModelRequest, "effort" | "maxTokens" | "thinking" | "cacheSystem">;

/** Low effort, small output, cached system prompt; main.ts turns thinking off where the model allows it. */
export const DEFAULT_GUIDE_CALL: GuideCall = { effort: "low", maxTokens: 1500, thinking: "adaptive", cacheSystem: true };

export const DEFAULT_LIMITS: Limits = {
  photoBytes: 25 * 1024 * 1024,
  videoBytes: 400 * 1024 * 1024,
  jsonBytes: 256 * 1024,
  listSessions: 50,
  mediaPerSession: 100,
  planImages: 12,
  refineScoutImages: 2,
  refineHistory: 4,
  ffmpegConcurrency: 2,
  guideFrameBytes: 300 * 1024,
  guideLongEdge: 768,
  guideHistory: 6,
  guideTimeoutMs: 20_000,
};

/** Room for two base64 frames plus the rest of a guide body (light states, history, feedback). */
const guideJsonBytes = (l: Limits) => 2 * Math.ceil(l.guideFrameBytes / 3) * 4 + l.jsonBytes;

class GuideTimeoutError extends HttpError {
  constructor(ms: number) {
    super(504, "guide_timeout", `no answer within ${Math.round(ms / 1000)} s; send the next frame`);
  }
}

const CONTENT_TYPES: Record<string, "image" | "video"> = {
  "image/jpeg": "image",
  "image/png": "image",
  "image/heic": "image",
  "video/mp4": "video",
  "video/quicktime": "video",
};

const LOOPBACK = new Set(["127.0.0.1", "::1", "::ffff:127.0.0.1"]);

/**
 * /v1/* is answered only for the owner's Tailscale login, or for a loopback peer with no
 * X-Forwarded-For (local testing). `tailscale serve` connects from loopback and always sets
 * X-Forwarded-For, so a tailnet caller without the owner login is refused.
 */
export function isAuthorized(
  headers: IncomingMessage["headers"],
  remoteAddress: string | undefined,
  ownerLogins: string[],
): boolean {
  const login = headers["tailscale-user-login"];
  if (typeof login === "string" && login.trim() !== "") {
    const l = login.trim().toLowerCase();
    if (ownerLogins.some((o) => o.toLowerCase() === l)) return true;
  }
  return remoteAddress !== undefined && LOOPBACK.has(remoteAddress) && headers["x-forwarded-for"] === undefined;
}

function sendJson(res: ServerResponse, status: number, body: unknown, headers: Record<string, string> = {}): void {
  if (res.headersSent || res.destroyed) return;
  const data = JSON.stringify(body);
  res.writeHead(status, { "content-type": "application/json; charset=utf-8", "content-length": Buffer.byteLength(data), "cache-control": "no-store", ...headers });
  res.end(data);
}

function sendError(res: ServerResponse, err: HttpError): void {
  sendJson(res, err.status, { error: { code: err.code, message: err.message } }, err.headers);
}

async function readJson(req: IncomingMessage, limit: number): Promise<unknown> {
  const type = req.headers["content-type"];
  if (type !== undefined && !/^application\/json\b/i.test(type)) {
    throw new HttpError(415, "unsupported_media_type", "the body must be application/json");
  }
  const declared = Number(req.headers["content-length"] ?? "0");
  if (declared > limit) throw new HttpError(413, "too_large", `body exceeds ${limit} bytes`, { connection: "close" });
  const { chunks, total } = await readBody(req, limit);
  if (total === 0) throw new HttpError(400, "invalid_request", "the request body is empty");
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new HttpError(400, "invalid_json", "the request body is not valid JSON");
  }
}

/**
 * Collect a small body with a byte cap. On overflow the request is paused, not destroyed, so
 * the 413 can still be sent (the connection is closed after it). Abort → ClientAbortedError.
 */
function readBody(req: IncomingMessage, limit: number): Promise<{ chunks: Buffer[]; total: number }> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    const done = (err?: Error) => {
      req.off("data", onData);
      req.off("end", onEnd);
      req.off("error", onError);
      req.off("close", onClose);
      if (err) {
        req.pause();
        reject(err);
      } else resolve({ chunks, total });
    };
    const onData = (chunk: Buffer) => {
      total += chunk.length;
      if (total > limit) return done(new HttpError(413, "too_large", `body exceeds ${limit} bytes`, { connection: "close" }));
      chunks.push(chunk);
    };
    const onEnd = () => done();
    const onError = (err: Error) => done(new ClientAbortedError(err.message));
    const onClose = () => {
      if (!req.complete) done(new ClientAbortedError());
    };
    req.on("data", onData);
    req.on("end", onEnd);
    req.on("error", onError);
    req.on("close", onClose);
  });
}

export class GafferApp {
  readonly store: Store;
  private opts: AppOptions;
  private limits: Limits;
  private mediaCfg: MediaConfig;
  private ffmpeg: Semaphore;
  private log: (msg: string) => void;
  private modelBusy = new Set<string>();
  private guideBusy = new Set<string>();
  private guideCall: GuideCall;

  constructor(opts: AppOptions) {
    this.opts = opts;
    this.limits = { ...DEFAULT_LIMITS, ...opts.limits };
    this.mediaCfg = { ...DEFAULT_MEDIA_CONFIG, ...opts.media };
    this.ffmpeg = new Semaphore(this.limits.ffmpegConcurrency);
    this.log = opts.log ?? ((m) => console.error(m));
    this.guideCall = { ...DEFAULT_GUIDE_CALL, ...opts.guideCall };
    this.store = new Store(opts.dataDir, this.log);
  }

  async init(): Promise<void> {
    await this.store.init();
  }

  createServer(): Server {
    const server = createServer((req, res) => {
      const started = Date.now();
      res.on("finish", () => this.log(`${req.method} ${req.url?.split("?")[0]} ${res.statusCode} ${Date.now() - started}ms`));
      this.handle(req, res).catch((err: unknown) => this.fail(req, res, err));
    });
    server.headersTimeout = 30_000;
    server.requestTimeout = 30 * 60_000; // a 400 MB video over a phone connection can take a while
    server.keepAliveTimeout = 10_000;
    return server;
  }

  private fail(req: IncomingMessage, res: ServerResponse, err: unknown): void {
    if (err instanceof ClientAbortedError) {
      this.log(`${req.method} ${req.url} aborted by client`);
      return;
    }
    if (err instanceof HttpError) {
      sendError(res, err);
      // The rest of an oversized body is not wanted: close once the error is out.
      if (err.headers.connection === "close") res.once("finish", () => req.destroy());
      return;
    }
    if (err instanceof ModelError) {
      sendError(res, new HttpError(502, "model_unavailable", `the lighting model could not answer: ${err.message}`));
      return;
    }
    this.log(`${req.method} ${req.url} internal error: ${(err as Error)?.stack ?? String(err)}`);
    sendError(res, new HttpError(500, "internal", "internal server error"));
  }

  private async handle(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const url = new URL(req.url ?? "/", "http://localhost");
    const parts = url.pathname.split("/").filter(Boolean);
    const method = req.method ?? "GET";

    if (url.pathname === "/health") {
      if (method !== "GET") throw methodNotAllowed("GET");
      return sendJson(res, 200, { ok: true, version: VERSION });
    }
    if (parts[0] !== "v1") throw new HttpError(404, "not_found", "no such endpoint");
    if (!isAuthorized(req.headers, req.socket.remoteAddress, this.opts.ownerLogins)) {
      throw new HttpError(403, "forbidden", "this server only answers its owner");
    }

    if (parts.length === 2 && parts[1] === "sessions") {
      if (method === "POST") return this.createSession(req, res);
      if (method === "GET") return this.listSessions(res);
      throw methodNotAllowed("GET, POST");
    }
    if (parts[1] !== "sessions" || parts.length < 3) throw new HttpError(404, "not_found", "no such endpoint");
    const session = this.store.get(parts[2]);

    if (parts.length === 3) {
      if (method !== "GET") throw methodNotAllowed("GET");
      return sendJson(res, 200, toPublicSession(requireSession(session)));
    }
    const action = parts[3];
    if (action === "media" && parts.length === 4) {
      if (method !== "POST") throw methodNotAllowed("POST");
      return this.uploadMedia(req, res, requireSession(session), url);
    }
    if (action === "media" && parts.length === 5) {
      if (method !== "GET") throw methodNotAllowed("GET");
      return this.getMedia(res, requireSession(session), parts[4]);
    }
    if (action === "plan" && parts.length === 4) {
      if (method !== "POST") throw methodNotAllowed("POST");
      return this.plan(req, res, requireSession(session));
    }
    if (action === "plan" && parts.length === 5 && parts[4] === "settings") {
      if (method !== "PUT") throw methodNotAllowed("PUT");
      return this.planSettings(req, res, requireSession(session));
    }
    if (action === "guide" && parts.length === 4) {
      if (method !== "POST") throw methodNotAllowed("POST");
      return this.guide(req, res, requireSession(session));
    }
    if (action === "refine" && parts.length === 4) {
      if (method !== "POST") throw methodNotAllowed("POST");
      return this.refine(req, res, requireSession(session));
    }
    throw new HttpError(404, "not_found", "no such endpoint");
  }

  private async createSession(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = parseCreateSession(await readJson(req, this.limits.jsonBytes));
    const rec: SessionRecord = { id: randomUUID(), createdAt: new Date().toISOString(), lights: body.lights, media: [], refinements: [] };
    if (body.name !== undefined) rec.name = body.name;
    if (body.look !== undefined) rec.look = body.look;
    await this.store.create(rec);
    sendJson(res, 201, toPublicSession(rec));
  }

  private listSessions(res: ServerResponse): void {
    const sessions = this.store.list(this.limits.listSessions).map((s) => {
      const item: { id: string; createdAt: string; name?: string; look?: string } = { id: s.id, createdAt: s.createdAt };
      if (s.name !== undefined) item.name = s.name;
      if (s.look !== undefined) item.look = s.look;
      return item;
    });
    sendJson(res, 200, { sessions });
  }

  private async uploadMedia(req: IncomingMessage, res: ServerResponse, session: SessionRecord, url: URL): Promise<void> {
    const kind = url.searchParams.get("kind");
    if (kind !== "photo" && kind !== "video" && kind !== "frame") {
      throw new HttpError(400, "invalid_request", "query parameter kind must be photo, video or frame");
    }
    const sourceParam = url.searchParams.get("source");
    if (sourceParam !== null && sourceParam !== "phone" && sourceParam !== "camera") {
      throw new HttpError(400, "invalid_request", "query parameter source must be phone or camera");
    }
    const source = (sourceParam ?? undefined) as MediaSource | undefined;
    const contentType = (req.headers["content-type"] ?? "").split(";")[0].trim().toLowerCase();
    const family = CONTENT_TYPES[contentType];
    if (family === undefined) {
      throw new HttpError(415, "unsupported_media", `Content-Type must be one of ${Object.keys(CONTENT_TYPES).join(", ")}`);
    }
    if ((kind === "video") !== (family === "video")) {
      throw new HttpError(415, "unsupported_media", `kind=${kind} does not match Content-Type ${contentType}`);
    }
    if (session.media.length >= this.limits.mediaPerSession) {
      throw new HttpError(409, "too_many_media", `a session holds at most ${this.limits.mediaPerSession} media`);
    }
    const limit = kind === "video" ? this.limits.videoBytes : this.limits.photoBytes;
    const declared = req.headers["content-length"];
    if (declared !== undefined && Number(declared) > limit) {
      throw new HttpError(413, "too_large", `upload exceeds the ${limit} byte limit`, { connection: "close" });
    }

    const tmp = this.store.tmpPath(".upload");
    const mediaId = randomUUID();
    const dir = this.store.mediaDir(session.id);
    const written: string[] = [];
    try {
      const bytes = await receiveToFile(req, tmp, limit);
      if (bytes === 0) throw new HttpError(400, "invalid_request", "the upload is empty");
      await this.ffmpeg.run(async () => {
        if (kind === "video") {
          const files = await extractVideoFrames(tmp, (i) => {
            const f = path.join(dir, `${mediaId}-${i}.jpg`);
            written.push(f);
            return f;
          }, this.mediaCfg);
          written.splice(0, written.length, ...files);
        } else {
          const f = path.join(dir, `${mediaId}-0.jpg`);
          written.push(f);
          await normaliseImage(tmp, f, this.mediaCfg);
        }
      });
      const media: MediaRecord = {
        id: mediaId,
        kind: kind as MediaKind,
        createdAt: new Date().toISOString(),
        frames: written.length,
        files: written.map((f) => path.basename(f)),
      };
      if (source !== undefined) media.source = source;
      await this.store.update(session.id, (rec) => {
        if (rec.media.length >= this.limits.mediaPerSession) {
          throw new HttpError(409, "too_many_media", `a session holds at most ${this.limits.mediaPerSession} media`);
        }
        rec.media.push(media);
      });
      written.length = 0; // committed: keep the frames
      sendJson(res, 201, { id: media.id, kind: media.kind, createdAt: media.createdAt, frames: media.frames });
    } finally {
      // The original upload (video included) is never kept; frames are kept only once committed.
      await removeQuietly(tmp, this.log);
      for (const f of written) await removeQuietly(f, this.log);
    }
  }

  private async getMedia(res: ServerResponse, session: SessionRecord, mediaId: string): Promise<void> {
    const media = session.media.find((m) => m.id === mediaId);
    if (media === undefined || media.files.length === 0) throw new HttpError(404, "unknown_media", "no such media in this session");
    const file = path.join(this.store.mediaDir(session.id), media.files[0]);
    const stream = createReadStream(file);
    await new Promise<void>((resolve, reject) => {
      stream.once("open", () => {
        res.writeHead(200, { "content-type": "image/jpeg", "cache-control": "private, max-age=86400, immutable" });
        stream.pipe(res);
      });
      stream.once("error", (err) => {
        if (res.headersSent) {
          res.destroy(err);
          resolve();
        } else reject(err);
      });
      res.once("close", () => {
        stream.destroy();
        resolve();
      });
    });
  }

  private async loadJpegs(session: SessionRecord, files: { media: MediaRecord; file: string; label: string }[]): Promise<ImageInput[]> {
    const dir = this.store.mediaDir(session.id);
    return Promise.all(files.map(async (f) => ({ label: f.label, jpeg: await readFile(path.join(dir, f.file)) })));
  }

  /** The scout photos and videos a plan uses: `ids` (in upload order), or every one when absent. */
  private scoutMedia(session: SessionRecord, ids: string[] | undefined): MediaRecord[] {
    const scout = session.media.filter((m) => m.kind === "photo" || m.kind === "video");
    if (ids === undefined) return scout;
    const wanted = new Set(ids);
    return scout.filter((m) => wanted.has(m.id));
  }

  /**
   * Photos first (in upload order), then video frames spread evenly across the videos. When
   * there are both, the videos keep at least a third of the budget (one frame each at the very
   * least) so a window or practical seen only in a walkthrough is not crowded out by photos.
   * Any share one kind cannot use goes to the other.
   */
  private pickScoutImages(scout: MediaRecord[], max: number): { media: MediaRecord; file: string; label: string }[] {
    const photos = scout.filter((m) => m.kind === "photo" && m.files.length > 0);
    const videos = scout.filter((m) => m.kind === "video" && m.files.length > 0);
    const totalFrames = videos.reduce((n, v) => n + v.files.length, 0);
    const reserve = photos.length > 0 && totalFrames > 0 ? Math.min(totalFrames, Math.max(videos.length, Math.ceil(max / 3)), max - 1) : 0;
    const photoCount = Math.max(0, Math.min(photos.length, max - reserve));
    const frameBudget = Math.max(0, Math.min(totalFrames, max - photoCount));
    // Round-robin so every video gets a frame before any gets a second.
    const perVideo = videos.map(() => 0);
    for (let left = frameBudget; left > 0; ) {
      for (let vi = 0; vi < videos.length && left > 0; vi++) {
        if (perVideo[vi] < videos[vi].files.length) {
          perVideo[vi]++;
          left--;
        }
      }
    }
    const picked: { media: MediaRecord; file: string; label: string }[] = [];
    for (const p of photos.slice(0, photoCount)) {
      picked.push({ media: p, file: p.files[0], label: `Image ${picked.length + 1}: scout photo (${p.source ?? "phone"}).` });
    }
    videos.forEach((v, vi) => {
      const n = perVideo[vi];
      for (let k = 0; k < n; k++) {
        const idx = n === 1 ? Math.floor(v.files.length / 2) : Math.round((k * (v.files.length - 1)) / (n - 1));
        picked.push({ media: v, file: v.files[idx], label: `Image ${picked.length + 1}: frame ${idx + 1} of ${v.files.length} from scouting video ${vi + 1}.` });
      }
    });
    return picked;
  }

  private async withModelSlot<T>(sessionId: string, fn: () => Promise<T>, slots = this.modelBusy, busyMessage = "a plan or refinement for this session is already being made; GET the session when it finishes"): Promise<T> {
    if (slots.has(sessionId)) throw new HttpError(409, "busy", busyMessage);
    slots.add(sessionId);
    try {
      return await fn();
    } finally {
      slots.delete(sessionId);
    }
  }

  /**
   * The live loop: one frame in, one spoken instruction out. Nothing is stored and the frames
   * never touch the disk. The model call is cancelled when the client goes away or the deadline
   * passes; the session's guide slot is released on every path.
   */
  private async guide(req: IncomingMessage, res: ServerResponse, session: SessionRecord): Promise<void> {
    const body = parseGuideRequest(await readJson(req, guideJsonBytes(this.limits)), {
      frameBytes: this.limits.guideFrameBytes,
      longEdge: this.limits.guideLongEdge,
      history: this.limits.guideHistory,
    });
    const plan = session.plan;
    if (plan === undefined) throw new HttpError(409, "no_plan", "make a plan before the live guide");
    const placement = body.step === "position" ? plan.placements.find((p) => p.lightId === body.lightId) : undefined;
    if (body.step === "position" && placement === undefined) {
      throw new HttpError(404, "unknown_light", "lightId is not a light in the plan");
    }
    // The phone's numbers decide the side (docs/api.md, "Measured side"); the model never guesses it.
    const judgement = judgeSide(body.measured, placement);
    const sideRule: SideRuleContext = { step: body.step, role: placement?.role, judgement, history: body.history };
    if (body.feedback !== undefined) sideRule.feedback = body.feedback;
    const facts = measuredFacts(body.step, body.measured, judgement);
    const tick = await this.withModelSlot(
      session.id,
      async () => {
        const forced = applySideRule(sideRule);
        if (forced !== undefined) {
          this.log(`guide: session ${session.id} ${body.step} measured wrong side (${judgement.lit?.side} for ${judgement.intended}), answered without the model`);
          return forced;
        }
        const ac = new AbortController();
        const timer = setTimeout(() => ac.abort(new GuideTimeoutError(this.limits.guideTimeoutMs)), this.limits.guideTimeoutMs);
        const onClose = () => {
          if (!res.writableFinished) ac.abort(new ClientAbortedError("client went away during the guide call"));
        };
        res.on("close", onClose);
        try {
          const images: ImageInput[] = [{ label: "Current frame:", jpeg: body.frame }];
          if (body.baseline) images.push({ label: "Baseline (this light off):", jpeg: body.baseline });
          const call = this.opts.guideModel ?? this.opts.model;
          // Race the call against the abort so a model client that ignores the signal still
          // cannot hold the request (or the session's slot) past the deadline.
          const result = await raceAbort(
            call.generate({
              system: GUIDE_SYSTEM,
              intro: guideIntro({
                step: body.step,
                lights: session.lights,
                look: session.planContext?.look,
                plan,
                lightId: body.lightId,
                lightStates: body.lightStates.filter((s) => session.lights.some((l) => l.id === s.lightId)),
                history: body.history,
                feedback: body.feedback,
                hasBaseline: body.baseline !== undefined,
                measuredFacts: facts.lines,
              }),
              images,
              ask: GUIDE_ASK,
              schema: facts.sideStated ? GUIDE_SCHEMA_MEASURED : GUIDE_SCHEMA,
              ...this.guideCall,
              signal: ac.signal,
            }),
            ac.signal,
          );
          const u = result.usage;
          this.log(
            `guide: session ${session.id} ${body.step} model ${result.model} ${result.ms}ms` +
              (u ? ` out ${u.outputTokens} (thinking ${u.thinkingTokens ?? "?"}) cache read ${u.cacheReadTokens} write ${u.cacheWriteTokens}` : ""),
          );
          const answer = sanitizeGuideTick(result.json, session.lights, body.lightStates, body.step === "position" ? body.lightId : undefined);
          // Defence in depth: the same rule on the model's answer (never `good` on a guarded wrong side).
          return applySideRule(sideRule, answer) ?? answer;
        } finally {
          clearTimeout(timer);
          res.off("close", onClose);
        }
      },
      this.guideBusy,
      "a guide call for this session is still running; send the next frame when it answers",
    );
    sendJson(res, 200, tick);
  }

  private async plan(req: IncomingMessage, res: ServerResponse, session: SessionRecord): Promise<void> {
    const body = parsePlanRequest(await readJson(req, this.limits.jsonBytes), this.limits.mediaPerSession);
    const scout = this.scoutMedia(session, body.mediaIds);
    if (body.mediaIds !== undefined && scout.length !== body.mediaIds.length) {
      throw new HttpError(404, "unknown_media", "mediaIds lists media that is not a photo or video in this session");
    }
    if (scout.length === 0) {
      throw new HttpError(409, "no_media", "upload at least one photo or video of the location first");
    }
    const look = body.look ?? session.look;
    const plan = await this.withModelSlot(session.id, async () => {
      const picked = this.pickScoutImages(scout, this.limits.planImages);
      const shown = new Set(picked.map((p) => p.media.id));
      if (shown.size < scout.length) this.log(`plan: session ${session.id} image budget left out ${scout.length - shown.size} of ${scout.length} scout media`);
      const images = await this.loadJpegs(session, picked);
      const result = await this.opts.model.generate({
        system: PLAN_SYSTEM,
        intro: planIntro(body.lights, look, body.notes, images.length),
        images,
        ask: PLAN_ASK,
        schema: PLAN_SCHEMA,
        effort: "high",
        maxTokens: 24_000,
      });
      this.log(`plan: session ${session.id} model ${result.model} ${result.ms}ms attempts ${result.attempts}`);
      const p = sanitizePlan(result.json, body.lights, look ? look.slice(0, 120) : "Suggested look");
      // The model may take a while; store the result even if the client has gone away.
      await this.store.update(session.id, (rec) => {
        rec.lights = body.lights;
        rec.plan = p;
        rec.refinements = [];
        rec.planContext = {};
        if (look !== undefined) rec.planContext.look = look;
        if (body.notes !== undefined) rec.planContext.notes = body.notes;
        if (body.mediaIds !== undefined) rec.planContext.mediaIds = scout.map((m) => m.id);
      });
      return p;
    });
    sendJson(res, 200, plan);
  }

  /**
   * The values the user adopted for the current plan (the live guide's end result). They become
   * the plan's settings, so later guide and refine calls work toward them. Clamped like any
   * other setting; all or nothing.
   */
  private async planSettings(req: IncomingMessage, res: ServerResponse, session: SessionRecord): Promise<void> {
    const body = parsePlanSettingsRequest(await readJson(req, this.limits.jsonBytes));
    const { result } = await this.store.update(session.id, (rec): Plan => {
      const plan = rec.plan;
      if (plan === undefined) throw new HttpError(409, "no_plan", "make a plan before saving its settings");
      if (plan.id !== body.planId) throw new HttpError(409, "plan_changed", "the session has a newer plan; GET the session and adopt settings for that one");
      const updates = body.settings.map((s) => {
        const placement = plan.placements.find((p) => p.lightId === s.lightId);
        const light = rec.lights.find((l) => l.id === s.lightId);
        if (placement === undefined || light === undefined) throw new HttpError(404, "unknown_light", `${s.lightId} is not a light in the plan`);
        return { placement, setting: clampSetting(s, light) };
      });
      for (const u of updates) u.placement.setting = u.setting;
      return plan;
    });
    sendJson(res, 200, result);
  }

  private async refine(req: IncomingMessage, res: ServerResponse, session: SessionRecord): Promise<void> {
    const body = parseRefineRequest(await readJson(req, this.limits.jsonBytes));
    const plan = session.plan;
    if (plan === undefined) throw new HttpError(409, "no_plan", "make a plan before refining");
    const frame = session.media.find((m) => m.id === body.frameMediaId && m.kind === "frame");
    if (frame === undefined || frame.files.length === 0) throw new HttpError(404, "unknown_media", "frameMediaId is not a frame in this session");

    const refinement = await this.withModelSlot(session.id, async () => {
      const scout = this.pickScoutImages(this.scoutMedia(session, session.planContext?.mediaIds), this.limits.refineScoutImages).map((s, i) => ({ ...s, label: `Image ${i + 2}: original scout image, for reference.` }));
      const images = await this.loadJpegs(session, [{ media: frame, file: frame.files[0], label: "Image 1: the frame to judge." }, ...scout]);
      const result = await this.opts.model.generate({
        system: REFINE_SYSTEM,
        intro: refineIntro({
          lights: session.lights,
          look: session.planContext?.look,
          notes: session.planContext?.notes,
          plan,
          lightStates: body.lightStates.filter((s) => session.lights.some((l) => l.id === s.lightId)),
          camera: body.camera,
          feedback: body.feedback,
          history: session.refinements.slice(-this.limits.refineHistory),
          frameSource: frame.source,
        }),
        images,
        ask: REFINE_ASK,
        schema: REFINEMENT_SCHEMA,
        effort: "medium",
        maxTokens: 16_000,
      });
      this.log(`refine: session ${session.id} model ${result.model} ${result.ms}ms attempts ${result.attempts}`);
      const r = sanitizeRefinement(result.json, session.lights, body.lightStates);
      await this.store.update(session.id, (rec) => {
        rec.refinements.push(r);
      });
      return r;
    });
    sendJson(res, 200, refinement);
  }
}

/** Settles with `p`, or rejects with the signal's reason as soon as it aborts. */
function raceAbort<T>(p: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    p.catch(() => undefined);
    return Promise.reject(signal.reason);
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      p.catch(() => undefined); // the late settlement of the abandoned call is not an unhandled rejection
      reject(signal.reason);
    };
    signal.addEventListener("abort", onAbort, { once: true });
    p.then(
      (v) => {
        signal.removeEventListener("abort", onAbort);
        resolve(v);
      },
      (e: unknown) => {
        signal.removeEventListener("abort", onAbort);
        reject(e);
      },
    );
  });
}

function requireSession(s: SessionRecord | undefined): SessionRecord {
  if (s === undefined) throw new HttpError(404, "unknown_session", "no such session");
  return s;
}

function methodNotAllowed(allow: string): HttpError {
  return new HttpError(405, "method_not_allowed", `use ${allow}`, { allow });
}

async function removeQuietly(file: string, log: (msg: string) => void): Promise<void> {
  try {
    await unlink(file);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "ENOENT") log(`cleanup: could not remove ${file}: ${(err as Error).message}`);
  }
}

