// What the phone measured on a guide frame, turned into facts (docs/api.md, "Measured side").
// Vision models mix up camera-left and camera-right on softly lit faces, so the side the light
// comes from is decided here, from numbers, and never by the model. Pure functions only.
import type { FrameMeasure, GuideTick, Placement, Role } from "./types.ts";

/** The brighter half must be at least this many times the other … */
export const SIDE_RATIO = 1.25;
/** … and at least this bright (mean linear luminance), or the side is unknown. */
export const SIDE_MIN = 0.02;
/** A placement nearer the lens axis than this (|map.x|) has no intended side. */
export const INTENDED_MIN_X = 0.2;
/** A share of clipped face pixels above this is reported to the model. */
export const CLIPPED_FACT = 0.05;
/** Roles whose wrong side is answered without the model. */
export const GUARDED_ROLES: ReadonlySet<Role> = new Set<Role>(["key", "fill"]);

export type Side = "left" | "right";

/** A conclusive comparison of two halves: which one is brighter and by how much (may be Infinity). */
export type Reading<S extends string> = { side: S; ratio: number; source: "light" | "frame" };

export type SideJudgement = {
  /** The lit side, or undefined when the numbers are missing or inconclusive. */
  lit?: Reading<Side>;
  /** The side the placement wants the light on, from map.x. */
  intended?: Side;
  verdict: "wrong_side" | "right_side" | "no_opinion";
};

/** Brighter of two halves when conclusive by the contract's rule, else undefined. */
function compare<S extends string>(a: number | undefined, b: number | undefined, sideA: S, sideB: S, source: "light" | "frame"): Reading<S> | undefined {
  if (a === undefined || b === undefined) return undefined;
  const [hi, lo, side] = a >= b ? [a, b, sideA] : [b, a, sideB];
  if (hi < SIDE_MIN || hi < SIDE_RATIO * lo) return undefined;
  return { side, ratio: lo === 0 ? Infinity : hi / lo, source };
}

/** The light's own contribution (lightLeft/lightRight) when both are present, else the frame's halves. */
export function litSide(m: FrameMeasure | undefined): Reading<Side> | undefined {
  if (m === undefined || !m.face) return undefined;
  if (m.lightLeft !== undefined && m.lightRight !== undefined) return compare(m.lightLeft, m.lightRight, "left", "right", "light");
  return compare(m.left, m.right, "left", "right", "frame");
}

/** Upper vs lower half of the face, by the same rule (a height cue for the model). */
export function litHeight(m: FrameMeasure | undefined): Reading<"top" | "bottom"> | undefined {
  if (m === undefined || !m.face) return undefined;
  if (m.lightTop !== undefined && m.lightBottom !== undefined) return compare(m.lightTop, m.lightBottom, "top", "bottom", "light");
  return compare(m.top, m.bottom, "top", "bottom", "frame");
}

export function intendedSide(placement: Pick<Placement, "map"> | undefined): Side | undefined {
  const x = placement?.map?.x;
  if (x === undefined || !Number.isFinite(x) || Math.abs(x) < INTENDED_MIN_X) return undefined;
  return x < 0 ? "left" : "right";
}

export function judgeSide(m: FrameMeasure | undefined, placement: Pick<Placement, "map"> | undefined): SideJudgement {
  const lit = litSide(m);
  const intended = intendedSide(placement);
  const j: SideJudgement = { verdict: lit === undefined || intended === undefined ? "no_opinion" : lit.side === intended ? "right_side" : "wrong_side" };
  if (lit !== undefined) j.lit = lit;
  if (intended !== undefined) j.intended = intended;
  return j;
}

const cam = (s: Side) => `camera-${s}`;
const CAM_UPPER = (s: Side) => `camera-${s.toUpperCase()}`;
const other = (s: Side): Side => (s === "left" ? "right" : "left");

/** "2.4×", "more than 20×" (or when the other half is black). */
export function ratioWords(ratio: number): string {
  if (!Number.isFinite(ratio) || ratio > 20) return "more than 20×";
  return `${ratio.toFixed(1)}×`;
}

function stops(ratio: number): string {
  if (!Number.isFinite(ratio)) return "the other half is black";
  return `about ${Math.log2(ratio).toFixed(1)} stops`;
}

/**
 * The deterministic answer for a guarded light on the wrong side: one spoken line naming the side
 * to bring it to, varied when history shows a line was just said. No model involved.
 */
export function wrongSideTick(lit: Reading<Side>, intended: Side, history: { say: string }[], feedback?: string): GuideTick {
  const to = cam(intended);
  if (feedback !== undefined && feedback.trim() !== "") {
    // He answered back ("no room on that side"). The measurement still stands and this is still
    // never a `good`, but the line must name the way out instead of repeating itself forever.
    return {
      status: "move",
      say: "Still the wrong side. To keep it there, tap Looks good, next.",
      detail: `Measured on the phone: this light is on ${cam(lit.side)}, and the plan puts it on ${to}. If it has to stay where it is, accept it with "Looks good, next" and the balance step will work with it.`,
      adjustments: [],
    };
  }
  const variants = [
    `Wrong side. Bring it around to ${to}.`,
    `It's on ${cam(lit.side)}. Take it over to ${to}.`,
    `Still the wrong side. Keep going to ${to}.`,
  ];
  const recent = new Set(history.slice(-2).map((h) => h.say.trim().toLowerCase()));
  const say = variants.find((v) => !recent.has(v.toLowerCase())) ?? variants[history.length % variants.length];
  const halves = `${cam(lit.side)} half of the face ${lit.source === "light" ? "" : "is "}${ratioWords(lit.ratio)} brighter than the ${cam(other(lit.side))} half`;
  const measured = lit.source === "light" ? `this light makes the ${halves}` : `the ${halves}`;
  return {
    status: "move",
    say,
    detail: `Measured on the phone: ${measured}, but the plan puts it on ${to}.`,
    adjustments: [],
  };
}

/** The guide steps on which the side rule applies, and the role of the light being placed. */
export type SideRuleContext = { step: "position" | "balance"; role: Role | undefined; judgement: SideJudgement; history: { say: string }[]; feedback?: string };

/**
 * The one place the rule lives: a guarded light (key, fill) measured on the wrong side gets the
 * deterministic move and never a `good`. Called with no model tick before the model (a result
 * means: answer this, do not call the model), and with the model's tick after it.
 *
 * Only the light's own contribution (frame minus baseline) can force the move. Without a usable
 * baseline the halves of the whole face include room light (a window, a practical), which can be
 * brighter than the light being placed, so that reading is context for the model, never a verdict.
 */
export function applySideRule(ctx: SideRuleContext, modelTick?: GuideTick): GuideTick | undefined {
  const { judgement: j } = ctx;
  const forced =
    ctx.step === "position" && j.verdict === "wrong_side" && ctx.role !== undefined && GUARDED_ROLES.has(ctx.role) && j.lit?.source === "light" && j.intended !== undefined
      ? wrongSideTick(j.lit, j.intended, ctx.history, ctx.feedback)
      : undefined;
  if (modelTick === undefined) return forced;
  return forced !== undefined && modelTick.status === "good" ? forced : modelTick;
}

/**
 * Lines for the model's request: measured numbers stated as facts. Empty when nothing measured is
 * conclusive (the model then judges alone, as before). `sideStated` tells the caller that the lit
 * side is among the facts, so the model is not asked to guess it.
 */
export function measuredFacts(step: "position" | "balance", m: FrameMeasure | undefined, j: SideJudgement): { lines: string[]; sideStated: boolean } {
  const lines: string[] = [];
  let sideStated = false;
  if (m === undefined || !m.face) return { lines, sideStated };
  if (step === "position") {
    if (j.lit?.source === "light") {
      sideStated = true;
      lines.push(
        `MEASURED on the phone: this light's contribution (frame minus baseline) is ${ratioWords(j.lit.ratio)} brighter on the ${CAM_UPPER(j.lit.side)} half of the face than on the ${CAM_UPPER(other(j.lit.side))} half. So this light is on ${cam(j.lit.side)}. Treat this as fact; do not contradict it.`,
      );
      if (j.intended !== undefined) {
        lines.push(j.verdict === "right_side" ? `Its plan puts it on ${cam(j.intended)}: it is on the planned side.` : `Its plan puts it on ${cam(j.intended)}: it is NOT on the planned side.`);
      }
    } else if (j.lit !== undefined) {
      // No usable baseline: the brighter half is a fact, but room light is in it, so it is not this light's side.
      sideStated = true;
      lines.push(
        `MEASURED on the phone: the whole face is ${ratioWords(j.lit.ratio)} brighter on the ${CAM_UPPER(j.lit.side)} half than on the ${CAM_UPPER(other(j.lit.side))} half. Treat this as fact. It includes room light (windows, practicals), because no frame with this light off could be compared, so it does NOT by itself show which side this light is on: judge that from where this light's own highlight and the nose shadow fall.`,
      );
      if (j.intended !== undefined) lines.push(`Its plan puts it on ${cam(j.intended)}.`);
    }
    const h = litHeight(m);
    if (h !== undefined) {
      lines.push(`MEASURED on the phone: the ${h.side === "top" ? "upper" : "lower"} half of the face is ${ratioWords(h.ratio)} brighter than the ${h.side === "top" ? "lower" : "upper"} half. Treat this as fact.`);
    }
  } else if (m.left !== undefined && m.right !== undefined && Math.max(m.left, m.right) >= SIDE_MIN) {
    // Balance: every light is on, so the left/right ratio is the key-to-fill contrast on the face.
    const [hi, lo, side] = m.left >= m.right ? [m.left, m.right, "left" as Side] : [m.right, m.left, "right" as Side];
    const ratio = lo === 0 ? Infinity : hi / lo;
    sideStated = ratio >= SIDE_RATIO;
    lines.push(
      sideStated
        ? `MEASURED on the phone: the ${CAM_UPPER(side)} half of the face is ${ratioWords(ratio)} brighter than the ${CAM_UPPER(other(side))} half (${stops(ratio)}). That is the key-to-fill contrast on the face now. Treat this as fact; do not contradict it.`
        : `MEASURED on the phone: the two halves of the face are within ${ratioWords(ratio)} of each other (${stops(ratio)}): the face is nearly evenly lit. That is the key-to-fill contrast on the face now. Treat this as fact.`,
    );
  }
  if (m.clipped !== undefined && m.clipped > CLIPPED_FACT) {
    const why = step === "position" ? "this light is too hot or too close" : "a light on the face is too hot";
    lines.push(`MEASURED on the phone: ${Math.round(m.clipped * 100)}% of the face is clipped (at or above 98% signal): ${why}. Treat this as fact.`);
  }
  return { lines, sideStated };
}
