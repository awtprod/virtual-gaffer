// Anthropic Messages API client over plain fetch (zero dependencies; the gateway speaks the
// Messages API). Structured output via output_config.format, one retry on transient failure,
// a hard deadline per attempt and overall. The API key is only ever placed in a request header.
import { ClientAbortedError, ModelError } from "./errors.ts";

export type ImageInput = { label: string; jpeg: Buffer };

/**
 * How the model thinks. "adaptive" is the default. "between_tools" (Sonnet 5.5) and "disabled"
 * (Haiku 5.5, Opus 5) turn up-front thinking off; Opus 5.5 rejects both, so use a low effort there.
 */
export type ThinkingMode = "adaptive" | "between_tools" | "disabled";

export const THINKING_MODES: readonly ThinkingMode[] = ["adaptive", "between_tools", "disabled"];

/** The cheapest thinking setting each model accepts (at effort high or below). */
export function fastestThinking(model: string): ThinkingMode {
  if (/^claude-sonnet-5-5\b/.test(model)) return "between_tools";
  if (/^claude-haiku-5-5\b/.test(model)) return "disabled";
  return "adaptive"; // Opus 5.5 rejects both off-switches; low effort is its fastest setting
}

export type ModelRequest = {
  system: string;
  /** Text before the images (inventory, look, context). */
  intro: string;
  images: ImageInput[];
  /** Text after the images (the actual ask). */
  ask: string;
  schema: object;
  effort: "low" | "medium" | "high" | "xhigh" | "max";
  maxTokens: number;
  /** Default "adaptive". */
  thinking?: ThinkingMode;
  /** Put a cache breakpoint on the (static) system prompt. */
  cacheSystem?: boolean;
  /** Aborting cancels the HTTP call at once; the call then rejects with `signal.reason`. */
  signal?: AbortSignal;
};

export type ModelUsage = { inputTokens: number; outputTokens: number; cacheReadTokens: number; cacheWriteTokens: number; thinkingTokens?: number };

export type ModelResult = { json: unknown; model: string; ms: number; attempts: number; usage?: ModelUsage };

export interface ModelClient {
  generate(req: ModelRequest): Promise<ModelResult>;
}

export type AnthropicClientOptions = {
  baseUrl: string;
  apiKey: string;
  model: string;
  /** Deadline for one HTTP attempt. */
  attemptTimeoutMs: number;
  /** Deadline for the whole call including the retry. */
  totalTimeoutMs: number;
  /** Send `fallbacks: "default"` (server-side refusal fallback). */
  fallbacks: boolean;
  /** 1 = no retry. Default 2 (one retry on a transient failure). */
  maxAttempts?: number;
  fetchImpl?: typeof fetch;
  log?: (msg: string) => void;
};

const RETRY_MIN_REMAINING_MS = 30_000;
const RETRY_DELAY_MS = 1500;

type ApiResponse = {
  model?: string;
  stop_reason?: string;
  content?: { type?: string; text?: string }[];
  usage?: {
    input_tokens?: number;
    output_tokens?: number;
    cache_read_input_tokens?: number;
    cache_creation_input_tokens?: number;
    output_tokens_details?: { thinking_tokens?: number };
  };
};

export function buildMessagesBody(req: ModelRequest, model: string, fallbacks: boolean): object {
  const content: object[] = [{ type: "text", text: req.intro }];
  for (const img of req.images) {
    content.push({ type: "text", text: img.label });
    content.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data: img.jpeg.toString("base64") } });
  }
  content.push({ type: "text", text: req.ask });
  const body: Record<string, unknown> = {
    model,
    max_tokens: req.maxTokens,
    system: req.cacheSystem ? [{ type: "text", text: req.system, cache_control: { type: "ephemeral" } }] : req.system,
    thinking: { type: req.thinking ?? "adaptive" },
    output_config: { effort: req.effort, format: { type: "json_schema", schema: req.schema } },
    messages: [{ role: "user", content }],
  };
  if (fallbacks) body.fallbacks = "default";
  return body;
}

export class AnthropicClient implements ModelClient {
  private opts: AnthropicClientOptions;
  private fetchImpl: typeof fetch;
  private log: (msg: string) => void;

  constructor(opts: AnthropicClientOptions) {
    this.opts = opts;
    this.fetchImpl = opts.fetchImpl ?? fetch;
    this.log = opts.log ?? ((m) => console.error(m));
  }

  async generate(req: ModelRequest): Promise<ModelResult> {
    const started = Date.now();
    const body = JSON.stringify(buildMessagesBody(req, this.opts.model, this.opts.fallbacks));
    const maxAttempts = this.opts.maxAttempts ?? 2;
    let lastErr: ModelError | undefined;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      const remaining = this.opts.totalTimeoutMs - (Date.now() - started);
      try {
        const res = await this.attempt(body, Math.min(this.opts.attemptTimeoutMs, remaining), req.signal);
        return { ...res, ms: Date.now() - started, attempts: attempt };
      } catch (err) {
        if (!(err instanceof ModelError)) throw err;
        lastErr = err;
        this.log(`llm: ${this.opts.model} attempt ${attempt} failed (${err.retryable ? "transient" : "permanent"}): ${err.message}`);
        if (!err.retryable || attempt === maxAttempts) break;
        if (this.opts.totalTimeoutMs - (Date.now() - started) < RETRY_MIN_REMAINING_MS + RETRY_DELAY_MS) break;
        await new Promise((r) => setTimeout(r, RETRY_DELAY_MS));
      }
    }
    throw lastErr ?? new ModelError("model call did not run", false);
  }

  private async attempt(body: string, timeoutMs: number, callerSignal: AbortSignal | undefined): Promise<{ json: unknown; model: string; usage?: ModelUsage }> {
    const headers: Record<string, string> = {
      "content-type": "application/json",
      "anthropic-version": "2026-10-21",
      "x-api-key": this.opts.apiKey,
    };
    if (this.opts.fallbacks) headers["anthropic-beta"] = "server-side-fallback-2026-07-01";
    callerSignal?.throwIfAborted();
    const timeout = AbortSignal.timeout(timeoutMs);
    const signal = callerSignal ? AbortSignal.any([timeout, callerSignal]) : timeout;
    let res: Response;
    let raw: string;
    try {
      res = await this.fetchImpl(`${this.opts.baseUrl.replace(/\/+$/, "")}/v1/messages`, { method: "POST", headers, body, signal });
      raw = await res.text();
    } catch (err) {
      // The caller gave up (client gone, its own deadline): surface its reason, never retry.
      if (callerSignal?.aborted) throw callerSignal.reason ?? new ClientAbortedError();
      const e = err as Error;
      const timedOut = e.name === "TimeoutError" || e.name === "AbortError";
      throw new ModelError(timedOut ? `no answer within ${timeoutMs} ms` : `request failed: ${e.message}`, true);
    }
    if (!res.ok) {
      const transient = res.status === 408 || res.status === 429 || res.status >= 500;
      throw new ModelError(`gateway answered ${res.status}: ${errorMessage(raw)}`, transient);
    }
    let parsed: ApiResponse;
    try {
      parsed = JSON.parse(raw) as ApiResponse;
    } catch {
      throw new ModelError("gateway returned a non-JSON body", true);
    }
    if (parsed.stop_reason === "refusal") throw new ModelError("the model declined the request", false);
    if (parsed.stop_reason === "max_tokens") throw new ModelError("the model ran out of output tokens", false);
    const text = (parsed.content ?? [])
      .filter((b) => b.type === "text" && typeof b.text === "string")
      .map((b) => b.text)
      .join("");
    const u = parsed.usage;
    const usage: ModelUsage | undefined = u
      ? {
          inputTokens: u.input_tokens ?? 0,
          outputTokens: u.output_tokens ?? 0,
          cacheReadTokens: u.cache_read_input_tokens ?? 0,
          cacheWriteTokens: u.cache_creation_input_tokens ?? 0,
          ...(u.output_tokens_details?.thinking_tokens !== undefined ? { thinkingTokens: u.output_tokens_details.thinking_tokens } : {}),
        }
      : undefined;
    try {
      return { json: JSON.parse(text), model: parsed.model ?? this.opts.model, ...(usage ? { usage } : {}) };
    } catch {
      throw new ModelError(`model reply was not JSON (stop_reason ${parsed.stop_reason ?? "unknown"})`, true);
    }
  }
}

function errorMessage(raw: string): string {
  try {
    const j = JSON.parse(raw) as { error?: { message?: string; type?: string } };
    const m = j.error?.message ?? j.error?.type;
    if (typeof m === "string") return m.slice(0, 300);
  } catch {
    // not JSON: fall through to the raw text
  }
  return raw.slice(0, 300);
}
