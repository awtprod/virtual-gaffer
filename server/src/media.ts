// Upload streaming and ffmpeg work: every upload is size-capped while streaming, every child
// process has a timeout that kills it, and the number of concurrent ffmpeg jobs is bounded.
import { spawn } from "node:child_process";
import { createWriteStream } from "node:fs";
import { stat, unlink } from "node:fs/promises";
import type { IncomingMessage } from "node:http";
import { ClientAbortedError, HttpError } from "./errors.ts";

export type MediaConfig = {
  ffmpegPath: string;
  ffprobePath: string;
  maxLongEdge: number;
  maxVideoFrames: number;
  imageTimeoutMs: number;
  frameTimeoutMs: number;
  probeTimeoutMs: number;
};

export const DEFAULT_MEDIA_CONFIG: MediaConfig = {
  ffmpegPath: "/usr/bin/ffmpeg",
  ffprobePath: "/usr/bin/ffprobe",
  maxLongEdge: 1568,
  maxVideoFrames: 8,
  imageTimeoutMs: 60_000,
  frameTimeoutMs: 45_000,
  probeTimeoutMs: 20_000,
};

/**
 * Stream the request body into `file`, failing with 413 as soon as `limit` bytes are exceeded.
 * Never buffers the body. On any failure the partial file is removed. On 413 the request is
 * paused (not destroyed) so the caller can still send the error response.
 */
export function receiveToFile(req: IncomingMessage, file: string, limit: number): Promise<number> {
  return new Promise((resolve, reject) => {
    const out = createWriteStream(file, { flags: "wx", mode: 0o640 });
    let total = 0;
    let settled = false;
    let ending = false;

    const detach = () => {
      req.off("data", onData);
      req.off("end", onEnd);
      req.off("error", onReqError);
      req.off("close", onClose);
    };
    const fail = (err: Error) => {
      if (settled) return;
      settled = true;
      detach();
      req.pause();
      out.destroy();
      out.once("close", () => {
        unlink(file).then(
          () => reject(err),
          (unlinkErr: NodeJS.ErrnoException) => {
            if (unlinkErr.code !== "ENOENT") console.error(`upload: could not remove ${file}: ${unlinkErr.message}`);
            reject(err);
          },
        );
      });
    };
    const onData = (chunk: Buffer) => {
      total += chunk.length;
      if (total > limit) {
        fail(new HttpError(413, "too_large", `upload exceeds the ${limit} byte limit`, { connection: "close" }));
        return;
      }
      if (!out.write(chunk)) req.pause();
    };
    const onEnd = () => {
      if (settled) return;
      settled = true;
      ending = true;
      detach();
      out.end();
      out.once("finish", () => resolve(total));
    };
    const onReqError = (err: Error) => fail(new ClientAbortedError(err.message));
    const onClose = () => {
      if (!req.complete) fail(new ClientAbortedError());
    };

    out.on("drain", () => {
      if (!settled) req.resume();
    });
    out.on("error", (err) => {
      if (!settled) {
        fail(err);
        return;
      }
      // Error while flushing after `end` (e.g. ENOSPC): `finish` never fires, so reject here.
      // Errors after fail() (ERR_STREAM_DESTROYED from pending writes) are expected and ignored:
      // fail() already decided the outcome. The caller removes the partial file either way.
      if (ending) reject(err);
    });
    req.on("data", onData);
    req.on("end", onEnd);
    req.on("error", onReqError);
    req.on("close", onClose);
  });
}

export class ProcessTimeoutError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ProcessTimeoutError";
  }
}

export type ProcessResult = { code: number | null; signal: NodeJS.Signals | null; stdout: string; stderr: string };

/** Run a child process with a hard timeout (SIGKILL). Output is captured, capped at 64 KiB each. */
export function runProcess(cmd: string, args: string[], timeoutMs: number): Promise<ProcessResult> {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { stdio: ["ignore", "pipe", "pipe"] });
    const cap = 64 * 1024;
    let stdout = "";
    let stderr = "";
    let done = false;
    const timer = setTimeout(() => {
      if (done) return;
      done = true;
      child.kill("SIGKILL");
      reject(new ProcessTimeoutError(`${cmd} timed out after ${timeoutMs} ms`));
    }, timeoutMs);
    child.stdout.on("data", (d: Buffer) => {
      if (stdout.length < cap) stdout += d.toString("utf8");
    });
    child.stderr.on("data", (d: Buffer) => {
      if (stderr.length < cap) stderr += d.toString("utf8");
    });
    child.on("error", (err) => {
      clearTimeout(timer);
      if (done) return;
      done = true;
      reject(err);
    });
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      if (done) return;
      done = true;
      resolve({ code, signal, stdout, stderr });
    });
  });
}

/** Bounds how many ffmpeg jobs run at once. */
export class Semaphore {
  private free: number;
  private waiters: (() => void)[] = [];

  constructor(n: number) {
    this.free = n;
  }

  async run<T>(fn: () => Promise<T>): Promise<T> {
    if (this.free > 0) this.free--;
    else await new Promise<void>((r) => this.waiters.push(r));
    try {
      return await fn();
    } finally {
      const next = this.waiters.shift();
      if (next) next();
      else this.free++;
    }
  }
}

const unreadable = (detail: string) =>
  new HttpError(422, "unreadable_media", `the file could not be decoded as an image or video (${detail})`);

/** ffmpeg/ffprobe on untrusted input: a timeout means "we can't read this", not a server fault. */
async function runFf(cmd: string, args: string[], timeoutMs: number): Promise<ProcessResult> {
  try {
    return await runProcess(cmd, args, timeoutMs);
  } catch (err) {
    if (err instanceof ProcessTimeoutError) throw unreadable(err.message);
    throw err;
  }
}

function lastLine(s: string): string {
  const lines = s.trim().split("\n");
  return (lines[lines.length - 1] ?? "").slice(0, 300);
}

/** Fit inside maxLongEdge × maxLongEdge, keep aspect, 8-bit 4:2:0 full-range JPEG. */
function scaleFilter(cfg: MediaConfig): string {
  const m = cfg.maxLongEdge;
  return `scale=w='min(${m},iw)':h='min(${m},ih)':force_original_aspect_ratio=decrease,format=yuvj420p`;
}

async function assertNonEmpty(file: string): Promise<boolean> {
  try {
    return (await stat(file)).size > 0;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return false;
    throw err;
  }
}

type TileGrid = { tiles: { stream: number; x: number; y: number }[]; width: number; height: number; cropX: number; cropY: number; rotation: number };

/**
 * HEIC from an iPhone is a grid of 512×512 HEVC tiles. ffmpeg exposes the grid as a stream group
 * but by default decodes only one tile, so the grid is stitched here with xstack + crop.
 */
async function probeTileGrid(input: string, cfg: MediaConfig): Promise<TileGrid | undefined> {
  const r = await runFf(cfg.ffprobePath, ["-v", "error", "-show_stream_groups", "-of", "json", input], cfg.probeTimeoutMs);
  if (r.code !== 0) return undefined;
  let parsed: { stream_groups?: { type?: string; components?: Record<string, unknown>[]; side_data_list?: { rotation?: number }[] }[] };
  try {
    parsed = JSON.parse(r.stdout);
  } catch {
    return undefined; // no usable group info: decode as a plain image
  }
  const group = parsed.stream_groups?.find((g) => g.type === "Tile Grid");
  const comp = group?.components?.[0] as
    | { coded_width?: number; coded_height?: number; width?: number; height?: number; horizontal_offset?: number; vertical_offset?: number; subcomponents?: { stream_index: number; tile_horizontal_offset: number; tile_vertical_offset: number }[]; side_data_list?: { rotation?: number }[] }
    | undefined;
  if (!comp?.subcomponents?.length || comp.subcomponents.length > 400) return undefined;
  const rotation = comp.side_data_list?.find((s) => typeof s.rotation === "number")?.rotation ?? group?.side_data_list?.find((s) => typeof s.rotation === "number")?.rotation ?? 0;
  return {
    tiles: comp.subcomponents.map((s) => ({ stream: s.stream_index, x: s.tile_horizontal_offset, y: s.tile_vertical_offset })),
    width: comp.width ?? comp.coded_width ?? 0,
    height: comp.height ?? comp.coded_height ?? 0,
    cropX: comp.horizontal_offset ?? 0,
    cropY: comp.vertical_offset ?? 0,
    rotation,
  };
}

function rotationFilter(rotation: number): string {
  // Display-matrix rotation is counter-clockwise; to display, rotate by its negative.
  const theta = (((-Math.round(rotation / 90) * 90) % 360) + 360) % 360;
  if (theta === 90) return "transpose=clock,";
  if (theta === 180) return "hflip,vflip,";
  if (theta === 270) return "transpose=cclock,";
  return "";
}

/** Any supported still (JPEG/PNG/HEIC) → downscaled JPEG at `output`. */
export async function normaliseImage(input: string, output: string, cfg: MediaConfig): Promise<void> {
  const base = ["-hide_banner", "-loglevel", "error", "-nostdin", "-max_pixels", "120000000"];
  const grid = await probeTileGrid(input, cfg);
  let args: string[];
  if (grid && grid.tiles.length > 1 && grid.width > 0 && grid.height > 0) {
    const inputs = grid.tiles.map((t) => `[0:${t.stream}]`).join("");
    const layout = grid.tiles.map((t) => `${t.x}_${t.y}`).join("|");
    const graph = `${inputs}xstack=inputs=${grid.tiles.length}:layout=${layout},crop=${grid.width}:${grid.height}:${grid.cropX}:${grid.cropY},${rotationFilter(grid.rotation)}${scaleFilter(cfg)}[out]`;
    args = [...base, "-i", input, "-filter_complex", graph, "-map", "[out]", "-frames:v", "1", "-q:v", "3", "-y", output];
  } else {
    args = [...base, "-i", input, "-frames:v", "1", "-vf", scaleFilter(cfg), "-q:v", "3", "-y", output];
  }
  const r = await runFf(cfg.ffmpegPath, args, cfg.imageTimeoutMs);
  if (r.code !== 0 || !(await assertNonEmpty(output))) throw unreadable(lastLine(r.stderr) || `exit ${r.code}`);
}

type VideoInfo = { duration: number; hdr: boolean };

async function probeVideo(input: string, cfg: MediaConfig): Promise<VideoInfo> {
  const r = await runFf(
    cfg.ffprobePath,
    ["-v", "error", "-select_streams", "v:0", "-show_entries", "format=duration:stream=color_transfer,codec_type", "-of", "json", input],
    cfg.probeTimeoutMs,
  );
  if (r.code !== 0) throw unreadable(lastLine(r.stderr) || `ffprobe exit ${r.code}`);
  let parsed: { format?: { duration?: string }; streams?: { codec_type?: string; color_transfer?: string }[] };
  try {
    parsed = JSON.parse(r.stdout);
  } catch (err) {
    throw unreadable(`ffprobe output was not JSON: ${(err as Error).message}`);
  }
  const stream = parsed.streams?.find((s) => s.codec_type === "video");
  if (!stream) throw unreadable("no video stream");
  const duration = Number.parseFloat(parsed.format?.duration ?? "");
  const hdr = stream.color_transfer === "arib-std-b67" || stream.color_transfer === "smpte2084";
  return { duration: Number.isFinite(duration) && duration > 0 ? duration : 0, hdr };
}

/** iPhone video is HLG/PQ HDR by default; tone-map so frames look like what the eye saw. */
function hdrToSdr(): string {
  return "zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=pc,";
}

/**
 * Up to `maxVideoFrames` evenly spaced frames → `outputs(i)`. Returns the files actually written
 * (in order). Throws 422 when not a single frame could be extracted.
 */
export async function extractVideoFrames(input: string, outputFor: (i: number) => string, cfg: MediaConfig): Promise<string[]> {
  const info = await probeVideo(input, cfg);
  const count = info.duration > 0 ? cfg.maxVideoFrames : 1;
  const written: string[] = [];
  let lastErr = "";
  for (let i = 0; i < count; i++) {
    const t = info.duration > 0 ? (info.duration * (i + 0.5)) / count : 0;
    const out = outputFor(written.length);
    const vf = `${info.hdr ? hdrToSdr() : ""}${scaleFilter(cfg)}`;
    const args = ["-hide_banner", "-loglevel", "error", "-nostdin", "-ss", t.toFixed(3), "-i", input, "-frames:v", "1", "-vf", vf, "-q:v", "3", "-y", out];
    const r = await runFf(cfg.ffmpegPath, args, cfg.frameTimeoutMs);
    if (r.code === 0 && (await assertNonEmpty(out))) {
      written.push(out);
    } else {
      lastErr = lastLine(r.stderr) || `exit ${r.code}`;
      await unlink(out).catch((err: NodeJS.ErrnoException) => {
        if (err.code !== "ENOENT") throw err;
      });
    }
  }
  if (written.length === 0) throw unreadable(lastErr || "no frames");
  return written;
}
