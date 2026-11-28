import assert from "node:assert/strict";
import { test } from "node:test";
import { clampSetting, sanitizeGuideTick, sanitizePlan, sanitizeRefinement } from "../src/clamp.ts";
import { ModelError } from "../src/errors.ts";
import type { Light } from "../src/types.ts";

const panel: Light = { id: "p1", name: "Big panel", model: "RGB660 PRO", kind: "panel", rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600 };
const cob: Light = { id: "c1", name: "COB", model: "CB60 RGB", kind: "cob", rgb: true, gm: true, cctMinK: 2700, cctMaxK: 6500 };
const bicolor: Light = { id: "b1", name: "Bi-colour", model: "NL-288", kind: "panel", rgb: false, gm: false, cctMinK: 3200, cctMaxK: 5600 };
const lights = [panel, cob, bicolor];

test("cct is clamped into the light's own range", () => {
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 50, cctK: 9000 }, panel).cctK, 5600);
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 50, cctK: 1500 }, cob).cctK, 2700);
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 50, cctK: 4321.6 }, cob).cctK, 4322);
});

test("brightness is clamped to 0..100 and rounded", () => {
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 140, cctK: 4000 }, panel).brightness, 100);
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: -3, cctK: 4000 }, panel).brightness, 0);
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: "loud" }, panel).brightness, 0);
});

test("hsi is refused for a non-RGB light and becomes cct", () => {
  const s = clampSetting({ power: true, mode: "hsi", brightness: 40, hue: 200, saturation: 80 }, bicolor);
  assert.equal(s.mode, "cct");
  assert.equal(s.hue, undefined);
  assert.equal(s.saturation, undefined);
  // A teal-ish request falls back to the coolest CCT the light has.
  assert.equal(s.cctK, 5600);
});

test("hsi is kept for an RGB light, hue/saturation clamped, cct fields dropped", () => {
  const s = clampSetting({ power: true, mode: "hsi", brightness: 40, hue: 400, saturation: 130, cctK: 3200, gm: 10 }, panel);
  assert.deepEqual(s, { lightId: "p1", power: true, mode: "hsi", brightness: 40, hue: 360, saturation: 100 });
});

test("gm is only sent for lights with gm, and clamped", () => {
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 10, cctK: 4000, gm: 20 }, panel).gm, undefined);
  assert.equal(clampSetting({ power: true, mode: "cct", brightness: 10, cctK: 4000, gm: -90 }, cob).gm, -50);
});

test("the lightId always comes from the inventory light", () => {
  assert.equal(clampSetting({ lightId: "spoofed", power: true, mode: "cct", brightness: 10 }, cob).lightId, "c1");
});

test("plan: unknown lightId dropped, duplicate ignored, missing light filled as unused + off", () => {
  const raw = {
    lookTitle: "Moody",
    summary: "s",
    placements: [
      { lightId: "ghost", role: "key", position: "somewhere", modifier: null, map: null, setting: { power: true, mode: "cct", brightness: 80, cctK: 3200 } },
      { lightId: "c1", role: "key", position: "camera-left 45°, 4 ft", modifier: "softbox", map: { x: -3, y: -0.5, aimDeg: -45 }, setting: { lightId: "c1", power: true, mode: "cct", brightness: 70, cctK: 3200, gm: null, hue: null, saturation: null } },
      { lightId: "c1", role: "back", position: "dup", modifier: null, map: null, setting: { power: true, mode: "cct", brightness: 5, cctK: 3200 } },
      { lightId: "p1", role: "background", position: "behind", modifier: "none", map: null, setting: { power: true, mode: "hsi", brightness: 30, hue: 190, saturation: 70 } },
    ],
    steps: ["one", "", 7, "two"],
    camera: { iso: 800, shutterAngle: 180, whiteBalanceK: 4300, tint: null, aperture: "f/2.8", nd: null },
    cameraNote: null,
    alternatives: [{ title: "Bright", description: "d" }, { title: "x" }, { title: "Window", description: "d2" }, { title: "Night", description: "d3" }, { title: "Extra", description: "d4" }],
    warnings: ["mixed colour"],
  };
  const plan = sanitizePlan(raw, lights, "fallback");
  // Setting order: key first (the model listed the background first), unused last.
  assert.deepEqual(plan.placements.map((p) => p.lightId), ["c1", "p1", "b1"]);
  const key = plan.placements[0];
  assert.equal(key.role, "key");
  assert.equal(key.position, "camera-left 45°, 4 ft");
  assert.deepEqual(key.map, { x: -1, y: -0.5, aimDeg: 315 });
  assert.equal(key.setting.cctK, 3200);
  assert.equal(plan.placements[1].modifier, undefined, "\"none\" is not a modifier");
  assert.equal(plan.placements[1].setting.mode, "hsi");
  const filled = plan.placements[2];
  assert.equal(filled.role, "unused");
  assert.equal(filled.setting.power, false);
  assert.equal(filled.setting.brightness, 0);
  assert.deepEqual(plan.steps, ["one", "two"]);
  assert.deepEqual(plan.camera, { iso: 800, shutterAngle: 180, whiteBalanceK: 4300, aperture: "f/2.8" });
  assert.equal("cameraNote" in plan, false, "null optional fields are omitted");
  assert.deepEqual(plan.alternatives.map((a) => a.title), ["Bright", "Window", "Night"]);
  assert.match(plan.id, /^[0-9a-f-]{36}$/);
  assert.ok(!Number.isNaN(Date.parse(plan.createdAt)));
});

test("plan: a placement with role unused is forced off", () => {
  const plan = sanitizePlan({ placements: [{ lightId: "p1", role: "unused", setting: { power: true, mode: "cct", brightness: 90, cctK: 4000 } }] }, [panel], "t");
  assert.equal(plan.placements[0].setting.power, false);
});

test("plan: empty inventory gives an empty placement list and a fallback title", () => {
  const plan = sanitizePlan({ placements: [{ lightId: "p1", role: "key" }] }, [], "Moody interview");
  assert.deepEqual(plan.placements, []);
  assert.equal(plan.lookTitle, "Moody interview");
  assert.deepEqual(plan.steps, []);
  assert.deepEqual(plan.warnings, []);
});

test("plan: a non-object reply is a retryable model error", () => {
  assert.throws(() => sanitizePlan("nope", lights, "t"), (e: unknown) => e instanceof ModelError && e.retryable);
  assert.throws(() => sanitizePlan([1], lights, "t"), ModelError);
});

test("refinement: unknown and unchanged lights dropped, others clamped", () => {
  const current = [
    { lightId: "p1", power: true, mode: "cct" as const, brightness: 40, cctK: 4000 },
    { lightId: "c1", power: true, mode: "cct" as const, brightness: 70, cctK: 3200 },
  ];
  const r = sanitizeRefinement(
    {
      assessment: "Key a touch hot.",
      adjustments: [
        { lightId: "ghost", power: true, mode: "cct", brightness: 10, cctK: 4000 },
        { lightId: "p1", power: true, mode: "cct", brightness: 40, cctK: 4000, gm: null, hue: null, saturation: null },
        { lightId: "c1", power: true, mode: "cct", brightness: 55, cctK: 2000, gm: null, hue: null, saturation: null },
        { lightId: "b1", power: true, mode: "hsi", brightness: 20, hue: 30, saturation: 90 },
      ],
      physical: ["raise the key 6 in"],
      camera: null,
      done: "yes",
    },
    lights,
    current,
  );
  assert.deepEqual(r.adjustments, [
    { lightId: "c1", power: true, mode: "cct", brightness: 55, cctK: 2700 },
    { lightId: "b1", power: true, mode: "cct", brightness: 20, cctK: 3200 },
  ]);
  assert.equal(r.done, false, "only a literal true means done");
  assert.equal("camera" in r, false);
  assert.deepEqual(r.physical, ["raise the key 6 in"]);
});

test("plan: lookFor passes through trimmed and capped; null or unused → absent", () => {
  const long = "x".repeat(900);
  const plan = sanitizePlan(
    {
      placements: [
        { lightId: "c1", role: "key", position: "p", lookFor: "  far cheek lit, triangle under the eye  ", setting: { power: true, mode: "cct", brightness: 50, cctK: 3200 } },
        { lightId: "p1", role: "fill", position: "p", lookFor: long, setting: { power: true, mode: "cct", brightness: 20, cctK: 3200 } },
        { lightId: "b1", role: "back", position: "p", lookFor: null, setting: { power: true, mode: "cct", brightness: 20, cctK: 3200 } },
      ],
    },
    lights,
    "t",
  );
  assert.equal(plan.placements[0].lookFor, "far cheek lit, triangle under the eye");
  assert.equal(plan.placements[1].lookFor?.length, 500);
  assert.ok(plan.placements[1].lookFor?.endsWith("…"));
  assert.equal("lookFor" in plan.placements[2], false);
  const unused = sanitizePlan({ placements: [{ lightId: "p1", role: "unused", lookFor: "should vanish", setting: {} }] }, [panel], "t");
  assert.equal("lookFor" in unused.placements[0], false);
});

test("plan: the model's setting order is kept among used lights; key forced first, unused last", () => {
  const five: Light[] = [
    { ...panel, id: "a" },
    { ...panel, id: "b" },
    { ...panel, id: "c" },
    { ...panel, id: "d" },
    { ...panel, id: "e" },
  ];
  const s = { power: true, mode: "cct", brightness: 30, cctK: 4000 };
  const plan = sanitizePlan(
    {
      placements: [
        { lightId: "d", role: "back", position: "p", setting: s },
        { lightId: "b", role: "unused", position: "p", setting: s },
        { lightId: "a", role: "fill", position: "p", setting: s },
        { lightId: "c", role: "key", position: "p", setting: s },
      ],
    },
    five,
    "t",
  );
  // e was left out by the model → unused, after b (which the model listed).
  assert.deepEqual(plan.placements.map((p) => `${p.lightId}:${p.role}`), ["c:key", "d:back", "a:fill", "b:unused", "e:unused"]);
});

test("guide: position step keeps only the solo'd light; unknown ids dropped; ranges clamped; no-ops dropped", () => {
  const current = [
    { lightId: "c1", power: true, mode: "cct" as const, brightness: 70, cctK: 3200 },
    { lightId: "p1", power: false, mode: "cct" as const, brightness: 0, cctK: 4000 },
  ];
  const raw = {
    status: "move",
    say: "Swing it a foot further camera-left.",
    detail: "Bright cheek is on camera-right.",
    adjustments: [
      { lightId: "ghost", power: true, mode: "cct", brightness: 10, cctK: 4000 },
      { lightId: "p1", power: true, mode: "cct", brightness: 40, cctK: 4000 },
      { lightId: "c1", power: true, mode: "cct", brightness: 150, cctK: 9000, gm: 80, hue: null, saturation: null },
    ],
  };
  const pos = sanitizeGuideTick(raw, lights, current, "c1");
  assert.deepEqual(pos.adjustments, [{ lightId: "c1", power: true, mode: "cct", brightness: 100, cctK: 6500, gm: 50 }]);
  assert.equal(pos.say, "Swing it a foot further camera-left.");
  assert.equal(pos.detail, "Bright cheek is on camera-right.");

  const bal = sanitizeGuideTick(raw, lights, current);
  assert.deepEqual(bal.adjustments.map((a) => a.lightId), ["p1", "c1"], "balance may change any known light");

  const noop = sanitizeGuideTick({ status: "good", say: "Good.", detail: null, adjustments: [{ lightId: "c1", power: true, mode: "cct", brightness: 70, cctK: 3200, gm: null }] }, lights, current, "c1");
  assert.deepEqual(noop.adjustments, [], "a setting equal to the current state is not a change");
  assert.equal("detail" in noop, false);

  const off = sanitizeGuideTick({ status: "move", say: "Too hot.", adjustments: [{ lightId: "c1", power: false, mode: "cct", brightness: 20, cctK: 3200 }] }, lights, current, "c1");
  assert.equal(off.adjustments.length, 1);
  assert.equal(off.adjustments[0].power, true, "position step: the light being placed is never switched off");
  const balOff = sanitizeGuideTick({ status: "move", say: "Kill the fill.", adjustments: [{ lightId: "p1", power: false, mode: "cct", brightness: 20, cctK: 4000 }] }, lights, current);
  assert.equal(balOff.adjustments[0].power, false, "balance may switch a light off");
});

test("guide: say is one line of at most 12 words; empty say gets a default; unknown status is a model error", () => {
  const t = sanitizeGuideTick({ status: "move", say: "Swing the key\n light a little further toward camera-left and then raise it up about one foot, please.", adjustments: [] }, lights, []);
  assert.equal(t.say, "Swing the key light a little further toward camera-left and then raise.");
  assert.equal(t.say.split(" ").length, 12);
  assert.equal(sanitizeGuideTick({ status: "good", say: "  ", adjustments: [] }, lights, []).say, "Good. Hold there.");
  const twoSentences = sanitizeGuideTick({ status: "cant_tell", say: "I can't see him. Sit back in the chair and face the camera, please.", adjustments: [] }, lights, []);
  assert.equal(twoSentences.say, "I can't see him.", "whole sentences that fit are kept rather than cutting the second one");
  const clause = sanitizeGuideTick({ status: "move", say: "Bring the key a foot closer to the lens, feathered toward his far cheek.", adjustments: [] }, lights, []);
  assert.equal(clause.say, "Bring the key a foot closer to the lens.", "a long sentence ends at its last clause break inside the limit");
  assert.throws(() => sanitizeGuideTick({ status: "perfect", say: "x", adjustments: [] }, lights, []), ModelError);
  assert.throws(() => sanitizeGuideTick(null, lights, []), ModelError);
});
