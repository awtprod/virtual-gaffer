// Entry point: configuration from the environment, then listen on 127.0.0.1 only.
import path from "node:path";
import { GafferApp, VERSION } from "./app.ts";
import { AnthropicClient, THINKING_MODES, fastestThinking } from "./llm.ts";
import type { ModelRequest, ThinkingMode } from "./llm.ts";

function intEnv(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n <= 0) throw new Error(`${name} must be a positive integer`);
  return n;
}

const port = intEnv("GAFFER_PORT", 4196);
const dataDir = path.resolve(process.env.GAFFER_DATA_DIR ?? "./data");
const ownerLogins = (process.env.GAFFER_OWNER_LOGINS ?? "")
  .split(",")
  .map((s) => s.trim())
  .filter(Boolean);
const apiKey = process.env.GAFFER_LLM_API_KEY ?? "";
const model = process.env.GAFFER_LLM_MODEL || "claude-opus-5-5";
const baseUrl = process.env.GAFFER_LLM_BASE_URL || "http://127.0.0.1:8317";
const fallbacks = process.env.GAFFER_LLM_FALLBACKS !== "off";
const guideModel = process.env.GAFFER_GUIDE_MODEL || "claude-sonnet-5-5";
const guideTimeoutMs = intEnv("GAFFER_GUIDE_TIMEOUT_MS", 20_000);

function oneOfEnv<T extends string>(name: string, allowed: readonly T[], fallback: T): T {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return fallback;
  if (!(allowed as readonly string[]).includes(raw)) throw new Error(`${name} must be one of ${allowed.join(", ")}`);
  return raw as T;
}
const guideThinking: ThinkingMode = oneOfEnv("GAFFER_GUIDE_THINKING", THINKING_MODES, fastestThinking(guideModel));
const guideEffort: ModelRequest["effort"] = oneOfEnv("GAFFER_GUIDE_EFFORT", ["low", "medium", "high"] as const, "low");

if (apiKey === "") console.error("warning: GAFFER_LLM_API_KEY is empty; plan/refine will fail with 502");
if (ownerLogins.length === 0) console.error("warning: GAFFER_OWNER_LOGINS is empty; only local loopback callers are served");

const app = new GafferApp({
  dataDir,
  ownerLogins,
  model: new AnthropicClient({
    baseUrl,
    apiKey,
    model,
    attemptTimeoutMs: intEnv("GAFFER_LLM_TIMEOUT_MS", 150_000),
    totalTimeoutMs: intEnv("GAFFER_LLM_TOTAL_TIMEOUT_MS", 240_000),
    fallbacks,
  }),
  // The live guide: a fast model, one attempt (the next tick is the retry), the tick's deadline.
  guideModel: new AnthropicClient({
    baseUrl,
    apiKey,
    model: guideModel,
    attemptTimeoutMs: guideTimeoutMs,
    totalTimeoutMs: guideTimeoutMs,
    maxAttempts: 1,
    fallbacks,
  }),
  guideCall: { thinking: guideThinking, effort: guideEffort, cacheSystem: process.env.GAFFER_GUIDE_CACHE !== "off" },
  limits: { guideTimeoutMs },
});

await app.init();
const server = app.createServer();
server.listen(port, "127.0.0.1", () => {
  console.error(`virtual-gaffer ${VERSION} listening on 127.0.0.1:${port}, data ${dataDir}, model ${model}, guide ${guideModel} (thinking ${guideThinking}, effort ${guideEffort}), owners ${ownerLogins.length}`);
});

let stopping = false;
const shutdown = (signal: string) => {
  if (stopping) return;
  stopping = true;
  console.error(`${signal}: shutting down`);
  server.close((err) => {
    if (err) console.error(`close: ${err.message}`);
    process.exit(err ? 1 : 0);
  });
  // Model calls can run for minutes; don't hang the stop forever.
  setTimeout(() => process.exit(0), 10_000).unref();
  server.closeIdleConnections();
};
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));
