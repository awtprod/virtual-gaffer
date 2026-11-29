// Request-body validation at the HTTP boundary. Everything is checked for type, range and
// length; unknown fields are ignored (contract), absent optional fields stay absent.
import { HttpError, badRequest } from "./errors.ts";
import { GUIDE_STATUSES } from "./types.ts";
import type { CameraSettings, FrameMeasure, GuideStatus, GuideStep, Light, LightKind, LightSetting } from "./types.ts";

export const LIMITS = {
  maxLights: 24,
  idLength: 128,
  nameLength: 200,
  modelLength: 120,
  lookLength: 2000,
  notesLength: 4000,
  feedbackLength: 2000,
  historySayLength: 300,
  cctMinK: 1000,
  cctMaxK: 20000,
};

type Obj = Record<string, unknown>;

const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

function requireObject(v: unknown, path: string): Obj {
  if (!isObj(v)) throw badRequest(`${path} must be a JSON object`);
  return v;
}

/** Optional string: absent/null → undefined; trimmed; empty after trim → undefined. */
function optString(o: Obj, key: string, max: number, path: string): string | undefined {
  const v = o[key];
  if (v === undefined || v === null) return undefined;
  if (typeof v !== "string") throw badRequest(`${path}.${key} must be a string`);
  const t = v.trim();
  if (t.length > max) throw badRequest(`${path}.${key} is longer than ${max} characters`);
  return t === "" ? undefined : t;
}

function reqString(o: Obj, key: string, max: number, path: string, allowEmpty = false): string {
  const v = o[key];
  if (typeof v !== "string") throw badRequest(`${path}.${key} is required and must be a string`);
  const t = v.trim();
  if (!allowEmpty && t === "") throw badRequest(`${path}.${key} must not be empty`);
  if (t.length > max) throw badRequest(`${path}.${key} is longer than ${max} characters`);
  return t;
}

function reqBool(o: Obj, key: string, path: string): boolean {
  const v = o[key];
  if (typeof v !== "boolean") throw badRequest(`${path}.${key} is required and must be a boolean`);
  return v;
}

function reqNumber(o: Obj, key: string, min: number, max: number, path: string, integer: boolean): number {
  const v = o[key];
  if (typeof v !== "number" || !Number.isFinite(v)) throw badRequest(`${path}.${key} is required and must be a number`);
  return checkNumber(v, key, min, max, path, integer);
}

function optNumber(o: Obj, key: string, min: number, max: number, path: string, integer: boolean): number | undefined {
  const v = o[key];
  if (v === undefined || v === null) return undefined;
  if (typeof v !== "number" || !Number.isFinite(v)) throw badRequest(`${path}.${key} must be a number`);
  return checkNumber(v, key, min, max, path, integer);
}

function checkNumber(v: number, key: string, min: number, max: number, path: string, integer: boolean): number {
  if (integer && !Number.isInteger(v)) throw badRequest(`${path}.${key} must be an integer`);
  if (v < min || v > max) throw badRequest(`${path}.${key} must be between ${min} and ${max}`);
  return v;
}

function oneOf<T extends string>(o: Obj, key: string, allowed: readonly T[], path: string): T {
  const v = o[key];
  if (typeof v !== "string" || !(allowed as readonly string[]).includes(v)) {
    throw badRequest(`${path}.${key} must be one of ${allowed.join(", ")}`);
  }
  return v as T;
}

const KINDS: readonly LightKind[] = ["panel", "cob", "tube", "other"];

export function parseLight(v: unknown, path: string): Light {
  const o = requireObject(v, path);
  const light: Light = {
    id: reqString(o, "id", LIMITS.idLength, path),
    name: reqString(o, "name", LIMITS.nameLength, path),
    model: reqString(o, "model", LIMITS.modelLength, path, true),
    kind: oneOf(o, "kind", KINDS, path),
    rgb: reqBool(o, "rgb", path),
    gm: reqBool(o, "gm", path),
    cctMinK: reqNumber(o, "cctMinK", LIMITS.cctMinK, LIMITS.cctMaxK, path, true),
    cctMaxK: reqNumber(o, "cctMaxK", LIMITS.cctMinK, LIMITS.cctMaxK, path, true),
  };
  if (light.cctMinK > light.cctMaxK) throw badRequest(`${path}.cctMinK must not exceed cctMaxK`);
  return light;
}

export function parseLights(v: unknown, path: string): Light[] {
  if (!Array.isArray(v)) throw badRequest(`${path} is required and must be an array`);
  if (v.length > LIMITS.maxLights) throw badRequest(`${path} has more than ${LIMITS.maxLights} lights`);
  const lights = v.map((item, i) => parseLight(item, `${path}[${i}]`));
  const seen = new Set<string>();
  for (const l of lights) {
    if (seen.has(l.id)) throw badRequest(`${path} contains the light id ${JSON.stringify(l.id)} twice`);
    seen.add(l.id);
  }
  return lights;
}

export function parseLightSetting(v: unknown, path: string): LightSetting {
  const o = requireObject(v, path);
  const s: LightSetting = {
    lightId: reqString(o, "lightId", LIMITS.idLength, path),
    power: reqBool(o, "power", path),
    mode: oneOf(o, "mode", ["cct", "hsi"] as const, path),
    brightness: reqNumber(o, "brightness", 0, 100, path, false),
  };
  const cctK = optNumber(o, "cctK", LIMITS.cctMinK, LIMITS.cctMaxK, path, true);
  const gm = optNumber(o, "gm", -50, 50, path, true);
  const hue = optNumber(o, "hue", 0, 360, path, false);
  const saturation = optNumber(o, "saturation", 0, 100, path, false);
  if (cctK !== undefined) s.cctK = cctK;
  if (gm !== undefined) s.gm = gm;
  if (hue !== undefined) s.hue = hue;
  if (saturation !== undefined) s.saturation = saturation;
  return s;
}

export function parseCamera(v: unknown, path: string): CameraSettings | undefined {
  if (v === undefined || v === null) return undefined;
  const o = requireObject(v, path);
  const c: CameraSettings = {};
  const iso = optNumber(o, "iso", 1, 1_000_000, path, true);
  const shutterAngle = optNumber(o, "shutterAngle", 1, 360, path, false);
  const whiteBalanceK = optNumber(o, "whiteBalanceK", LIMITS.cctMinK, LIMITS.cctMaxK, path, true);
  const tint = optNumber(o, "tint", -200, 200, path, true);
  const aperture = optString(o, "aperture", 20, path);
  const nd = optString(o, "nd", 40, path);
  if (iso !== undefined) c.iso = iso;
  if (shutterAngle !== undefined) c.shutterAngle = shutterAngle;
  if (whiteBalanceK !== undefined) c.whiteBalanceK = whiteBalanceK;
  if (tint !== undefined) c.tint = tint;
  if (aperture !== undefined) c.aperture = aperture;
  if (nd !== undefined) c.nd = nd;
  return Object.keys(c).length > 0 ? c : undefined;
}

export type CreateSessionRequest = { name?: string; look?: string; lights: Light[] };

export function parseCreateSession(body: unknown): CreateSessionRequest {
  const o = requireObject(body, "body");
  const req: CreateSessionRequest = { lights: parseLights(o.lights, "lights") };
  const name = optString(o, "name", LIMITS.nameLength, "body");
  const look = optString(o, "look", LIMITS.lookLength, "body");
  if (name !== undefined) req.name = name;
  if (look !== undefined) req.look = look;
  return req;
}

export type PlanRequest = { look?: string; lights: Light[]; notes?: string; /** The scout media to plan from (default: all of them). */ mediaIds?: string[] };

export function parsePlanRequest(body: unknown, maxMedia: number): PlanRequest {
  const o = requireObject(body, "body");
  const req: PlanRequest = { lights: parseLights(o.lights, "lights") };
  const look = optString(o, "look", LIMITS.lookLength, "body");
  const notes = optString(o, "notes", LIMITS.notesLength, "body");
  if (look !== undefined) req.look = look;
  if (notes !== undefined) req.notes = notes;
  if (o.mediaIds !== undefined && o.mediaIds !== null) req.mediaIds = parseIdList(o.mediaIds, "mediaIds", maxMedia);
  return req;
}

/** A list of distinct, non-empty ids, at most `max` long. */
function parseIdList(v: unknown, path: string, max: number): string[] {
  if (!Array.isArray(v)) throw badRequest(`${path} must be an array of strings`);
  if (v.length > max) throw badRequest(`${path} has more than ${max} entries`);
  const ids = v.map((id, i) => {
    if (typeof id !== "string" || id.trim() === "") throw badRequest(`${path}[${i}] must be a non-empty string`);
    if (id.length > LIMITS.idLength) throw badRequest(`${path}[${i}] is longer than ${LIMITS.idLength} characters`);
    return id.trim();
  });
  if (new Set(ids).size !== ids.length) throw badRequest(`${path} lists the same id twice`);
  return ids;
}

export type PlanSettingsRequest = { planId: string; settings: LightSetting[] };

/** PUT plan/settings: the settings the user adopted for the current plan (docs/api.md). */
export function parsePlanSettingsRequest(body: unknown): PlanSettingsRequest {
  const o = requireObject(body, "body");
  const planId = reqString(o, "planId", LIMITS.idLength, "body");
  if (!Array.isArray(o.settings)) throw badRequest("settings is required and must be an array");
  return { planId, settings: parseLightStates(o.settings, "settings") };
}

function parseLightStates(v: unknown, path = "lightStates"): LightSetting[] {
  if (!Array.isArray(v)) throw badRequest(`${path} is required and must be an array`);
  if (v.length > LIMITS.maxLights) throw badRequest(`${path} has more than ${LIMITS.maxLights} entries`);
  const lightStates = v.map((s, i) => parseLightSetting(s, `${path}[${i}]`));
  const seen = new Set<string>();
  for (const s of lightStates) {
    if (seen.has(s.lightId)) throw badRequest(`${path} contains the light id ${JSON.stringify(s.lightId)} twice`);
    seen.add(s.lightId);
  }
  return lightStates;
}

export type RefineRequest = {
  frameMediaId: string;
  lightStates: LightSetting[];
  camera?: CameraSettings;
  feedback?: string;
};

export function parseRefineRequest(body: unknown): RefineRequest {
  const o = requireObject(body, "body");
  const frameMediaId = reqString(o, "frameMediaId", LIMITS.idLength, "body");
  const req: RefineRequest = { frameMediaId, lightStates: parseLightStates(o.lightStates) };
  const camera = parseCamera(o.camera, "camera");
  const feedback = optString(o, "feedback", LIMITS.feedbackLength, "body");
  if (camera !== undefined) req.camera = camera;
  if (feedback !== undefined) req.feedback = feedback;
  return req;
}

export type GuideLimits = { frameBytes: number; longEdge: number; history: number };

export type GuideRequest = {
  step: GuideStep;
  lightId?: string;
  frame: Buffer;
  baseline?: Buffer;
  lightStates: LightSetting[];
  history: { status: GuideStatus; say: string }[];
  feedback?: string;
  /** Only when the phone found a face: `face: false` is the same as no measurement. */
  measured?: FrameMeasure;
};

const MEASURE_NUMBERS = ["left", "right", "top", "bottom", "lightLeft", "lightRight", "lightTop", "lightBottom", "clipped"] as const;
/** Rounding slack for a face box that ends exactly on the frame edge. */
const BOX_EPSILON = 1e-6;

/** `measured` (FrameMeasure): every number finite and in 0..1, the face box inside the frame. */
export function parseFrameMeasure(v: unknown, path: string): FrameMeasure {
  const o = requireObject(v, path);
  const m: FrameMeasure = { face: reqBool(o, "face", path) };
  for (const key of MEASURE_NUMBERS) {
    const n = optNumber(o, key, 0, 1, path, false);
    if (n !== undefined) m[key] = n;
  }
  if (o.faceBox !== undefined && o.faceBox !== null) {
    const bp = `${path}.faceBox`;
    const b = requireObject(o.faceBox, bp);
    const box = { x: reqNumber(b, "x", 0, 1, bp, false), y: reqNumber(b, "y", 0, 1, bp, false), w: reqNumber(b, "w", 0, 1, bp, false), h: reqNumber(b, "h", 0, 1, bp, false) };
    if (box.w === 0 || box.h === 0) throw badRequest(`${bp} must have a non-zero width and height`);
    if (box.x + box.w > 1 + BOX_EPSILON || box.y + box.h > 1 + BOX_EPSILON) throw badRequest(`${bp} must lie inside the frame (x + w and y + h at most 1)`);
    m.faceBox = box;
  }
  return m;
}

const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;

/**
 * A base64 JPEG from the body. The decoded size is computed from the string length before
 * anything is decoded, so an oversized frame is refused without allocating it (413); the body
 * cap on the route bounds the string itself. Not base64 or not a JPEG → 400; larger than
 * `longEdge` on its long edge → 413 (the contract's frame limits).
 */
export function decodeJpegBase64(v: unknown, key: string, limits: GuideLimits): Buffer {
  if (typeof v !== "string" || v === "") throw badRequest(`${key} is required and must be a base64 JPEG`);
  const tooLarge = () => new HttpError(413, "too_large", `${key} is larger than ${limits.frameBytes} bytes`);
  if (v.length > Math.ceil(limits.frameBytes / 3) * 4) throw tooLarge();
  if (v.length % 4 !== 0 || !BASE64_RE.test(v)) throw badRequest(`${key} is not valid base64`);
  const padding = v.endsWith("==") ? 2 : v.endsWith("=") ? 1 : 0;
  if ((v.length / 4) * 3 - padding > limits.frameBytes) throw tooLarge();
  const buf = Buffer.from(v, "base64");
  const size = jpegSize(buf);
  if (size === undefined) throw badRequest(`${key} is not a JPEG`);
  if (Math.max(size.w, size.h) > limits.longEdge) {
    throw new HttpError(413, "too_large", `${key} is ${size.w}x${size.h}; the long edge must be ${limits.longEdge} px or less`);
  }
  return buf;
}

/** Width and height from a JPEG's SOF segment, or undefined when the bytes are not a readable JPEG. */
export function jpegSize(buf: Buffer): { w: number; h: number } | undefined {
  if (buf.length < 4 || buf[0] !== 0xff || buf[1] !== 0xd8) return undefined;
  let i = 2;
  while (i + 4 <= buf.length) {
    if (buf[i] !== 0xff) return undefined;
    const marker = buf[i + 1];
    if (marker === 0xff) {
      i++; // fill byte
      continue;
    }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      i += 2; // standalone marker, no length
      continue;
    }
    if (marker === 0xd9 || marker === 0xda) return undefined; // end of image / scan before any frame header
    const len = buf.readUInt16BE(i + 2);
    if (len < 2 || i + 2 + len > buf.length) return undefined;
    const isSof = marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc;
    if (isSof) {
      if (len < 7) return undefined;
      const h = buf.readUInt16BE(i + 5);
      const w = buf.readUInt16BE(i + 7);
      return w > 0 && h > 0 ? { w, h } : undefined;
    }
    i += 2 + len;
  }
  return undefined;
}

export function parseGuideRequest(body: unknown, limits: GuideLimits): GuideRequest {
  const o = requireObject(body, "body");
  const step = oneOf(o, "step", ["position", "balance"] as const, "body");
  const lightId = optString(o, "lightId", LIMITS.idLength, "body");
  if (step === "position" && lightId === undefined) throw badRequest("lightId is required for step position");
  const lightStates = parseLightStates(o.lightStates);
  let history: GuideRequest["history"] = [];
  if (o.history !== undefined && o.history !== null) {
    if (!Array.isArray(o.history)) throw badRequest("history must be an array");
    if (o.history.length > limits.history) throw badRequest(`history has more than ${limits.history} entries`);
    history = o.history.map((h, i) => {
      const item = requireObject(h, `history[${i}]`);
      return { status: oneOf(item, "status", GUIDE_STATUSES, `history[${i}]`), say: reqString(item, "say", LIMITS.historySayLength, `history[${i}]`, true) };
    });
  }
  const feedback = optString(o, "feedback", LIMITS.feedbackLength, "body");
  const frame = decodeJpegBase64(o.frameJpegBase64, "frameJpegBase64", limits);
  const req: GuideRequest = { step, frame, lightStates, history };
  if (o.baselineJpegBase64 !== undefined && o.baselineJpegBase64 !== null) {
    req.baseline = decodeJpegBase64(o.baselineJpegBase64, "baselineJpegBase64", limits);
  }
  if (o.measured !== undefined && o.measured !== null) {
    const measured = parseFrameMeasure(o.measured, "measured");
    if (measured.face) req.measured = measured;
  }
  if (step === "position") req.lightId = lightId;
  if (feedback !== undefined) req.feedback = feedback;
  return req;
}
