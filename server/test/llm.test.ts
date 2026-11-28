import assert from "node:assert/strict";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { test } from "node:test";
import { ModelError } from "../src/errors.ts";
import { AnthropicClient, buildMessagesBody, fastestThinking } from "../src/llm.ts";
import type { ModelRequest } from "../src/llm.ts";

const req: ModelRequest = {
  system: "sys",
  intro: "intro",
  images: [{ label: "Image 1", jpeg: Buffer.from([0xff, 0xd8, 0xff, 0xd9]) }],
  ask: "ask",
  schema: { type: "object" },
  effort: "high",
  maxTokens: 1000,
};

const okBody = (obj: unknown) => JSON.stringify({ model: "claude-opus-5-5", stop_reason: "end_turn", content: [{ type: "text", text: JSON.stringify(obj) }] });

/** A fake gateway that answers each call from a script. */
async function gateway(script: ((body: any, headers: Record<string, unknown>) => { status: number; body: string; delayMs?: number })[]) {
  const seen: { body: any; headers: Record<string, unknown> }[] = [];
  const server = createServer((r, res) => {
    let raw = "";
    r.on("data", (d) => (raw += d));
    r.on("end", () => {
      // Other processes on a dev host may probe open localhost ports: only count real API calls.
      if (r.method !== "POST" || r.url !== "/v1/messages") {
        res.writeHead(404).end();
        return;
      }
      const body = JSON.parse(raw);
      seen.push({ body, headers: r.headers });
      const step = script[Math.min(seen.length - 1, script.length - 1)](body, r.headers);
      const timer = setTimeout(() => {
        res.writeHead(step.status, { "content-type": "application/json" });
        res.end(step.body);
      }, step.delayMs ?? 0);
      res.on("close", () => clearTimeout(timer));
    });
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  return {
    url,
    seen,
    close: () => {
      server.closeAllConnections();
      return new Promise<void>((r) => server.close(() => r()));
    },
  };
}

const client = (url: string, over: Partial<ConstructorParameters<typeof AnthropicClient>[0]> = {}) =>
  new AnthropicClient({ baseUrl: url, apiKey: "test-key", model: "claude-opus-5-5", attemptTimeoutMs: 5000, totalTimeoutMs: 60_000, fallbacks: true, log: () => undefined, ...over });

test("request shape: system, images before the ask, structured output, adaptive thinking, key in header", async () => {
  const gw = await gateway([() => ({ status: 200, body: okBody({ a: 1 }) })]);
  try {
    const res = await client(gw.url).generate(req);
    assert.deepEqual(res.json, { a: 1 });
    assert.equal(res.attempts, 1);
    const { body, headers } = gw.seen[0];
    assert.equal(headers["x-api-key"], "test-key");
    assert.equal(headers["anthropic-version"], "2026-10-21");
    assert.equal(headers["anthropic-beta"], "server-side-fallback-2026-07-01");
    assert.equal(body.model, "claude-opus-5-5");
    assert.equal(body.system, "sys");
    assert.deepEqual(body.thinking, { type: "adaptive" });
    assert.deepEqual(body.output_config, { effort: "high", format: { type: "json_schema", schema: { type: "object" } } });
    assert.equal(body.fallbacks, "default");
    const types = body.messages[0].content.map((b: any) => b.type);
    assert.deepEqual(types, ["text", "text", "image", "text"]);
    assert.equal(body.messages[0].content[2].source.media_type, "image/jpeg");
    assert.equal(body.messages[0].content[2].source.data, Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64"));
    assert.equal(JSON.stringify(body).includes("test-key"), false, "the key is never in the body");
  } finally {
    await gw.close();
  }
});

test("fallbacks can be switched off", () => {
  const body = buildMessagesBody(req, "claude-sonnet-5-5", false) as Record<string, unknown>;
  assert.equal("fallbacks" in body, false);
});

test("one retry on 529/5xx, then success", async () => {
  const gw = await gateway([() => ({ status: 529, body: '{"error":{"type":"overloaded_error","message":"Overloaded"}}' }), () => ({ status: 200, body: okBody({ ok: true }) })]);
  try {
    const res = await client(gw.url).generate(req);
    assert.deepEqual(res.json, { ok: true });
    assert.equal(res.attempts, 2);
  } finally {
    await gw.close();
  }
});

test("two transient failures → ModelError after exactly two attempts", async () => {
  const gw = await gateway([() => ({ status: 429, body: '{"error":{"message":"rate limited"}}' })]);
  try {
    await assert.rejects(client(gw.url).generate(req), (e: unknown) => e instanceof ModelError && /429/.test(e.message));
    assert.equal(gw.seen.length, 2);
  } finally {
    await gw.close();
  }
});

test("a 400 is not retried", async () => {
  const gw = await gateway([() => ({ status: 400, body: '{"error":{"message":"bad schema"}}' })]);
  try {
    await assert.rejects(client(gw.url).generate(req), (e: unknown) => e instanceof ModelError && !e.retryable && /bad schema/.test(e.message));
    assert.equal(gw.seen.length, 1);
  } finally {
    await gw.close();
  }
});

test("timeout counts as transient and is retried once", async () => {
  const gw = await gateway([() => ({ status: 200, body: okBody({}), delayMs: 2000 })]);
  try {
    const started = Date.now();
    await assert.rejects(client(gw.url, { attemptTimeoutMs: 200, totalTimeoutMs: 60_000 }).generate(req), (e: unknown) => e instanceof ModelError && /no answer within/.test(e.message));
    assert.equal(gw.seen.length, 2);
    assert.ok(Date.now() - started < 5000);
  } finally {
    await gw.close();
  }
});

test("no retry when the overall deadline is nearly used up", async () => {
  const gw = await gateway([() => ({ status: 500, body: "oops" })]);
  try {
    await assert.rejects(client(gw.url, { totalTimeoutMs: 20_000 }).generate(req), ModelError);
    assert.equal(gw.seen.length, 1);
  } finally {
    await gw.close();
  }
});

test("refusal is not retried; non-JSON text is retried", async () => {
  const gw = await gateway([() => ({ status: 200, body: JSON.stringify({ stop_reason: "refusal", content: [] }) })]);
  try {
    await assert.rejects(client(gw.url).generate(req), /declined/);
    assert.equal(gw.seen.length, 1);
  } finally {
    await gw.close();
  }
  const gw2 = await gateway([
    () => ({ status: 200, body: JSON.stringify({ stop_reason: "end_turn", content: [{ type: "text", text: "not json" }] }) }),
    () => ({ status: 200, body: okBody({ fixed: true }) }),
  ]);
  try {
    assert.deepEqual((await client(gw2.url).generate(req)).json, { fixed: true });
  } finally {
    await gw2.close();
  }
});

test("connection refused is a transient ModelError", async () => {
  const gw = await gateway([() => ({ status: 200, body: okBody({}) })]);
  const url = gw.url;
  await gw.close();
  await assert.rejects(client(url).generate(req), (e: unknown) => e instanceof ModelError && e.retryable);
});

test("guide shape: thinking mode and a cached system prompt are sent as asked", () => {
  const body = buildMessagesBody({ ...req, thinking: "between_tools", cacheSystem: true, effort: "low" }, "claude-sonnet-5-5", true) as Record<string, any>;
  assert.deepEqual(body.thinking, { type: "between_tools" });
  assert.deepEqual(body.system, [{ type: "text", text: "sys", cache_control: { type: "ephemeral" } }]);
  assert.equal(body.output_config.effort, "low");
  assert.equal("signal" in body, false);
});

test("fastestThinking: the off-switch each model accepts", () => {
  assert.equal(fastestThinking("claude-sonnet-5-5"), "between_tools");
  assert.equal(fastestThinking("claude-haiku-5-5"), "disabled");
  assert.equal(fastestThinking("claude-opus-5-5"), "adaptive");
});

test("maxAttempts 1: a 529 is not retried", async () => {
  const gw = await gateway([() => ({ status: 529, body: '{"error":{"message":"Overloaded"}}' })]);
  try {
    await assert.rejects(client(gw.url, { maxAttempts: 1 }).generate(req), (e: unknown) => e instanceof ModelError && /529/.test(e.message));
    assert.equal(gw.seen.length, 1);
  } finally {
    await gw.close();
  }
});

test("the caller's signal cancels the HTTP call at once and rejects with its reason, without retry", async () => {
  const gw = await gateway([() => ({ status: 200, body: okBody({}), delayMs: 10_000 })]);
  try {
    const ac = new AbortController();
    const reason = new Error("client went away");
    const started = Date.now();
    const p = client(gw.url).generate({ ...req, signal: ac.signal });
    setTimeout(() => ac.abort(reason), 100);
    await assert.rejects(p, (e: unknown) => e === reason);
    assert.ok(Date.now() - started < 2000);
    assert.equal(gw.seen.length, 1, "an abort is not a transient failure to retry");
    await assert.rejects(client(gw.url).generate({ ...req, signal: ac.signal }), (e: unknown) => e === reason, "an already-aborted signal never sends");
    assert.equal(gw.seen.length, 1);
  } finally {
    await gw.close();
  }
});
