// Turns whatever the model returned into contract-valid Plan / Refinement objects.
// Nothing about the model's JSON shape is trusted: every field is type-checked, bounded and
// clamped to the specific light's limits (contract, last rule).
import { randomUUID } from "node:crypto";
import { ModelError } from "./errors.ts";
import { GUIDE_STATUSES, ROLES } from "./types.ts";
import type { CameraSettings, GuideStatus, GuideTick, Light, LightSetting, Placement, Plan, Refinement, Role } from "./types.ts";

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const finite = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v);
const clampNum = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));

function text(v: unknown, max: number): string | undefined {
  if (typeof v !== "string") return undefined;
  const t = v.trim();
  if (t === "") return undefined;
  return t.length > max ? `${t.slice(0, max - 1).trimEnd()}…` : t;
}

function textList(v: unknown, maxItems: number, maxLen: number): string[] {
  if (!Array.isArray(v)) return [];
  const out: string[] = [];
  for (const item of v) {
    const t = text(item, maxLen);
    if (t !== undefined) out.push(t);
    if (out.length >= maxItems) break;
  }
  return out;
}

/** A colour temperature that roughly matches a hue, used when an RGB-only request hits a CCT-only light. */
function cctForHue(hue: number | undefined, light: Light): number {
  const mid = Math.round((light.cctMinK + light.cctMaxK) / 2);
  if (hue === undefined) return mid;
  const h = ((hue % 360) + 360) % 360;
  if (h <= 60 || h >= 330) return light.cctMinK; // reds, oranges, ambers → warmest available
  if (h >= 170 && h <= 260) return light.cctMaxK; // cyans, blues → coolest available
  return mid;
}

/** Clamp one setting to the light's own limits. Returns a complete, contract-valid setting. */
export function clampSetting(raw: unknown, light: Light): LightSetting {
  const o = isObj(raw) ? raw : {};
  const brightness = finite(o.brightness) ? Math.round(clampNum(o.brightness, 0, 100)) : 0;
  const power = typeof o.power === "boolean" ? o.power : false;
  const hue = finite(o.hue) ? Math.round(clampNum(o.hue, 0, 360)) : undefined;
  const saturation = finite(o.saturation) ? Math.round(clampNum(o.saturation, 0, 100)) : undefined;

  if (o.mode === "hsi" && light.rgb && hue !== undefined && saturation !== undefined) {
    return { lightId: light.id, power, mode: "hsi", brightness, hue, saturation };
  }

  // CCT, either asked for, or the fallback when HSI is not possible on this light / incomplete.
  const askedCct = finite(o.cctK) ? o.cctK : o.mode === "hsi" ? cctForHue(hue, light) : undefined;
  const setting: LightSetting = { lightId: light.id, power, mode: "cct", brightness };
  setting.cctK = Math.round(clampNum(askedCct ?? (light.cctMinK + light.cctMaxK) / 2, light.cctMinK, light.cctMaxK));
  if (light.gm && finite(o.gm)) setting.gm = Math.round(clampNum(o.gm, -50, 50));
  return setting;
}

/** The setting for a light the plan does not use. */
export function offSetting(light: Light): LightSetting {
  return clampSetting({ power: false, mode: "cct", brightness: 0, cctK: 5600 }, light);
}

export function sanitizeCamera(raw: unknown): CameraSettings | undefined {
  if (!isObj(raw)) return undefined;
  const c: CameraSettings = {};
  if (finite(raw.iso)) c.iso = Math.round(clampNum(raw.iso, 25, 409_600));
  if (finite(raw.shutterAngle)) c.shutterAngle = Math.round(clampNum(raw.shutterAngle, 1, 360) * 10) / 10;
  if (finite(raw.whiteBalanceK)) c.whiteBalanceK = Math.round(clampNum(raw.whiteBalanceK, 2000, 11_000));
  if (finite(raw.tint)) c.tint = Math.round(clampNum(raw.tint, -100, 100));
  const aperture = text(raw.aperture, 20);
  const nd = text(raw.nd, 40);
  if (aperture !== undefined) c.aperture = aperture;
  if (nd !== undefined) c.nd = nd;
  return Object.keys(c).length > 0 ? c : undefined;
}

function sanitizeMap(raw: unknown): Placement["map"] {
  if (!isObj(raw) || !finite(raw.x) || !finite(raw.y) || !finite(raw.aimDeg)) return undefined;
  const round = (n: number) => Math.round(n * 100) / 100;
  const aim = ((raw.aimDeg % 360) + 360) % 360;
  return { x: round(clampNum(raw.x, -1, 1)), y: round(clampNum(raw.y, -1, 1)), aimDeg: Math.round(aim) % 360 };
}

function unusedPlacement(light: Light): Placement {
  return {
    lightId: light.id,
    role: "unused",
    position: "Not needed for this look. Leave it off and out of the way.",
    setting: offSetting(light),
  };
}

function sanitizePlacement(raw: Obj, light: Light): Placement {
  const role: Role = (ROLES as readonly string[]).includes(raw.role as string) ? (raw.role as Role) : "accent";
  if (role === "unused") return unusedPlacement(light);
  const placement: Placement = {
    lightId: light.id,
    role,
    position: text(raw.position, 700) ?? "Position not given; place it as described in the steps.",
    setting: clampSetting(raw.setting, light),
  };
  const modifier = text(raw.modifier, 200);
  if (modifier !== undefined && !/^(none|n\/a|-)$/i.test(modifier)) placement.modifier = modifier;
  const lookFor = text(raw.lookFor, 500);
  if (lookFor !== undefined) placement.lookFor = lookFor;
  const map = sanitizeMap(raw.map);
  if (map !== undefined) placement.map = map;
  return placement;
}

/** Rank for the setting order: key first, then the lights judged against it, unused last. */
const orderRank = (p: Placement) => (p.role === "key" ? 0 : p.role === "unused" ? 2 : 1);

/**
 * Exactly one placement per light, in the order the model gave (the order to set them);
 * unknown ids dropped, first mention wins, lights the model left out appended as unused.
 * A stable sort then guarantees key first and unused last whatever the model did.
 */
export function sanitizePlacements(raw: unknown, lights: Light[]): Placement[] {
  const byId = new Map<string, Placement>();
  const items = Array.isArray(raw) ? raw : [];
  for (const item of items) {
    if (!isObj(item) || typeof item.lightId !== "string") continue;
    const light = lights.find((l) => l.id === item.lightId);
    if (light === undefined || byId.has(light.id)) continue;
    byId.set(light.id, sanitizePlacement(item, light));
  }
  for (const l of lights) if (!byId.has(l.id)) byId.set(l.id, unusedPlacement(l));
  return [...byId.values()].sort((a, b) => orderRank(a) - orderRank(b));
}

export function sanitizePlan(raw: unknown, lights: Light[], fallbackTitle: string, now = new Date()): Plan {
  if (!isObj(raw)) throw new ModelError("model returned no plan object", true);
  const plan: Plan = {
    id: randomUUID(),
    createdAt: now.toISOString(),
    lookTitle: text(raw.lookTitle, 120) ?? fallbackTitle,
    summary: text(raw.summary, 3000) ?? "",
    placements: sanitizePlacements(raw.placements, lights),
    steps: textList(raw.steps, 30, 700),
    alternatives: [],
    warnings: textList(raw.warnings, 12, 700),
  };
  const camera = sanitizeCamera(raw.camera);
  if (camera !== undefined) plan.camera = camera;
  const cameraNote = text(raw.cameraNote, 700);
  if (cameraNote !== undefined) plan.cameraNote = cameraNote;
  if (Array.isArray(raw.alternatives)) {
    for (const alt of raw.alternatives) {
      if (!isObj(alt)) continue;
      const title = text(alt.title, 120);
      const description = text(alt.description, 1000);
      if (title !== undefined && description !== undefined) plan.alternatives.push({ title, description });
      if (plan.alternatives.length >= 3) break;
    }
  }
  return plan;
}

function sameSetting(a: LightSetting, b: LightSetting): boolean {
  return (
    a.power === b.power &&
    a.mode === b.mode &&
    a.brightness === b.brightness &&
    a.cctK === b.cctK &&
    (a.gm ?? 0) === (b.gm ?? 0) &&
    a.hue === b.hue &&
    a.saturation === b.saturation
  );
}

/**
 * Adjustments: unknown lights (and lights outside `allowed`, when given) dropped, one per light,
 * clamped, and dropped when identical to the light's current state ("only lights that should change").
 */
export function sanitizeAdjustments(raw: unknown, lights: Light[], current: LightSetting[], allowed?: ReadonlySet<string>): LightSetting[] {
  const adjustments: LightSetting[] = [];
  const seen = new Set<string>();
  for (const item of Array.isArray(raw) ? raw : []) {
    if (!isObj(item) || typeof item.lightId !== "string") continue;
    const light = lights.find((l) => l.id === item.lightId);
    if (light === undefined || seen.has(light.id) || (allowed !== undefined && !allowed.has(light.id))) continue;
    seen.add(light.id);
    const setting = clampSetting(item, light);
    const cur = current.find((s) => s.lightId === light.id);
    if (cur !== undefined && sameSetting(clampSetting(cur, light), setting)) continue;
    adjustments.push(setting);
  }
  return adjustments;
}

export function sanitizeRefinement(raw: unknown, lights: Light[], current: LightSetting[], now = new Date()): Refinement {
  if (!isObj(raw)) throw new ModelError("model returned no refinement object", true);
  const refinement: Refinement = {
    id: randomUUID(),
    createdAt: now.toISOString(),
    assessment: text(raw.assessment, 3000) ?? "",
    adjustments: sanitizeAdjustments(raw.adjustments, lights, current),
    physical: textList(raw.physical, 20, 700),
    done: raw.done === true,
  };
  const camera = sanitizeCamera(raw.camera);
  if (camera !== undefined) refinement.camera = camera;
  return refinement;
}

export const SAY_MAX_WORDS = 12;

const DEFAULT_SAY: Record<GuideStatus, string> = {
  move: "Adjust the light and hold for a moment.",
  good: "Good. Hold there.",
  cant_tell: "I can't see the subject clearly. Hold still.",
};

/** Spoken line: one line, at most SAY_MAX_WORDS words (cut at a word, closed with a period). */
function spoken(v: unknown, status: GuideStatus): string {
  const t = text(typeof v === "string" ? v.replace(/\s+/g, " ") : v, 200);
  if (t === undefined) return DEFAULT_SAY[status];
  const words = t.split(" ");
  if (words.length <= SAY_MAX_WORDS) return t;
  // Too long: keep the whole sentences that fit; cut mid-sentence only when the first one is too long.
  let kept = "";
  for (const sentence of t.match(/[^.!?]+[.!?]+/g) ?? []) {
    const next = `${kept} ${sentence.trim()}`.trim();
    if (next.split(" ").length > SAY_MAX_WORDS) break;
    kept = next;
  }
  if (kept !== "") return kept;
  // Otherwise end at the last clause break (comma, semicolon, dash) inside the limit, so the
  // spoken line stays a complete instruction; a bare word cut is the last resort.
  const head = words.slice(0, SAY_MAX_WORDS);
  for (let i = head.length - 1; i >= 3; i--) {
    if (/[,;:—–]$/.test(head[i]) || head[i + 1] === "-" || head[i + 1] === "—") return `${head.slice(0, i + 1).join(" ").replace(/[\s,;:—–-]+$/, "")}.`;
  }
  return `${head.join(" ").replace(/[\s,;:.!?—–-]+$/, "")}.`;
}

/**
 * A guide tick. `onlyLightId` (position step) restricts adjustments to the solo'd light.
 * `adjustments` are complete, clamped settings for lights that change.
 */
export function sanitizeGuideTick(raw: unknown, lights: Light[], current: LightSetting[], onlyLightId?: string): GuideTick {
  if (!isObj(raw)) throw new ModelError("model returned no guide object", false);
  if (!(GUIDE_STATUSES as readonly string[]).includes(raw.status as string)) {
    throw new ModelError(`model returned an unknown guide status ${JSON.stringify(raw.status)}`, false);
  }
  const status = raw.status as GuideStatus;
  const tick: GuideTick = {
    status,
    say: spoken(raw.say, status),
    adjustments: sanitizeAdjustments(raw.adjustments, lights, current, onlyLightId === undefined ? undefined : new Set([onlyLightId])),
  };
  // Position step: the light being placed must stay on. A model that "dims" it with power off
  // would leave it dark for the rest of the step and for the balance that follows.
  if (onlyLightId !== undefined) for (const a of tick.adjustments) a.power = true;
  const detail = text(raw.detail, 400);
  if (detail !== undefined) tick.detail = detail;
  return tick;
}
