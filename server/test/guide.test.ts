import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { createServer, request } from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { after, before, describe, test } from "node:test";
import { ModelError } from "../src/errors.ts";
import { AnthropicClient } from "../src/llm.ts";
import type { ModelClient, ModelRequest } from "../src/llm.ts";
import { runProcess } from "../src/media.ts";
import { GUIDE_SYSTEM } from "../src/prompts.ts";
import { GUIDE_SCHEMA } from "../src/schemas.ts";
import { FakeModel, LIGHTS, json, ownerHeaders, startServer } from "./helpers.ts";
import type { TestServer } from "./helpers.ts";

const [PANEL_A, PANEL_B, COB] = LIGHTS;

// Small real JPEGs made by ffmpeg: a valid 640x360 frame, a 1000x500 one (long edge over 768)
// and a PNG (valid base64, not a JPEG).
let img: { frame: Buffer; baseline: Buffer; wide: Buffer; png: Buffer; scout: Buffer };
let imgDir: string;
before(async () => {
  imgDir = await mkdtemp(path.join(os.tmpdir(), "vg-guide-fixtures-"));
  const ff = async (args: string[], out: string) => {
    const r = await runProcess("/usr/bin/ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", ...args, path.join(imgDir, out)], 60_000);
    if (r.code !== 0) throw new Error(`fixture ffmpeg failed: ${r.stderr}`);
    return readFile(path.join(imgDir, out));
  };
  img = {
    frame: await ff(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=1", "-frames:v", "1"], "frame.jpg"),
    baseline: await ff(["-f", "lavfi", "-i", "color=c=gray:size=640x360:rate=1", "-frames:v", "1"], "baseline.jpg"),
    wide: await ff(["-f", "lavfi", "-i", "color=c=gray:size=1000x500:rate=1", "-frames:v", "1"], "wide.jpg"),
    png: await ff(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=1", "-frames:v", "1"], "small.png"),
    scout: await ff(["-f", "lavfi", "-i", "testsrc2=size=800x600:rate=1", "-frames:v", "1"], "scout.jpg"),
  };
});
after(async () => {
  await rm(imgDir, { recursive: true, force: true });
});

const setting = (lightId: string, brightness: number, cctK = 3200) => ({ lightId, power: true, mode: "cct", brightness, cctK, gm: null, hue: null, saturation: null });

const planReply = () => ({
  lookTitle: "Moody interview",
  summary: "Warm key from camera-left, dark fill side, edge light from behind camera-right.",
  placements: [
    { lightId: COB.id, role: "key", position: "Camera-left, 45° off axis, 4 ft, 1 ft above eye level.", modifier: "softbox", lookFor: "Camera-left cheek lit, small triangle under the eye on the camera-right cheek.", map: null, setting: setting(COB.id, 60) },
    { lightId: PANEL_A.id, role: "back", position: "Behind, camera-right, 6 ft high.", modifier: null, lookFor: "Thin edge on the camera-right shoulder and hair.", map: null, setting: setting(PANEL_A.id, 30) },
    { lightId: PANEL_B.id, role: "unused", position: "", modifier: null, lookFor: null, map: null, setting: setting(PANEL_B.id, 0) },
  ],
  steps: ["Key first."],
  camera: null,
  cameraNote: null,
  alternatives: [],
  warnings: [],
});

/** Answers plan requests with a plan, guide requests via `onGuide`. */
class Gaffer implements ModelClient {
  calls: ModelRequest[] = [];
  onGuide: (req: ModelRequest) => Promise<unknown> | unknown = () => ({ status: "good", say: "Good. Hold it there.", detail: null, adjustments: [] });

  async generate(req: ModelRequest) {
    this.calls.push(req);
    const reply = req.schema === GUIDE_SCHEMA ? await this.onGuide(req) : planReply();
    return { json: reply, model: "fake", ms: 1, attempts: 1 };
  }

  guideCalls() {
    return this.calls.filter((c) => c.schema === GUIDE_SCHEMA);
  }
}

async function postJson(s: TestServer, url: string, body: unknown): Promise<Response> {
  return fetch(`${s.base}${url}`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify(body) });
}

async function sessionWithPlan(s: TestServer, plan = true): Promise<string> {
  const res = await postJson(s, "/v1/sessions", { lights: LIGHTS });
  const session = await json(res);
  const up = await fetch(`${s.base}/v1/sessions/${session.id}/media?kind=photo`, { method: "POST", headers: ownerHeaders({ "content-type": "image/jpeg" }), body: new Uint8Array(img.scout) });
  assert.equal(up.status, 201);
  if (plan) assert.equal((await postJson(s, `/v1/sessions/${session.id}/plan`, { lights: LIGHTS })).status, 200);
  return session.id;
}

const tick = (over: Record<string, unknown> = {}) => ({
  step: "position",
  lightId: COB.id,
  frameJpegBase64: img.frame.toString("base64"),
  lightStates: [{ lightId: COB.id, power: true, mode: "cct", brightness: 60, cctK: 3200 }],
  ...over,
});

async function waitFor(cond: () => boolean | Promise<boolean>, ms = 3000): Promise<void> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await cond()) return;
    await new Promise((r) => setTimeout(r, 10));
  }
  assert.fail("condition not met in time");
}

async function errorOf(res: Response): Promise<{ status: number; code: string }> {
  return { status: res.status, code: (await json(res)).error.code };
}

describe("guide: validation and limits", () => {
  let s: TestServer;
  let model: Gaffer;
  let id: string;
  before(async () => {
    model = new Gaffer();
    s = await startServer({ model, limits: { guideFrameBytes: 40 * 1024 } });
    id = await sessionWithPlan(s);
  });
  after(() => s.close());

  const url = () => `/v1/sessions/${id}/guide`;

  test("no plan → 409 no_plan", async () => {
    const bare = await sessionWithPlan(s, false);
    assert.deepEqual(await errorOf(await postJson(s, `/v1/sessions/${bare}/guide`, tick())), { status: 409, code: "no_plan" });
  });

  test("unknown session → 404; GET → 405", async () => {
    assert.equal((await postJson(s, "/v1/sessions/00000000-0000-4000-8000-000000000000/guide", tick())).status, 404);
    assert.equal((await fetch(`${s.base}${url()}`, { headers: ownerHeaders() })).status, 405);
  });

  const bad: [string, Record<string, unknown>, number, string][] = [
    ["missing frame", { frameJpegBase64: undefined }, 400, "invalid_request"],
    ["empty frame", { frameJpegBase64: "" }, 400, "invalid_request"],
    ["frame not base64", { frameJpegBase64: "@@not*base64@@" }, 400, "invalid_request"],
    ["frame with bad length", { frameJpegBase64: "abc" }, 400, "invalid_request"],
    ["frame is a PNG", { frameJpegBase64: "<png>" }, 400, "invalid_request"],
    ["frame is random bytes", { frameJpegBase64: Buffer.from("definitely not a jpeg").toString("base64") }, 400, "invalid_request"],
    ["frame long edge over 768", { frameJpegBase64: "<wide>" }, 413, "too_large"],
    ["frame over the decoded size limit", { frameJpegBase64: "<huge>" }, 413, "too_large"],
    ["baseline over the decoded size limit", { baselineJpegBase64: "<huge>" }, 413, "too_large"],
    ["baseline not a JPEG", { baselineJpegBase64: "<png>" }, 400, "invalid_request"],
    ["bad step", { step: "focus" }, 400, "invalid_request"],
    ["position without lightId", { lightId: undefined }, 400, "invalid_request"],
    ["missing lightStates", { lightStates: undefined }, 400, "invalid_request"],
    ["lightState out of range", { lightStates: [{ lightId: COB.id, power: true, mode: "cct", brightness: 101 }] }, 400, "invalid_request"],
    ["history over 6", { history: Array.from({ length: 7 }, () => ({ status: "move", say: "x" })) }, 400, "invalid_request"],
    ["history with a bad status", { history: [{ status: "ok", say: "x" }] }, 400, "invalid_request"],
    ["light not in the plan", { lightId: "not-a-light" }, 404, "unknown_light"],
    ["unknown picture source", { source: "drone" }, 400, "invalid_request"],
  ];
  for (const [name, over, status, code] of bad) {
    test(`${name} → ${status} ${code}`, async () => {
      const subst = (v: unknown) =>
        v === "<png>" ? img.png.toString("base64") : v === "<wide>" ? img.wide.toString("base64") : v === "<huge>" ? Buffer.concat([img.frame, Buffer.alloc(40 * 1024)]).toString("base64") : v;
      const body = Object.fromEntries(Object.entries(tick(over)).map(([k, v]) => [k, subst(v)]));
      const before = model.guideCalls().length;
      assert.deepEqual(await errorOf(await postJson(s, url(), body)), { status, code });
      assert.equal(model.guideCalls().length, before, "nothing reaches the model");
    });
  }

  test("a frame exactly at the decoded limit is accepted; one byte more is 413", async () => {
    const exact = Buffer.concat([img.frame, Buffer.alloc(40 * 1024 - img.frame.length)]);
    assert.equal((await postJson(s, url(), tick({ frameJpegBase64: exact.toString("base64") }))).status, 200);
    const over = Buffer.concat([exact, Buffer.alloc(1)]);
    assert.deepEqual(await errorOf(await postJson(s, url(), tick({ frameJpegBase64: over.toString("base64") }))), { status: 413, code: "too_large" });
  });

  test("a body over the route's cap is refused while reading → 413", async () => {
    const res = await postJson(s, url(), tick({ feedback: "x".repeat(2 * 1024 * 1024) }));
    assert.deepEqual(await errorOf(res), { status: 413, code: "too_large" });
  });
});

describe("guide: the call", () => {
  let s: TestServer;
  let model: Gaffer;
  let id: string;
  before(async () => {
    model = new Gaffer();
    s = await startServer({ model });
    id = await sessionWithPlan(s);
  });
  after(() => s.close());

  test("position: frame and baseline go to the model; only the solo'd light may change; nothing is stored", async () => {
    model.onGuide = () => ({
      status: "move",
      say: "Swing it a foot further camera-left.",
      detail: "The lit cheek is on camera-right.",
      adjustments: [setting(PANEL_A.id, 80), setting("ghost", 10), { ...setting(COB.id, 140, 9000), gm: 99 }],
    });
    const before = await json(await fetch(`${s.base}/v1/sessions/${id}`, { headers: ownerHeaders() }));
    const mediaFiles = await readdir(path.join(s.dataDir, "media", id));
    const res = await postJson(s, `/v1/sessions/${id}/guide`, tick({
      baselineJpegBase64: img.baseline.toString("base64"),
      history: [{ status: "move", say: "Raise it a foot." }],
      feedback: "I can't go any higher",
    }));
    assert.equal(res.status, 200);
    assert.deepEqual(await json(res), {
      status: "move",
      say: "Swing it a foot further camera-left.",
      detail: "The lit cheek is on camera-right.",
      adjustments: [{ lightId: COB.id, power: true, mode: "cct", brightness: 100, cctK: 6500, gm: 50 }],
    });
    const call = model.guideCalls().at(-1)!;
    assert.equal(call.system, GUIDE_SYSTEM);
    assert.deepEqual(call.images.map((i) => i.jpeg), [img.frame, img.baseline]);
    assert.match(call.intro, /Step: position/);
    assert.match(call.intro, /small triangle under the eye/, "the placement's lookFor is in the prompt");
    assert.match(call.intro, /Raise it a foot\./, "history is in the prompt");
    assert.match(call.intro, /I can't go any higher/);
    assert.ok(call.signal instanceof AbortSignal);
    // Nothing stored: the session is unchanged and no file was written.
    assert.deepEqual(await json(await fetch(`${s.base}/v1/sessions/${id}`, { headers: ownerHeaders() })), before);
    assert.deepEqual(await readdir(path.join(s.dataDir, "media", id)), mediaFiles);
    assert.deepEqual(await readdir(path.join(s.dataDir, "tmp")), []);
  });

  test("balance: any planned light may change, clamped; lightId is not needed", async () => {
    model.onGuide = () => ({ status: "move", say: "Dimming the edge light a little.", detail: null, adjustments: [setting(PANEL_A.id, 20, 2000), setting(COB.id, 55)] });
    const res = await postJson(s, `/v1/sessions/${id}/guide`, { step: "balance", frameJpegBase64: img.frame.toString("base64"), lightStates: [] });
    assert.equal(res.status, 200);
    const body = await json(res);
    assert.deepEqual(body.adjustments, [
      { lightId: PANEL_A.id, power: true, mode: "cct", brightness: 20, cctK: 3200 },
      { lightId: COB.id, power: true, mode: "cct", brightness: 55, cctK: 3200 },
    ]);
    assert.equal("detail" in body, false);
    const call = model.guideCalls().at(-1)!;
    assert.equal(call.images.length, 1);
    assert.match(call.intro, /Step: balance/);
    assert.match(call.intro, /Picture source: not stated by the app/);
  });

  test("the picture source the app states reaches the model; the system prompt does not assume the Blackmagic", async () => {
    model.onGuide = () => ({ status: "good", say: "That's it.", detail: null, adjustments: [] });
    const intros: Record<string, string> = {};
    for (const source of ["phone", "camera"]) {
      assert.equal((await postJson(s, `/v1/sessions/${id}/guide`, { step: "balance", source, frameJpegBase64: img.frame.toString("base64"), lightStates: [] })).status, 200);
      intros[source] = model.guideCalls().at(-1)!.intro;
    }
    assert.match(intros.phone, /Picture source: the iPhone's own camera/);
    assert.doesNotMatch(intros.phone, /Blackmagic/);
    assert.match(intros.camera, /Picture source: the Blackmagic Cinema Camera 6K's live stream/);
    assert.doesNotMatch(GUIDE_SYSTEM, /The camera is a Blackmagic/);
  });

  test("model error → 502 model_unavailable, and the slot is free again", async () => {
    model.onGuide = () => {
      throw new ModelError("gateway answered 529", true);
    };
    assert.deepEqual(await errorOf(await postJson(s, `/v1/sessions/${id}/guide`, tick())), { status: 502, code: "model_unavailable" });
    model.onGuide = () => ({ status: "good", say: "Good.", detail: null, adjustments: [] });
    assert.equal((await postJson(s, `/v1/sessions/${id}/guide`, tick())).status, 200);
  });

  test("a second guide on the same session → 409 busy; another session is not blocked; the first completes", async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    const other = await sessionWithPlan(s);
    model.onGuide = async (req) => {
      if (req.intro.includes("held")) await gate;
      return { status: "good", say: "Good.", detail: null, adjustments: [] };
    };
    const first = postJson(s, `/v1/sessions/${id}/guide`, tick({ feedback: "held" }));
    await waitFor(() => model.guideCalls().some((c) => c.intro.includes("held")));
    assert.deepEqual(await errorOf(await postJson(s, `/v1/sessions/${id}/guide`, tick())), { status: 409, code: "busy" });
    assert.equal((await postJson(s, `/v1/sessions/${other}/guide`, tick())).status, 200, "a different session is served meanwhile");
    // A running guide does not block plan/refine of the same session either (separate slots).
    assert.equal((await postJson(s, `/v1/sessions/${id}/plan`, { lights: LIGHTS })).status, 200);
    release();
    assert.equal((await first).status, 200);
    assert.equal((await postJson(s, `/v1/sessions/${id}/guide`, tick())).status, 200, "slot released after success");
  });
});

describe("guide: deadline and disconnect", () => {
  test("no answer within the deadline → 504 guide_timeout; the call is aborted; the slot is released", async () => {
    const model = new Gaffer();
    const s = await startServer({ model, limits: { guideTimeoutMs: 300 } });
    try {
      const id = await sessionWithPlan(s);
      let seen: AbortSignal | undefined;
      // Never answers and ignores the signal: the server must still answer on time.
      model.onGuide = (req) => {
        seen = req.signal;
        return new Promise(() => undefined);
      };
      const started = Date.now();
      assert.deepEqual(await errorOf(await postJson(s, `/v1/sessions/${id}/guide`, tick())), { status: 504, code: "guide_timeout" });
      const took = Date.now() - started;
      assert.ok(took >= 250 && took < 2000, `answered after ${took} ms`);
      assert.equal(seen?.aborted, true, "the model call's signal was aborted");
      model.onGuide = () => ({ status: "good", say: "Good.", detail: null, adjustments: [] });
      assert.equal((await postJson(s, `/v1/sessions/${id}/guide`, tick())).status, 200, "the slot was released");
    } finally {
      await s.close();
    }
  });

  test("client disconnect cancels the model call and releases the slot", async () => {
    const model = new Gaffer();
    const s = await startServer({ model });
    try {
      const id = await sessionWithPlan(s);
      let seen: AbortSignal | undefined;
      model.onGuide = (req) => {
        seen = req.signal;
        return new Promise((_, reject) => req.signal?.addEventListener("abort", () => reject(req.signal?.reason)));
      };
      const u = new URL(`/v1/sessions/${id}/guide`, s.base);
      const req = request({ host: u.hostname, port: u.port, path: u.pathname, method: "POST", headers: ownerHeaders({ "content-type": "application/json" }) });
      req.on("error", () => undefined);
      req.end(JSON.stringify(tick()));
      await waitFor(() => seen !== undefined);
      assert.equal(seen?.aborted, false);
      req.destroy();
      await waitFor(() => seen?.aborted === true);
      model.onGuide = () => ({ status: "good", say: "Good.", detail: null, adjustments: [] });
      await waitFor(async () => (await postJson(s, `/v1/sessions/${id}/guide`, tick())).status === 200);
    } finally {
      await s.close();
    }
  });

  test("with the real client: a 429 from the gateway → 502 at once, one attempt, no retry", async () => {
    let hits = 0;
    const gw = createServer((r, res) => {
      r.resume();
      r.on("end", () => {
        hits++;
        res.writeHead(429, { "content-type": "application/json" }).end('{"error":{"type":"rate_limit_error","message":"slow down"}}');
      });
    });
    await new Promise<void>((r) => gw.listen(0, "127.0.0.1", r));
    const gwUrl = `http://127.0.0.1:${(gw.address() as AddressInfo).port}`;
    const guideModel = new AnthropicClient({ baseUrl: gwUrl, apiKey: "k", model: "claude-sonnet-5-5", attemptTimeoutMs: 20_000, totalTimeoutMs: 20_000, maxAttempts: 1, fallbacks: true, log: () => undefined });
    const s = await startServer({ model: new FakeModel(planReply), guideModel });
    try {
      const id = await sessionWithPlan(s);
      const started = Date.now();
      const res = await postJson(s, `/v1/sessions/${id}/guide`, tick());
      assert.deepEqual(await errorOf(res), { status: 502, code: "model_unavailable" });
      assert.ok(Date.now() - started < 1500);
      assert.equal(hits, 1);
    } finally {
      await s.close();
      gw.closeAllConnections();
      await new Promise<void>((r) => gw.close(() => r()));
    }
  });
});
