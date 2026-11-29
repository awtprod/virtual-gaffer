import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { request } from "node:http";
import path from "node:path";
import { after, before, describe, test } from "node:test";
import { isAuthorized } from "../src/app.ts";
import { FakeModel, LIGHTS, OWNER, json, makeFixtures, ownerHeaders, startServer } from "./helpers.ts";
import type { TestServer } from "./helpers.ts";

let fixtures: Awaited<ReturnType<typeof makeFixtures>>;
before(async () => {
  fixtures = await makeFixtures();
});
after(async () => {
  await fixtures.cleanup();
});

const planReply = () => ({
  lookTitle: "Moody interview",
  summary: "Warm key, teal background.",
  placements: [
    {
      lightId: LIGHTS[2].id,
      role: "key",
      position: "Camera-left, 45° off axis, 4 ft, 1 ft above eye level, aimed at the far cheek.",
      modifier: "softbox",
      map: { x: -0.6, y: -0.4, aimDeg: 56 },
      setting: { lightId: LIGHTS[2].id, power: true, mode: "cct", brightness: 60, cctK: 3200, gm: 0, hue: null, saturation: null },
    },
    { lightId: "not-a-light", role: "fill", position: "x", modifier: null, map: null, setting: { power: true, mode: "cct", brightness: 5, cctK: 4000 } },
  ],
  steps: ["Turn off the overheads."],
  camera: null,
  cameraNote: null,
  alternatives: [{ title: "Bright corporate", description: "Soft frontal key, 2:1." }],
  warnings: [],
});

async function createSession(s: TestServer, body: unknown = { name: "Test", lights: LIGHTS }): Promise<any> {
  const res = await fetch(`${s.base}/v1/sessions`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify(body) });
  assert.equal(res.status, 201);
  return json(res);
}

async function upload(s: TestServer, sessionId: string, file: string, kind: string, type: string, source = "phone"): Promise<Response> {
  return fetch(`${s.base}/v1/sessions/${sessionId}/media?kind=${kind}&source=${source}`, {
    method: "POST",
    headers: ownerHeaders({ "content-type": type }),
    body: await readFile(file),
  });
}

describe("auth", () => {
  let s: TestServer;
  before(async () => {
    s = await startServer({ model: new FakeModel(planReply) });
  });
  after(() => s.close());

  test("owner login via tailscale serve (with X-Forwarded-For) → 200", async () => {
    const res = await fetch(`${s.base}/v1/sessions`, { headers: ownerHeaders() });
    assert.equal(res.status, 200);
  });
  test("owner login matching is case-insensitive", async () => {
    const res = await fetch(`${s.base}/v1/sessions`, { headers: ownerHeaders({ "tailscale-user-login": OWNER.toUpperCase() }) });
    assert.equal(res.status, 200);
  });
  test("wrong login via tailscale serve → 403", async () => {
    const res = await fetch(`${s.base}/v1/sessions`, { headers: { "tailscale-user-login": "someone@else.com", "x-forwarded-for": "100.64.0.9" } });
    assert.equal(res.status, 403);
    assert.equal((await json(res)).error.code, "forbidden");
  });
  test("no login but X-Forwarded-For (tailnet caller without identity) → 403", async () => {
    const res = await fetch(`${s.base}/v1/sessions`, { headers: { "x-forwarded-for": "100.64.0.9" } });
    assert.equal(res.status, 403);
  });
  test("loopback without X-Forwarded-For → 200", async () => {
    const res = await fetch(`${s.base}/v1/sessions`);
    assert.equal(res.status, 200);
  });
  test("/health needs no auth", async () => {
    const res = await fetch(`${s.base}/health`, { headers: { "x-forwarded-for": "100.64.0.9" } });
    assert.deepEqual(await json(res), { ok: true, version: "0.1.0" });
  });
  test("non-loopback peer without login → refused; with owner login → allowed", () => {
    assert.equal(isAuthorized({}, "100.64.0.9", [OWNER]), false);
    assert.equal(isAuthorized({}, "127.0.0.1", [OWNER]), true);
    assert.equal(isAuthorized({}, "::1", [OWNER]), true);
    assert.equal(isAuthorized({ "tailscale-user-login": OWNER }, "100.64.0.9", [OWNER]), true);
    assert.equal(isAuthorized({ "tailscale-user-login": "" }, "100.64.0.9", [""]), false, "empty login never matches");
    assert.equal(isAuthorized({ "tailscale-user-login": OWNER }, "100.64.0.9", []), false);
  });
});

describe("sessions and validation", () => {
  let s: TestServer;
  before(async () => {
    s = await startServer({ model: new FakeModel(planReply) });
  });
  after(() => s.close());

  test("create returns the session; get and list return it", async () => {
    const created = await createSession(s, { name: " Kitchen ", look: "noir", lights: LIGHTS, extra: "ignored" });
    assert.equal(created.name, "Kitchen");
    assert.equal(created.look, "noir");
    assert.deepEqual(created.media, []);
    assert.deepEqual(created.refinements, []);
    assert.equal("plan" in created, false);
    const got = await json(await fetch(`${s.base}/v1/sessions/${created.id}`, { headers: ownerHeaders() }));
    assert.deepEqual(got, created);
    const list = await json(await fetch(`${s.base}/v1/sessions`, { headers: ownerHeaders() }));
    assert.deepEqual(list.sessions[0], { id: created.id, createdAt: created.createdAt, name: "Kitchen", look: "noir" });
  });

  test("list is capped at 50, newest first", async () => {
    for (let i = 0; i < 52; i++) await createSession(s, { lights: [] });
    const list = await json(await fetch(`${s.base}/v1/sessions`, { headers: ownerHeaders() }));
    assert.equal(list.sessions.length, 50);
    const times = list.sessions.map((x: any) => x.createdAt);
    assert.deepEqual(times, [...times].sort().reverse());
  });

  const bad: [string, unknown][] = [
    ["absent body", undefined],
    ["array body", []],
    ["missing lights", { name: "x" }],
    ["lights not array", { lights: {} }],
    ["light missing id", { lights: [{ ...LIGHTS[0], id: undefined }] }],
    ["bad kind", { lights: [{ ...LIGHTS[0], kind: "laser" }] }],
    ["cct min > max", { lights: [{ ...LIGHTS[0], cctMinK: 6000, cctMaxK: 3000 }] }],
    ["non-integer cct", { lights: [{ ...LIGHTS[0], cctMinK: 3200.5 }] }],
    ["duplicate ids", { lights: [LIGHTS[0], LIGHTS[0]] }],
    ["too many lights", { lights: Array.from({ length: 25 }, (_, i) => ({ ...LIGHTS[0], id: `l${i}` })) }],
    ["name not string", { name: 5, lights: [] }],
    ["look too long", { look: "x".repeat(2001), lights: [] }],
  ];
  for (const [name, body] of bad) {
    test(`create rejects ${name} with 400`, async () => {
      const res = await fetch(`${s.base}/v1/sessions`, {
        method: "POST",
        headers: ownerHeaders({ "content-type": "application/json" }),
        body: body === undefined ? undefined : JSON.stringify(body),
      });
      assert.equal(res.status, 400);
      assert.match((await json(res)).error.code, /^invalid_(request|json)$/);
    });
  }

  test("malformed JSON → 400 invalid_json; wrong content type → 415; oversize → 413", async () => {
    const r1 = await fetch(`${s.base}/v1/sessions`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: "{nope" });
    assert.equal((await json(r1)).error.code, "invalid_json");
    const r2 = await fetch(`${s.base}/v1/sessions`, { method: "POST", headers: ownerHeaders({ "content-type": "text/plain" }), body: "{}" });
    assert.equal(r2.status, 415);
    const r3 = await fetch(`${s.base}/v1/sessions`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify({ lights: [], name: "x".repeat(300_000) }) });
    assert.equal(r3.status, 413);
    const r4 = await chunkedUpload(s, "/v1/sessions", "application/json", 64 * 1024, 8);
    assert.equal(r4.status, 413, "chunked JSON over the cap is refused while streaming, and the 413 still arrives");
  });

  test("unknown session → 404 (also for non-UUID ids); unknown route → 404; wrong method → 405", async () => {
    for (const id of ["00000000-0000-4000-8000-000000000000", "..%2F..%2Fetc", "nope"]) {
      const res = await fetch(`${s.base}/v1/sessions/${id}`, { headers: ownerHeaders() });
      assert.equal(res.status, 404);
      assert.equal((await json(res)).error.code, "unknown_session");
    }
    assert.equal((await fetch(`${s.base}/v1/nothing`, { headers: ownerHeaders() })).status, 404);
    const del = await fetch(`${s.base}/v1/sessions`, { method: "DELETE", headers: ownerHeaders() });
    assert.equal(del.status, 405);
  });
});

describe("media", () => {
  let s: TestServer;
  before(async () => {
    s = await startServer({ model: new FakeModel(planReply), limits: { photoBytes: 2 * 1024 * 1024 } });
  });
  after(() => s.close());

  test("photo upload is normalised to a JPEG with long edge ≤ 1568", async () => {
    const session = await createSession(s);
    const res = await upload(s, session.id, fixtures.jpg, "photo", "image/jpeg");
    assert.equal(res.status, 201);
    const media = await json(res);
    assert.equal(media.kind, "photo");
    assert.equal(media.frames, 1);
    const img = await fetch(`${s.base}/v1/sessions/${session.id}/media/${media.id}`, { headers: ownerHeaders() });
    assert.equal(img.headers.get("content-type"), "image/jpeg");
    const bytes = Buffer.from(await img.arrayBuffer());
    assert.equal(bytes[0], 0xff);
    assert.equal(bytes[1], 0xd8);
    const dims = jpegSize(bytes);
    assert.equal(Math.max(dims.w, dims.h), 1568);
    assert.equal(dims.w, 1568);
    assert.equal(dims.h, 1045);
  });

  test("PNG is accepted and stays at its size when already small", async () => {
    const session = await createSession(s);
    const res = await upload(s, session.id, fixtures.png, "frame", "image/png");
    assert.equal(res.status, 201);
    const media = await json(res);
    const bytes = Buffer.from(await (await fetch(`${s.base}/v1/sessions/${session.id}/media/${media.id}`, { headers: ownerHeaders() })).arrayBuffer());
    assert.deepEqual(jpegSize(bytes), { w: 800, h: 1200 });
  });

  test("video → 8 frames kept, the original video deleted, tmp empty", async () => {
    const session = await createSession(s);
    const res = await upload(s, session.id, fixtures.mp4, "video", "video/mp4");
    assert.equal(res.status, 201);
    const media = await json(res);
    assert.equal(media.frames, 8);
    const files = await readdir(path.join(s.dataDir, "media", session.id));
    assert.equal(files.length, 8);
    assert.ok(files.every((f) => f.endsWith(".jpg")));
    assert.deepEqual(await readdir(path.join(s.dataDir, "tmp")), []);
  });

  test("upload over the limit with Content-Length → 413 before reading", async () => {
    const session = await createSession(s);
    const res = await fetch(`${s.base}/v1/sessions/${session.id}/media?kind=photo`, {
      method: "POST",
      headers: ownerHeaders({ "content-type": "image/jpeg" }),
      body: Buffer.alloc(3 * 1024 * 1024),
    });
    assert.equal(res.status, 413);
    assert.equal((await json(res)).error.code, "too_large");
  });

  test("chunked upload (no Content-Length) over the limit → 413 while streaming, partial file removed", async () => {
    const session = await createSession(s);
    const { status, body } = await chunkedUpload(s, `/v1/sessions/${session.id}/media?kind=photo`, "image/jpeg", 64 * 1024, 64);
    assert.equal(status, 413);
    assert.equal(JSON.parse(body).error.code, "too_large");
    await waitFor(async () => (await readdir(path.join(s.dataDir, "tmp"))).length === 0);
    assert.deepEqual(await readdir(path.join(s.dataDir, "media", session.id)), []);
    const got = await json(await fetch(`${s.base}/v1/sessions/${session.id}`, { headers: ownerHeaders() }));
    assert.deepEqual(got.media, []);
  });

  test("aborted upload leaves no temp file", async () => {
    const session = await createSession(s);
    await abortedUpload(s, `/v1/sessions/${session.id}/media?kind=photo`);
    await waitFor(async () => (await readdir(path.join(s.dataDir, "tmp"))).length === 0);
  });

  test("bad kind/source → 400; unsupported or mismatched type → 415; undecodable → 422; empty → 400", async () => {
    const session = await createSession(s);
    const post = (q: string, type: string, body: Buffer) =>
      fetch(`${s.base}/v1/sessions/${session.id}/media?${q}`, { method: "POST", headers: ownerHeaders({ "content-type": type }), body: new Uint8Array(body) });
    assert.equal((await post("kind=selfie", "image/jpeg", Buffer.from("x"))).status, 400);
    assert.equal((await post("kind=photo&source=drone", "image/jpeg", Buffer.from("x"))).status, 400);
    assert.equal((await post("kind=photo", "image/gif", Buffer.from("x"))).status, 415);
    assert.equal((await post("kind=photo", "video/mp4", Buffer.from("x"))).status, 415);
    assert.equal((await post("kind=video", "image/jpeg", Buffer.from("x"))).status, 415);
    const garbage = await post("kind=photo", "image/jpeg", Buffer.from("definitely not a jpeg"));
    assert.equal(garbage.status, 422);
    assert.equal((await json(garbage)).error.code, "unreadable_media");
    assert.equal((await post("kind=photo", "image/jpeg", Buffer.alloc(0))).status, 400);
    assert.deepEqual(await readdir(path.join(s.dataDir, "media", session.id)), []);
    assert.deepEqual(await readdir(path.join(s.dataDir, "tmp")), []);
  });

  test("media of another session or unknown id → 404 unknown_media", async () => {
    const a = await createSession(s);
    const b = await createSession(s);
    const media = await json(await upload(s, a.id, fixtures.png, "photo", "image/png"));
    const res = await fetch(`${s.base}/v1/sessions/${b.id}/media/${media.id}`, { headers: ownerHeaders() });
    assert.equal(res.status, 404);
    assert.equal((await json(res)).error.code, "unknown_media");
  });
});

describe("plan and refine", () => {
  let s: TestServer;
  let model: FakeModel;
  before(async () => {
    model = new FakeModel((req) =>
      req.ask.includes("refinement")
        ? {
            assessment: "Key is hot.",
            adjustments: [{ lightId: LIGHTS[2].id, power: true, mode: "cct", brightness: 45, cctK: 9999, gm: null, hue: null, saturation: null }],
            physical: ["Move the key 1 ft back."],
            camera: null,
            done: false,
          }
        : planReply(),
    );
    s = await startServer({ model });
  });
  after(() => s.close());

  const postJson = (url: string, body: unknown) =>
    fetch(`${s.base}${url}`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify(body) });

  test("plan without scout media → 409 no_media (frames don't count)", async () => {
    const session = await createSession(s);
    await upload(s, session.id, fixtures.png, "frame", "image/png");
    const res = await postJson(`/v1/sessions/${session.id}/plan`, { lights: LIGHTS });
    assert.equal(res.status, 409);
    assert.equal((await json(res)).error.code, "no_media");
    assert.equal(model.calls.length, 0);
  });

  test("refine before a plan → 409 no_plan", async () => {
    const session = await createSession(s);
    const frame = await json(await upload(s, session.id, fixtures.png, "frame", "image/png"));
    const res = await postJson(`/v1/sessions/${session.id}/refine`, { frameMediaId: frame.id, lightStates: [] });
    assert.equal(res.status, 409);
    assert.equal((await json(res)).error.code, "no_plan");
  });

  test("full flow: plan is clamped and stored; refine needs a frame from this session", async () => {
    const session = await createSession(s, { look: "session look", lights: [] });
    await upload(s, session.id, fixtures.jpg, "photo", "image/jpeg");
    await upload(s, session.id, fixtures.mp4, "video", "video/mp4");
    const res = await postJson(`/v1/sessions/${session.id}/plan`, { lights: LIGHTS, notes: "subject wears glasses" });
    assert.equal(res.status, 200);
    const plan = await json(res);
    assert.equal(plan.placements.length, 3);
    // The model placed only the COB (as key); the two panels are filled in as unused, after it.
    assert.deepEqual(plan.placements.map((p: any) => p.lightId), [LIGHTS[2].id, LIGHTS[0].id, LIGHTS[1].id]);
    assert.deepEqual(plan.placements.map((p: any) => p.role), ["key", "unused", "unused"]);
    assert.equal(plan.placements[0].setting.gm, 0);

    const call = model.calls.at(-1)!;
    assert.equal(call.images.length, 9, "1 photo + 8 video frames");
    assert.match(call.images[0].label, /scout photo/);
    assert.match(call.intro, /session look/, "falls back to the session's look");
    assert.match(call.intro, /subject wears glasses/);

    const stored = await json(await fetch(`${s.base}/v1/sessions/${session.id}`, { headers: ownerHeaders() }));
    assert.deepEqual(stored.plan, plan);
    assert.deepEqual(stored.lights, LIGHTS, "plan lights replace the inventory");

    const photoId = stored.media[0].id;
    const r404 = await postJson(`/v1/sessions/${session.id}/refine`, { frameMediaId: photoId, lightStates: [] });
    assert.equal(r404.status, 404, "a photo is not a frame");
    assert.equal((await json(r404)).error.code, "unknown_media");

    const frame = await json(await upload(s, session.id, fixtures.png, "frame", "image/png", "camera"));
    const bad = await postJson(`/v1/sessions/${session.id}/refine`, { frameMediaId: frame.id, lightStates: [{ lightId: LIGHTS[2].id, power: true, mode: "cct", brightness: 101 }] });
    assert.equal(bad.status, 400);

    const ok = await postJson(`/v1/sessions/${session.id}/refine`, {
      frameMediaId: frame.id,
      lightStates: [{ lightId: LIGHTS[2].id, power: true, mode: "cct", brightness: 60, cctK: 3200 }],
      camera: { iso: 800, whiteBalanceK: 4300 },
      feedback: "too bright",
    });
    assert.equal(ok.status, 200);
    const refinement = await json(ok);
    assert.deepEqual(refinement.adjustments, [{ lightId: LIGHTS[2].id, power: true, mode: "cct", brightness: 45, cctK: 6500 }]);
    const rcall = model.calls.at(-1)!;
    assert.match(rcall.images[0].label, /frame to judge/);
    assert.match(rcall.intro, /too bright/);
    assert.match(rcall.intro, /frame to judge \(taken with the cinema camera\)/);
    assert.match(rcall.intro, /Blackmagic camera settings, read from the camera, separately from the frame/);
    const after = await json(await fetch(`${s.base}/v1/sessions/${session.id}`, { headers: ownerHeaders() }));
    assert.equal(after.refinements.length, 1);
    assert.deepEqual(after.refinements[0], refinement);
  });

  test("refine says where the frame came from, when it was taken, and that camera settings were read separately", async () => {
    const session = await createSession(s, { lights: [] });
    await upload(s, session.id, fixtures.jpg, "photo", "image/jpeg");
    assert.equal((await postJson(`/v1/sessions/${session.id}/plan`, { lights: LIGHTS })).status, 200);
    const refineWith = async (frameId: string, extra: Record<string, unknown>) => {
      const res = await postJson(`/v1/sessions/${session.id}/refine`, { frameMediaId: frameId, lightStates: [], ...extra });
      assert.equal(res.status, 200);
      return model.calls.at(-1)!.intro;
    };

    // A photo picked from the library: uploaded without a source, so nobody claims it was the phone.
    const picked = await json(await fetch(`${s.base}/v1/sessions/${session.id}/media?kind=frame`, {
      method: "POST",
      headers: ownerHeaders({ "content-type": "image/jpeg" }),
      body: await readFile(fixtures.jpg),
    }));
    const lib = await refineWith(picked.id, { camera: { iso: 1600 }, cameraReadAt: "2026-11-29T12:00:05Z" });
    assert.match(lib, /imported from the photo library: which camera took it, and when, is not known/);
    assert.doesNotMatch(lib, /iPhone camera/);
    assert.match(lib, /read from the camera at 2026-11-29T12:00:05\.000Z, separately from the frame/);
    assert.match(lib, /"iso":1600/);

    // A phone capture with both times: the gap is stated.
    const phone = await json(await upload(s, session.id, fixtures.jpg, "frame", "image/jpeg", "phone"));
    const cap = await refineWith(phone.id, { camera: { iso: 800 }, frameCapturedAt: "2026-11-29T12:00:00Z", cameraReadAt: "2026-11-29T12:00:42Z" });
    assert.match(cap, /taken with the iPhone camera in the app, with auto exposure and auto white balance, captured at 2026-11-29T12:00:00\.000Z/);
    assert.match(cap, /\(42 s after the frame was captured\)/);

    // No camera settings: no camera line at all.
    assert.doesNotMatch(await refineWith(phone.id, {}), /Blackmagic camera settings/);

    for (const bad of [{ frameCapturedAt: "yesterday" }, { cameraReadAt: 5 }]) {
      const res = await postJson(`/v1/sessions/${session.id}/refine`, { frameMediaId: phone.id, lightStates: [], ...bad });
      assert.equal(res.status, 400, JSON.stringify(bad));
    }
  });

  test("plan labels say which camera took each scout photo or video, and an omitted source stays unknown", async () => {
    const session = await createSession(s, { lights: [] });
    const raw = async (file: string, kind: string, type: string) =>
      fetch(`${s.base}/v1/sessions/${session.id}/media?kind=${kind}`, { method: "POST", headers: ownerHeaders({ "content-type": type }), body: await readFile(file) });
    assert.equal((await upload(s, session.id, fixtures.jpg, "photo", "image/jpeg", "phone")).status, 201);
    assert.equal((await raw(fixtures.jpg, "photo", "image/jpeg")).status, 201, "library photo: no source");
    assert.equal((await upload(s, session.id, fixtures.jpg, "photo", "image/jpeg", "camera")).status, 201);
    assert.equal((await raw(fixtures.mp4, "video", "video/mp4")).status, 201, "library video: no source");

    assert.equal((await postJson(`/v1/sessions/${session.id}/plan`, { lights: LIGHTS })).status, 200);
    const labels = model.calls.at(-1)!.images.map((i: { label: string }) => i.label);
    assert.match(labels[0], /^Image 1: scout photo, taken with the iPhone camera in the app\.$/);
    assert.match(labels[1], /^Image 2: scout photo, source not stated by the app \(for example picked from the photo library\): which camera took it is not known\.$/);
    assert.match(labels[2], /^Image 3: scout photo, taken with the cinema camera\.$/);
    const videoLabels = labels.slice(3);
    assert.ok(videoLabels.length > 0);
    for (const l of videoLabels) assert.match(l, /from scouting video 1, source not stated by the app \(for example picked from the photo library\): which camera recorded it is not known\.$/);
    for (const l of [labels[1], ...videoLabels]) assert.doesNotMatch(l, /phone|iPhone/, "an unknown source is never called the phone");
    assert.match(model.calls.at(-1)!.intro, /which camera took it when the app knows; when it does not, do not assume one/);
  });

  test("a scout video recorded in the app is labelled as the phone's", async () => {
    const session = await createSession(s, { lights: [] });
    assert.equal((await upload(s, session.id, fixtures.mp4, "video", "video/mp4", "phone")).status, 201);
    assert.equal((await postJson(`/v1/sessions/${session.id}/plan`, { lights: LIGHTS })).status, 200);
    for (const i of model.calls.at(-1)!.images) assert.match(i.label, /from scouting video 1, recorded with the iPhone camera in the app\.$/);
  });

  test("plan with an empty lights list is allowed (advice only)", async () => {
    const session = await createSession(s);
    await upload(s, session.id, fixtures.png, "photo", "image/png");
    const res = await postJson(`/v1/sessions/${session.id}/plan`, { lights: [] });
    assert.equal(res.status, 200);
    assert.deepEqual((await json(res)).placements, []);
  });

  test("model failure → 502 model_unavailable, nothing stored", async () => {
    const failing = await startServer({
      model: {
        generate: async () => {
          const { ModelError } = await import("../src/errors.ts");
          throw new ModelError("gateway answered 503", true);
        },
      },
    });
    try {
      const session = await createSession(failing);
      await upload(failing, session.id, fixtures.png, "photo", "image/png");
      const res = await fetch(`${failing.base}/v1/sessions/${session.id}/plan`, { method: "POST", headers: ownerHeaders({ "content-type": "application/json" }), body: JSON.stringify({ lights: LIGHTS }) });
      assert.equal(res.status, 502);
      assert.equal((await json(res)).error.code, "model_unavailable");
      const stored = await json(await fetch(`${failing.base}/v1/sessions/${session.id}`, { headers: ownerHeaders() }));
      assert.equal("plan" in stored, false);
    } finally {
      await failing.close();
    }
  });

  test("a second plan while one is running → 409 busy; the first still completes and is stored", async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    const slow = await startServer({ model: new FakeModel(async () => (await gate, planReply())) });
    try {
      const session = await createSession(slow);
      await upload(slow, session.id, fixtures.png, "photo", "image/png");
      const body = JSON.stringify({ lights: LIGHTS });
      const headers = ownerHeaders({ "content-type": "application/json" });
      const first = fetch(`${slow.base}/v1/sessions/${session.id}/plan`, { method: "POST", headers, body });
      await new Promise((r) => setTimeout(r, 100));
      const second = await fetch(`${slow.base}/v1/sessions/${session.id}/plan`, { method: "POST", headers, body });
      assert.equal(second.status, 409);
      assert.equal((await json(second)).error.code, "busy");
      release();
      assert.equal((await first).status, 200);
    } finally {
      await slow.close();
    }
  });
});

// --- helpers -----------------------------------------------------------------------------

function jpegSize(buf: Buffer): { w: number; h: number } {
  let i = 2;
  while (i < buf.length) {
    if (buf[i] !== 0xff) throw new Error("bad JPEG marker");
    const marker = buf[i + 1];
    const len = buf.readUInt16BE(i + 2);
    if (marker >= 0xc0 && marker <= 0xc3) return { h: buf.readUInt16BE(i + 5), w: buf.readUInt16BE(i + 7) };
    i += 2 + len;
  }
  throw new Error("no SOF marker");
}

async function waitFor(cond: () => Promise<boolean>, ms = 3000): Promise<void> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await cond()) return;
    await new Promise((r) => setTimeout(r, 25));
  }
  assert.fail("condition not met in time");
}

function chunkedUpload(s: TestServer, url: string, type: string, chunkSize: number, chunks: number): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const u = new URL(url, s.base);
    const req = request({ host: u.hostname, port: u.port, path: u.pathname + u.search, method: "POST", headers: ownerHeaders({ "content-type": type }) }, (res) => {
      let body = "";
      res.on("data", (d) => (body += d));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body }));
      res.on("error", reject);
    });
    req.on("error", () => undefined); // the server closes the socket after the 413; the response is what we assert on
    let sent = 0;
    const pump = () => {
      while (sent < chunks) {
        sent++;
        if (!req.write(Buffer.alloc(chunkSize, 1))) return void req.once("drain", pump);
      }
      req.end();
    };
    pump();
  });
}

function abortedUpload(s: TestServer, url: string): Promise<void> {
  return new Promise((resolve) => {
    const u = new URL(url, s.base);
    const req = request({ host: u.hostname, port: u.port, path: u.pathname + u.search, method: "POST", headers: ownerHeaders({ "content-type": "image/jpeg", "content-length": "1000000" }) });
    req.on("error", () => resolve());
    req.on("close", () => resolve());
    req.write(Buffer.alloc(100_000, 1), () => setTimeout(() => req.destroy(), 50));
  });
}
