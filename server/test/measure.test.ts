import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { after, before, describe, test } from "node:test";
import { applySideRule, intendedSide, judgeSide, litHeight, litSide, measuredFacts, wrongSideTick } from "../src/measure.ts";
import type { SideJudgement } from "../src/measure.ts";
import type { ModelRequest } from "../src/llm.ts";
import { runProcess } from "../src/media.ts";
import { GUIDE_SCHEMA, GUIDE_SCHEMA_MEASURED } from "../src/schemas.ts";
import type { FrameMeasure, GuideTick } from "../src/types.ts";
import { LIGHTS, json, ownerHeaders, startServer } from "./helpers.ts";
import type { TestServer } from "./helpers.ts";

const [PANEL_A, PANEL_B, COB] = LIGHTS;
const face = (over: Partial<FrameMeasure>): FrameMeasure => ({ face: true, ...over });
const LEFT_KEY = { map: { x: -0.7, y: -0.7, aimDeg: 45 } };
const RIGHT_KEY = { map: { x: 0.6, y: -0.6, aimDeg: 315 } };

describe("measure: lit side", () => {
  test("ratio 1.25 is conclusive, 1.24 is not (both directions)", () => {
    assert.deepEqual(litSide(face({ left: 0.5, right: 0.4 })), { side: "left", ratio: 1.25, source: "frame" });
    assert.equal(litSide(face({ left: 0.496, right: 0.4 })), undefined);
    assert.deepEqual(litSide(face({ left: 0.4, right: 0.5 })), { side: "right", ratio: 1.25, source: "frame" });
    assert.equal(litSide(face({ left: 0.4, right: 0.496 })), undefined);
  });

  test("the brighter half must be at least 0.02: 0.02 counts, 0.019 does not", () => {
    assert.equal(litSide(face({ left: 0.02, right: 0.005 }))?.side, "left");
    assert.equal(litSide(face({ left: 0.019, right: 0.005 })), undefined);
    assert.equal(litSide(face({ left: 0, right: 0 })), undefined, "a black face has no side");
  });

  test("a black other half is conclusive with an infinite ratio", () => {
    assert.deepEqual(litSide(face({ left: 0, right: 0.3 })), { side: "right", ratio: Infinity, source: "frame" });
  });

  test("lightLeft/lightRight are preferred over left/right, even when they disagree or are inconclusive", () => {
    assert.deepEqual(litSide(face({ left: 0.6, right: 0.2, lightLeft: 0.125, lightRight: 0.375 })), { side: "right", ratio: 3, source: "light" });
    assert.equal(litSide(face({ left: 0.6, right: 0.2, lightLeft: 0.3, lightRight: 0.29 })), undefined);
  });

  test("only one of lightLeft/lightRight → falls back to left/right; one of left/right alone → unknown", () => {
    assert.equal(litSide(face({ left: 0.6, right: 0.2, lightLeft: 0.1 }))?.source, "frame");
    assert.equal(litSide(face({ left: 0.6 })), undefined);
  });

  test("face: false or no measurement → unknown", () => {
    assert.equal(litSide({ face: false, left: 0.9, right: 0.1 }), undefined);
    assert.equal(litSide(undefined), undefined);
  });

  test("height: lightTop/lightBottom preferred, same thresholds", () => {
    assert.deepEqual(litHeight(face({ top: 0.5, bottom: 0.4 })), { side: "top", ratio: 1.25, source: "frame" });
    assert.equal(litHeight(face({ top: 0.496, bottom: 0.4 })), undefined);
    assert.equal(litHeight(face({ top: 0.5, bottom: 0.4, lightTop: 0.1, lightBottom: 0.2 }))?.side, "bottom");
  });
});

describe("measure: intended side and verdict", () => {
  test("|map.x| 0.2 has a side, 0.19 has none; sign gives the side", () => {
    assert.equal(intendedSide({ map: { x: -0.2, y: 0, aimDeg: 0 } }), "left");
    assert.equal(intendedSide({ map: { x: 0.2, y: 0, aimDeg: 0 } }), "right");
    assert.equal(intendedSide({ map: { x: -0.19, y: 0, aimDeg: 0 } }), undefined);
    assert.equal(intendedSide({ map: { x: 0.19, y: 0, aimDeg: 0 } }), undefined);
  });

  test("no map or no placement → no intended side", () => {
    assert.equal(intendedSide({}), undefined);
    assert.equal(intendedSide(undefined), undefined);
  });

  test("verdicts", () => {
    assert.equal(judgeSide(face({ left: 0.1, right: 0.3 }), LEFT_KEY).verdict, "wrong_side");
    assert.equal(judgeSide(face({ left: 0.3, right: 0.1 }), LEFT_KEY).verdict, "right_side");
    assert.equal(judgeSide(face({ left: 0.3, right: 0.1 }), RIGHT_KEY).verdict, "wrong_side");
    assert.equal(judgeSide(face({ left: 0.3, right: 0.1 }), {}).verdict, "no_opinion", "missing map");
    assert.equal(judgeSide(face({ left: 0.3, right: 0.1 }), { map: { x: 0.19, y: -0.9, aimDeg: 0 } }).verdict, "no_opinion");
    assert.equal(judgeSide(face({ left: 0.3, right: 0.27 }), LEFT_KEY).verdict, "no_opinion", "inconclusive side");
    assert.equal(judgeSide({ face: false, left: 0.1, right: 0.3 }, LEFT_KEY).verdict, "no_opinion", "face: false");
    assert.equal(judgeSide(undefined, LEFT_KEY).verdict, "no_opinion");
  });
});

describe("measure: the side rule", () => {
  const wrong: SideJudgement = { lit: { side: "right", ratio: 2.4, source: "light" }, intended: "left", verdict: "wrong_side" };
  const right: SideJudgement = { lit: { side: "left", ratio: 2.4, source: "light" }, intended: "left", verdict: "right_side" };
  const good: GuideTick = { status: "good", say: "Good. Hold it there.", adjustments: [] };
  const move: GuideTick = { status: "move", say: "Raise it a foot.", adjustments: [] };

  test("guarded roles on the wrong side are answered without the model", () => {
    for (const role of ["key", "fill"] as const) {
      const t = applySideRule({ step: "position", role, judgement: wrong, history: [] });
      assert.equal(t?.status, "move");
      assert.match(t!.say, /camera-left/);
    }
  });

  test("with feedback the wrong-side answer names the way out, and is still never good", () => {
    const t = applySideRule({ step: "position", role: "key", judgement: wrong, history: [], feedback: "No room on that side" });
    assert.equal(t?.status, "move");
    assert.match(t!.say, /Looks good, next/);
    assert.ok(t!.say.split(/\s+/).length <= 12, t!.say);
    const overridden = applySideRule({ step: "position", role: "key", judgement: wrong, history: [], feedback: "No room on that side" }, good);
    assert.equal(overridden?.status, "move");
    assert.equal(applySideRule({ step: "position", role: "key", judgement: wrong, history: [], feedback: "  " })?.say.includes("Looks good"), false);
  });

  test("not forced: right side, unguarded roles, balance, no opinion", () => {
    assert.equal(applySideRule({ step: "position", role: "key", judgement: right, history: [] }), undefined);
    for (const role of ["back", "hair", "background", "practical", "accent"] as const) {
      assert.equal(applySideRule({ step: "position", role, judgement: wrong, history: [] }), undefined, role);
    }
    assert.equal(applySideRule({ step: "balance", role: undefined, judgement: wrong, history: [] }), undefined);
    assert.equal(applySideRule({ step: "position", role: "key", judgement: { verdict: "no_opinion" }, history: [] }), undefined);
    const frameOnly: SideJudgement = { lit: { side: "right", ratio: 2.4, source: "frame" }, intended: "left", verdict: "wrong_side" };
    assert.equal(applySideRule({ step: "position", role: "key", judgement: frameOnly, history: [] }), undefined, "whole-face reading: no forced move");
    assert.equal(applySideRule({ step: "position", role: "fill", judgement: frameOnly, history: [] }, good), good, "whole-face reading: the model's good stands");
  });

  test("defence in depth: a model `good` on a guarded wrong side becomes the deterministic move; other answers stand", () => {
    const forced = applySideRule({ step: "position", role: "key", judgement: wrong, history: [] }, good);
    assert.equal(forced?.status, "move");
    assert.match(forced!.say, /camera-left/);
    assert.equal(applySideRule({ step: "position", role: "key", judgement: wrong, history: [] }, move), move);
    assert.equal(applySideRule({ step: "position", role: "key", judgement: right, history: [] }, good), good, "right side: the model's good stands");
    assert.equal(applySideRule({ step: "position", role: "back", judgement: wrong, history: [] }, good), good, "unguarded role: the model's good stands");
  });

  test("the deterministic line: names the target side, ≤ 12 words, detail has the ratio, no adjustments", () => {
    const toRight = wrongSideTick({ side: "left", ratio: 3.04, source: "frame" }, "right", []);
    assert.equal(toRight.say, "Wrong side. Bring it around to camera-right.");
    assert.equal(toRight.detail, "Measured on the phone: the camera-left half of the face is 3.0× brighter than the camera-right half, but the plan puts it on camera-right.");
    assert.deepEqual(toRight.adjustments, []);
    const toLeft = wrongSideTick({ side: "right", ratio: Infinity, source: "light" }, "left", []);
    assert.equal(toLeft.detail, "Measured on the phone: this light makes the camera-right half of the face more than 20× brighter than the camera-left half, but the plan puts it on camera-left.");
  });

  test("varies when history shows the same line was just said", () => {
    const lit = { side: "right" as const, ratio: 2, source: "frame" as const };
    const first = wrongSideTick(lit, "left", []).say;
    const second = wrongSideTick(lit, "left", [{ say: first }]).say;
    const third = wrongSideTick(lit, "left", [{ say: first }, { say: second }]).say;
    assert.equal(new Set([first, second, third]).size, 3);
    for (const s of [first, second, third]) {
      assert.match(s, /camera-left\.$/);
      assert.ok(s.split(" ").length <= 12, s);
    }
    // After all three, it does not repeat the line just said.
    assert.notEqual(wrongSideTick(lit, "left", [{ say: first }, { say: second }, { say: third }]).say, third);
  });
});

describe("measure: facts for the model", () => {
  test("position: side, plan relation, height and clipping; side stated", () => {
    const m = face({ lightLeft: 0.3, lightRight: 0.1, lightTop: 0.32, lightBottom: 0.2, clipped: 0.06 });
    const f = measuredFacts("position", m, judgeSide(m, LEFT_KEY));
    assert.equal(f.sideStated, true);
    assert.equal(f.lines[0], "MEASURED on the phone: this light's contribution (frame minus baseline) is 3.0× brighter on the camera-LEFT half of the face than on the camera-RIGHT half. So this light is on camera-left. Treat this as fact; do not contradict it.");
    assert.match(f.lines[1], /on the planned side/);
    assert.match(f.lines[2], /upper half of the face is 1\.6× brighter than the lower half/);
    assert.match(f.lines[3], /6% of the face is clipped/);
  });

  test("position: inconclusive numbers and clipped at 0.05 add nothing; side not stated", () => {
    const m = face({ left: 0.3, right: 0.27, top: 0.3, bottom: 0.27, clipped: 0.05 });
    assert.deepEqual(measuredFacts("position", m, judgeSide(m, LEFT_KEY)), { lines: [], sideStated: false });
  });

  test("balance: the left/right ratio is the key-to-fill contrast, stated even when small", () => {
    const strong = face({ left: 0.08, right: 0.32 });
    const f = measuredFacts("balance", strong, judgeSide(strong, undefined));
    assert.equal(f.sideStated, true);
    assert.match(f.lines[0], /camera-RIGHT half of the face is 4\.0× brighter than the camera-LEFT half \(about 2\.0 stops\)\. That is the key-to-fill contrast/);
    const flat = face({ left: 0.3, right: 0.28 });
    const g = measuredFacts("balance", flat, judgeSide(flat, undefined));
    assert.equal(g.sideStated, false);
    assert.match(g.lines[0], /nearly evenly lit/);
  });
});

// ── The route ─────────────────────────────────────────────────────────────────────────────────

const setting = (lightId: string, brightness: number) => ({ lightId, power: true, mode: "cct", brightness, cctK: 3200, gm: null, hue: null, saturation: null });
/** Key camera-left, fill camera-right, back camera-right behind, background on the axis. */
const planReply = () => ({
  lookTitle: "Interview",
  summary: "Soft key camera-left, fill camera-right.",
  placements: [
    { lightId: COB.id, role: "key", position: "Camera-left, 45°, 4 ft.", modifier: "softbox", lookFor: "Camera-left cheek lit.", map: { x: -0.7, y: -0.7, aimDeg: 45 }, setting: setting(COB.id, 60) },
    { lightId: PANEL_B.id, role: "fill", position: "Camera-right, 45°, 6 ft.", modifier: null, lookFor: "Camera-right cheek lifted.", map: { x: 0.6, y: -0.6, aimDeg: 315 }, setting: setting(PANEL_B.id, 20) },
    { lightId: PANEL_A.id, role: "back", position: "Behind, camera-right.", modifier: null, lookFor: "Edge on the camera-right shoulder.", map: { x: 0.5, y: 0.8, aimDeg: 212 }, setting: setting(PANEL_A.id, 30) },
  ],
  steps: ["Key first."],
  camera: null,
  cameraNote: null,
  alternatives: [],
  warnings: [],
});

class Gaffer {
  calls: ModelRequest[] = [];
  onGuide: (req: ModelRequest) => unknown = () => ({ status: "good", say: "Good. Hold it there.", detail: "Looks right.", adjustments: [] });
  async generate(req: ModelRequest) {
    this.calls.push(req);
    const isGuide = req.schema === GUIDE_SCHEMA || req.schema === GUIDE_SCHEMA_MEASURED;
    return { json: isGuide ? this.onGuide(req) : planReply(), model: "fake", ms: 1, attempts: 1 };
  }
  guideCalls() {
    return this.calls.filter((c) => c.schema === GUIDE_SCHEMA || c.schema === GUIDE_SCHEMA_MEASURED);
  }
}

describe("guide route with measured", () => {
  let s: TestServer;
  let model: Gaffer;
  let id: string;
  let frame: Buffer;
  let dir: string;
  before(async () => {
    dir = await mkdtemp(path.join(os.tmpdir(), "vg-measure-fixtures-"));
    const out = path.join(dir, "f.jpg");
    const r = await runProcess("/usr/bin/ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=1", "-frames:v", "1", out], 60_000);
    if (r.code !== 0) throw new Error(r.stderr);
    frame = await readFile(out);
    model = new Gaffer();
    s = await startServer({ model });
    const post = (url: string, body: unknown) => fetch(`${s.base}${url}`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify(body) });
    id = (await json(await post("/v1/sessions", { lights: LIGHTS }))).id;
    const up = await fetch(`${s.base}/v1/sessions/${id}/media?kind=photo`, { method: "POST", headers: ownerHeaders({ "content-type": "image/jpeg" }), body: new Uint8Array(frame) });
    assert.equal(up.status, 201);
    assert.equal((await post(`/v1/sessions/${id}/plan`, { lights: LIGHTS })).status, 200);
  });
  after(async () => {
    await s.close();
    await rm(dir, { recursive: true, force: true });
  });

  const guide = (over: Record<string, unknown>) =>
    fetch(`${s.base}/v1/sessions/${id}/guide`, {
      method: "POST",
      headers: ownerHeaders({ "content-type": "application/json" }),
      body: JSON.stringify({ step: "position", lightId: COB.id, frameJpegBase64: frame.toString("base64"), lightStates: [], ...over }),
    });

  test("key measured on the wrong side → instant move to camera-left, the model is not called; the slot is released", async () => {
    const before = model.guideCalls().length;
    const res = await guide({ measured: { face: true, left: 0.1, right: 0.3, lightLeft: 0.1, lightRight: 0.3 } });
    assert.equal(res.status, 200);
    const t = await json(res);
    assert.equal(t.status, "move");
    assert.equal(t.say, "Wrong side. Bring it around to camera-left.");
    assert.match(t.detail, /this light makes the camera-right half of the face 3\.0× brighter/);
    assert.deepEqual(t.adjustments, []);
    assert.equal(model.guideCalls().length, before, "no model call");
    // Slot released: the next tick (now on the right side) reaches the model.
    assert.equal((await guide({ measured: { face: true, left: 0.3, right: 0.1, lightLeft: 0.3, lightRight: 0.1 } })).status, 200);
    assert.equal(model.guideCalls().length, before + 1);
  });

  test("fill (planned camera-right) measured camera-left → move to camera-right, no model call", async () => {
    const before = model.guideCalls().length;
    const t = await json(await guide({ lightId: PANEL_B.id, measured: { face: true, lightLeft: 0.2, lightRight: 0.05, left: 0.01, right: 0.3 } }));
    assert.equal(t.status, "move");
    assert.equal(t.say, "Wrong side. Bring it around to camera-right.");
    assert.match(t.detail, /this light makes the camera-left half/, "lightLeft/lightRight decided, not left/right");
    assert.equal(model.guideCalls().length, before);
  });

  // VG-01: without a baseline the halves include room light, so a window camera-left must not
  // send a fill that is correctly placed camera-right to the other side.
  test("no baseline: a whole-face reading never forces a move; the model decides, with it as context", async () => {
    for (const [lightId, measured] of [
      [PANEL_B.id, { face: true, left: 0.32, right: 0.1 }], // fill planned camera-right, window camera-left
      [COB.id, { face: true, left: 0.1, right: 0.32 }], // key planned camera-left, window camera-right
    ] as const) {
      model.onGuide = () => ({ status: "good", say: "Good. Hold it there.", detail: "Its highlight is on the planned side.", adjustments: [] });
      const before = model.guideCalls().length;
      const t = await json(await guide({ lightId, measured }));
      assert.equal(t.status, "good", "the model's good stands");
      assert.equal(model.guideCalls().length, before + 1, "the model was asked");
      const intro = model.guideCalls().at(-1)!.intro;
      assert.match(intro, /the whole face is 3\.2× brighter .*includes room light .*does NOT by itself show which side this light is on/);
      assert.doesNotMatch(intro, /So this light is on|NOT on the planned side|on the planned side\./);
    }
  });

  test("same ambient, fill swapped between sides: only the light-only reading forces the move", async () => {
    const window = { left: 0.32, right: 0.1 };
    const before = model.guideCalls().length;
    const placedRight = await json(await guide({ lightId: PANEL_B.id, measured: { face: true, ...window, lightLeft: 0.01, lightRight: 0.08 } }));
    assert.notEqual(placedRight.say, "Wrong side. Bring it around to camera-right.");
    assert.equal(model.guideCalls().length, before + 1);
    const placedLeft = await json(await guide({ lightId: PANEL_B.id, measured: { face: true, ...window, lightLeft: 0.08, lightRight: 0.01 } }));
    assert.equal(placedLeft.say, "Wrong side. Bring it around to camera-right.");
    assert.equal(model.guideCalls().length, before + 1, "forced without the model");
  });

  test("history variation: the same line is not said twice in a row", async () => {
    const m = { face: true, lightLeft: 0.1, lightRight: 0.3 };
    const first = (await json(await guide({ measured: m }))).say;
    const second = (await json(await guide({ measured: m, history: [{ status: "move", say: first }] }))).say;
    assert.notEqual(second, first);
    assert.match(second, /camera-left/);
  });

  test("right side → the model is called with the fact, without brightSide, and its good stands", async () => {
    model.onGuide = () => ({ status: "good", say: "Good. Hold it there.", detail: "Camera-left cheek lit.", adjustments: [] });
    const t = await json(await guide({ measured: { face: true, lightLeft: 0.3, lightRight: 0.1, top: 0.3, bottom: 0.2, clipped: 0.2 } }));
    assert.equal(t.status, "good");
    const call = model.guideCalls().at(-1)!;
    assert.equal(call.schema, GUIDE_SCHEMA_MEASURED);
    assert.equal("brightSide" in GUIDE_SCHEMA_MEASURED.properties, false);
    assert.match(call.intro, /MEASURED on the phone: this light's contribution \(frame minus baseline\) is 3\.0× brighter on the camera-LEFT half .*Treat this as fact; do not contradict it\./);
    assert.match(call.intro, /upper half of the face is 1\.5× brighter/);
    assert.match(call.intro, /20% of the face is clipped/);
  });

  test("back light measured opposite its map side is not guarded: the model decides and its good stands", async () => {
    model.onGuide = () => ({ status: "good", say: "Good. Hold it there.", detail: null, adjustments: [] });
    const before = model.guideCalls().length;
    const t = await json(await guide({ lightId: PANEL_A.id, measured: { face: true, lightLeft: 0.3, lightRight: 0.1 } }));
    assert.equal(t.status, "good");
    assert.equal(model.guideCalls().length, before + 1);
    assert.match(model.guideCalls().at(-1)!.intro, /NOT on the planned side/);
  });

  test("face: false and inconclusive numbers → exactly the old request (no facts, brightSide schema)", async () => {
    const plain = async (over: Record<string, unknown>) => {
      await guide(over);
      return model.guideCalls().at(-1)!;
    };
    const none = await plain({});
    const noFace = await plain({ measured: { face: false, left: 0.1, right: 0.9 } });
    const flat = await plain({ measured: { face: true, left: 0.3, right: 0.27 } });
    for (const c of [none, noFace, flat]) {
      assert.equal(c.schema, GUIDE_SCHEMA);
      assert.equal(c.intro, none.intro);
      assert.doesNotMatch(c.intro, /MEASURED/);
    }
  });

  test("balance: the contrast and clipping are passed as facts; no short-circuit", async () => {
    model.onGuide = () => ({ status: "good", say: "Good. That's the look.", detail: null, adjustments: [] });
    const before = model.guideCalls().length;
    const t = await json(await guide({ step: "balance", lightId: undefined, measured: { face: true, left: 0.1, right: 0.4, clipped: 0.08 } }));
    assert.equal(t.status, "good");
    assert.equal(model.guideCalls().length, before + 1);
    const call = model.guideCalls().at(-1)!;
    assert.match(call.intro, /camera-RIGHT half of the face is 4\.0× brighter .*key-to-fill contrast/);
    assert.match(call.intro, /8% of the face is clipped/);
  });

  // VG-07: a placed light the app reports off is not described as on.
  test("balance: placed lights reported off are named instead of 'every placed light is on'", async () => {
    model.onGuide = () => ({ status: "move", say: "Fill is still off.", detail: null, adjustments: [] });
    const states = [setting(COB.id, 60), { ...setting(PANEL_B.id, 20), power: false }, setting(PANEL_A.id, 30)];
    await guide({ step: "balance", lightId: undefined, lightStates: states });
    const off = model.guideCalls().at(-1)!.intro;
    assert.match(off, /the app reports these OFF \(skipped, or they did not switch on\): Panel B\./);
    assert.doesNotMatch(off, /Every placed light is on\./);
    await guide({ step: "balance", lightId: undefined, lightStates: [setting(COB.id, 60), setting(PANEL_B.id, 20), setting(PANEL_A.id, 30)] });
    assert.match(model.guideCalls().at(-1)!.intro, /Step: balance\. Every placed light is on\./);
  });

  const bad: [string, unknown][] = [
    ["not an object", "left"],
    ["face missing", { left: 0.2 }],
    ["face not a boolean", { face: "yes" }],
    ["a number above 1", { face: true, left: 1.2 }],
    ["a negative number", { face: true, lightRight: -0.1 }],
    ["a number as a string", { face: true, right: "0.3" }],
    ["clipped above 1", { face: true, clipped: 2 }],
    ["faceBox not an object", { face: true, faceBox: [0, 0, 1, 1] }],
    ["faceBox missing h", { face: true, faceBox: { x: 0.1, y: 0.1, w: 0.2 } }],
    ["faceBox past the right edge", { face: true, faceBox: { x: 0.9, y: 0.1, w: 0.2, h: 0.2 } }],
    ["faceBox past the bottom edge", { face: true, faceBox: { x: 0.1, y: 0.9, w: 0.2, h: 0.2 } }],
    ["faceBox with zero width", { face: true, faceBox: { x: 0.1, y: 0.1, w: 0, h: 0.2 } }],
    ["bad shape even with face: false", { face: false, left: 3 }],
  ];
  for (const [name, measured] of bad) {
    test(`measured ${name} → 400 invalid_request, nothing reaches the model`, async () => {
      const before = model.guideCalls().length;
      const res = await guide({ measured });
      assert.equal(res.status, 400);
      assert.equal((await json(res)).error.code, "invalid_request");
      assert.equal(model.guideCalls().length, before);
    });
  }

  test("unknown fields are ignored; a face box on the frame edge is accepted", async () => {
    const res = await guide({ measured: { face: true, left: 0.3, right: 0.1, faceBox: { x: 0.5, y: 0.5, w: 0.5, h: 0.5 }, eyes: 2, landmarks: { nose: [1, 2] } } });
    assert.equal(res.status, 200);
  });
});
