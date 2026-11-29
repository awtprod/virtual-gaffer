// Plan scope and plan persistence: which scout media a plan (and its refinements) sees, and
// settings the user adopts for the plan (review findings VG-04, VG-08, VG-10).
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { after, before, describe, test } from "node:test";
import type { ModelRequest } from "../src/llm.ts";
import { runProcess } from "../src/media.ts";
import { GUIDE_SCHEMA, PLAN_SCHEMA, REFINEMENT_SCHEMA } from "../src/schemas.ts";
import type { MediaRecord } from "../src/types.ts";
import { FakeModel, LIGHTS, json, ownerHeaders, startServer } from "./helpers.ts";
import type { TestServer } from "./helpers.ts";

const [PANEL_A, , COB] = LIGHTS;
const setting = (lightId: string, brightness: number, cctK = 3200) => ({ lightId, power: true, mode: "cct", brightness, cctK, gm: null, hue: null, saturation: null });

const planReply = () => ({
  lookTitle: "Moody interview",
  summary: "Warm key.",
  placements: [
    { lightId: COB.id, role: "key", position: "Camera-left.", modifier: null, lookFor: null, map: null, setting: setting(COB.id, 60) },
    { lightId: PANEL_A.id, role: "back", position: "Behind.", modifier: null, lookFor: null, map: null, setting: setting(PANEL_A.id, 30) },
  ],
  steps: [],
  camera: null,
  cameraNote: null,
  alternatives: [],
  warnings: [],
});

const reply = (req: ModelRequest) => {
  if (req.schema === PLAN_SCHEMA) return planReply();
  if (req.schema === REFINEMENT_SCHEMA) return { assessment: "ok", adjustments: [], physical: [], camera: null, done: true };
  if (req.schema === GUIDE_SCHEMA) return { brightSide: "even", status: "good", say: "Good.", detail: "fine", adjustments: [] };
  return { status: "good", say: "Good.", detail: "fine", adjustments: [] };
};

// Distinct pictures so a test can tell which one reached the model: red, green and a frame.
let pics: { red: Buffer; green: Buffer; frame: Buffer; mp4: Buffer };
let dir: string;
before(async () => {
  dir = await mkdtemp(path.join(os.tmpdir(), "vg-plan-fixtures-"));
  const ff = async (args: string[], out: string) => {
    const r = await runProcess("/usr/bin/ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", ...args, path.join(dir, out)], 60_000);
    if (r.code !== 0) throw new Error(`fixture ffmpeg failed: ${r.stderr}`);
    return readFile(path.join(dir, out));
  };
  pics = {
    red: await ff(["-f", "lavfi", "-i", "color=c=red:size=320x240:rate=1", "-frames:v", "1"], "red.jpg"),
    green: await ff(["-f", "lavfi", "-i", "color=c=green:size=320x240:rate=1", "-frames:v", "1"], "green.jpg"),
    frame: await ff(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=1", "-frames:v", "1"], "frame.jpg"),
    mp4: await ff(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10", "-t", "3", "-pix_fmt", "yuv420p"], "walk.mp4"),
  };
});
after(() => rm(dir, { recursive: true, force: true }));

let s: TestServer;
let model: FakeModel;
before(async () => {
  model = new FakeModel(reply);
  s = await startServer({ model });
});
after(() => s.close());

const send = (method: string, url: string, body: unknown) =>
  fetch(`${s.base}${url}`, { method, headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify(body) });

async function newSession(): Promise<string> {
  const res = await send("POST", "/v1/sessions", { lights: LIGHTS });
  assert.equal(res.status, 201);
  return (await json(res)).id;
}

async function upload(sid: string, body: Buffer, kind: string, type: string): Promise<string> {
  const res = await fetch(`${s.base}/v1/sessions/${sid}/media?kind=${kind}&source=phone`, { method: "POST", headers: ownerHeaders({ "content-type": type }), body: new Uint8Array(body) });
  assert.equal(res.status, 201);
  return (await json(res)).id;
}

/** The mean red minus green of a JPEG, decoded by ffmpeg to one pixel: > 0 red, < 0 green. */
function redness(jpeg: Buffer): number {
  const px = execFileSync("/usr/bin/ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-i", "pipe:0", "-vf", "scale=1:1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"], { input: jpeg });
  return px[0] - px[1];
}

describe("plan scope (mediaIds)", () => {
  test("only the listed media reach the plan and its refinements; a removed photo never does", async () => {
    const sid = await newSession();
    const red = await upload(sid, pics.red, "photo", "image/jpeg");
    const green = await upload(sid, pics.green, "photo", "image/jpeg");
    void red; // uploaded, then removed on the phone: not listed
    const res = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: [green] });
    assert.equal(res.status, 200);
    const planCall = model.calls.at(-1)!;
    assert.equal(planCall.images.length, 1);
    assert.ok((redness(planCall.images[0].jpeg)) < 0, "the green photo, not the removed red one");

    const frame = await upload(sid, pics.frame, "frame", "image/jpeg");
    const r = await send("POST", `/v1/sessions/${sid}/refine`, { frameMediaId: frame, lightStates: [] });
    assert.equal(r.status, 200);
    const refineCall = model.calls.at(-1)!;
    assert.equal(refineCall.images.length, 2, "the frame plus the one selected scout photo");
    assert.ok((redness(refineCall.images[1].jpeg)) < 0, "refine keeps the plan's selection");
  });

  test("without mediaIds every photo and video is used (older clients)", async () => {
    const sid = await newSession();
    await upload(sid, pics.red, "photo", "image/jpeg");
    await upload(sid, pics.green, "photo", "image/jpeg");
    assert.equal((await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS })).status, 200);
    assert.equal(model.calls.at(-1)!.images.length, 2);
  });

  test("unknown, frame or duplicate ids are refused before the model is called", async () => {
    const sid = await newSession();
    const photo = await upload(sid, pics.red, "photo", "image/jpeg");
    const frame = await upload(sid, pics.frame, "frame", "image/jpeg");
    const before = model.calls.length;
    const unknown = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: [photo, "nope"] });
    assert.equal(unknown.status, 404);
    assert.equal((await json(unknown)).error.code, "unknown_media");
    const notScout = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: [frame] });
    assert.equal(notScout.status, 404);
    const dup = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: [photo, photo] });
    assert.equal(dup.status, 400);
    const empty = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: [] });
    assert.equal(empty.status, 409);
    assert.equal((await json(empty)).error.code, "no_media");
    assert.equal((await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS, mediaIds: "x" })).status, 400);
    assert.equal(model.calls.length, before);
  });
});

describe("scout image budget (photos vs walkthrough)", () => {
  const rec = (id: string, kind: "photo" | "video", frames: number): MediaRecord => ({
    id,
    kind,
    createdAt: "2026-01-01T00:00:00.000Z",
    frames,
    files: Array.from({ length: frames }, (_, i) => `${id}-${i}.jpg`),
  });
  const pick = (scout: MediaRecord[], max: number) =>
    (s.app as unknown as { pickScoutImages: (m: MediaRecord[], n: number) => { media: MediaRecord; file: string }[] }).pickScoutImages(scout, max);
  const photos = (n: number) => Array.from({ length: n }, (_, i) => rec(`p${i}`, "photo", 1));

  test("12 photos and a video: the plan still sees the walkthrough", () => {
    const picked = pick([...photos(12), rec("v", "video", 8)], 12);
    assert.equal(picked.length, 12);
    assert.equal(picked.filter((p) => p.media.kind === "photo").length, 8);
    assert.equal(picked.filter((p) => p.media.kind === "video").length, 4);
    assert.equal(new Set(picked.filter((p) => p.media.kind === "video").map((p) => p.file)).size, 4, "distinct frames");
  });

  test("refinement's two scout images: one photo and one walkthrough frame", () => {
    const picked = pick([...photos(12), rec("v", "video", 8)], 2);
    assert.deepEqual(picked.map((p) => p.media.kind), ["photo", "video"]);
  });

  test("every video gets a frame before any gets a second", () => {
    const picked = pick([...photos(12), rec("v1", "video", 8), rec("v2", "video", 8), rec("v3", "video", 8)], 12);
    for (const v of ["v1", "v2", "v3"]) assert.ok(picked.some((p) => p.media.id === v), `${v} is represented`);
  });

  test("an unused share goes to the other kind; one kind alone is unchanged", () => {
    assert.equal(pick([rec("p", "photo", 1), rec("v", "video", 8)], 12).length, 9, "1 photo + all 8 frames");
    assert.equal(pick([...photos(12), rec("v", "video", 1)], 12).filter((p) => p.media.kind === "photo").length, 11);
    assert.equal(pick(photos(20), 12).length, 12);
    assert.equal(pick([rec("v", "video", 8)], 2).length, 2);
    assert.deepEqual(pick([...photos(3), rec("v", "video", 8)], 1).map((p) => p.media.kind), ["photo"]);
  });

  test("a mixed shoot through the plan endpoint sends both kinds", async () => {
    const sid = await newSession();
    for (let i = 0; i < 12; i++) await upload(sid, i % 2 ? pics.red : pics.green, "photo", "image/jpeg");
    await upload(sid, pics.mp4, "video", "video/mp4");
    assert.equal((await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS })).status, 200);
    const labels = model.calls.at(-1)!.images.map((i) => i.label);
    assert.equal(labels.length, 12);
    assert.ok(labels.some((l) => /scouting video/.test(l)), labels.join("\n"));
  });
});

describe("PUT plan/settings (adopted settings)", () => {
  async function planned(): Promise<{ sid: string; plan: any }> {
    const sid = await newSession();
    await upload(sid, pics.red, "photo", "image/jpeg");
    const res = await send("POST", `/v1/sessions/${sid}/plan`, { lights: LIGHTS });
    assert.equal(res.status, 200);
    return { sid, plan: await json(res) };
  }

  test("adopted values become the plan's settings for the next guide and refine calls", async () => {
    const { sid, plan } = await planned();
    const res = await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: plan.id, settings: [{ lightId: COB.id, power: true, mode: "cct", brightness: 37, cctK: 9000 }] });
    assert.equal(res.status, 200);
    const updated = await json(res);
    const key = updated.placements.find((p: any) => p.lightId === COB.id);
    assert.deepEqual(key.setting, { lightId: COB.id, power: true, mode: "cct", brightness: 37, cctK: 6500 }, "clamped to the COB's range");
    assert.equal(updated.placements.find((p: any) => p.lightId === PANEL_A.id).setting.brightness, 30, "other lights unchanged");
    assert.equal(updated.id, plan.id);

    const stored = await json(await fetch(`${s.base}/v1/sessions/${sid}`, { headers: ownerHeaders() }));
    assert.deepEqual(stored.plan, updated);

    const guide = await send("POST", `/v1/sessions/${sid}/guide`, { step: "balance", frameJpegBase64: pics.frame.toString("base64"), lightStates: [] });
    assert.equal(guide.status, 200);
    const guideIntro = model.calls.at(-1)!.intro;
    assert.match(guideIntro, /"plannedSetting":\{"lightId":"33333333-3333-4333-8333-333333333333","power":true,"mode":"cct","brightness":37/);
    assert.doesNotMatch(guideIntro, /"brightness":60/);

    const frame = await upload(sid, pics.frame, "frame", "image/jpeg");
    assert.equal((await send("POST", `/v1/sessions/${sid}/refine`, { frameMediaId: frame, lightStates: [] })).status, 200);
    const refineIntro = model.calls.at(-1)!.intro;
    assert.match(refineIntro, /"brightness":37/);
    assert.doesNotMatch(refineIntro, /"brightness":60/);
  });

  test("stale plan, unknown light, no plan and bad bodies are refused and change nothing", async () => {
    const { sid, plan } = await planned();
    const ok = [{ lightId: COB.id, power: true, mode: "cct", brightness: 10, cctK: 3200 }];
    const stale = await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: "older", settings: ok });
    assert.equal(stale.status, 409);
    assert.equal((await json(stale)).error.code, "plan_changed");
    const unknown = await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: plan.id, settings: [...ok, { lightId: "nope", power: true, mode: "cct", brightness: 1, cctK: 3200 }] });
    assert.equal(unknown.status, 404);
    assert.equal((await json(unknown)).error.code, "unknown_light");
    assert.equal((await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: plan.id, settings: [{ ...ok[0], brightness: 101 }] })).status, 400);
    assert.equal((await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: plan.id })).status, 400);
    assert.equal((await send("PUT", `/v1/sessions/${sid}/plan/settings`, { planId: plan.id, settings: [ok[0], ok[0]] })).status, 400);
    const stored = await json(await fetch(`${s.base}/v1/sessions/${sid}`, { headers: ownerHeaders() }));
    assert.deepEqual(stored.plan, plan, "all or nothing");

    const bare = await newSession();
    const none = await send("PUT", `/v1/sessions/${bare}/plan/settings`, { planId: "x", settings: ok });
    assert.equal(none.status, 409);
    assert.equal((await json(none)).error.code, "no_plan");
    assert.equal((await fetch(`${s.base}/v1/sessions/${sid}/plan/settings`, { headers: ownerHeaders() })).status, 405);
  });
});
