import { mkdtemp, rm } from "node:fs/promises";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { GafferApp } from "../src/app.ts";
import type { AppOptions } from "../src/app.ts";
import { runProcess } from "../src/media.ts";
import type { ModelClient, ModelRequest, ModelResult } from "../src/llm.ts";
import type { Light } from "../src/types.ts";

export const OWNER = "owner@example.com";

export const LIGHTS: Light[] = [
  { id: "11111111-1111-4111-8111-111111111111", name: "Panel A", model: "RGB660 PRO", kind: "panel", rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600 },
  { id: "22222222-2222-4222-8222-222222222222", name: "Panel B", model: "RGB660 PRO", kind: "panel", rgb: true, gm: false, cctMinK: 3200, cctMaxK: 5600 },
  { id: "33333333-3333-4333-8333-333333333333", name: "COB", model: "CB60 RGB", kind: "cob", rgb: true, gm: true, cctMinK: 2700, cctMaxK: 6500 },
];

/** A model stand-in: records requests, answers with whatever `reply` returns. */
export class FakeModel implements ModelClient {
  calls: ModelRequest[] = [];
  reply: (req: ModelRequest) => unknown | Promise<unknown>;

  constructor(reply: (req: ModelRequest) => unknown | Promise<unknown>) {
    this.reply = reply;
  }

  async generate(req: ModelRequest): Promise<ModelResult> {
    this.calls.push(req);
    return { json: await this.reply(req), model: "fake", ms: 1, attempts: 1 };
  }
}

export type TestServer = {
  base: string;
  app: GafferApp;
  dataDir: string;
  close: () => Promise<void>;
};

export async function startServer(opts: Partial<AppOptions> & { model: ModelClient }): Promise<TestServer> {
  const dataDir = await mkdtemp(path.join(os.tmpdir(), "vg-test-"));
  const app = new GafferApp({ dataDir, ownerLogins: [OWNER], log: () => undefined, ...opts });
  await app.init();
  const server = app.createServer();
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const { port } = server.address() as AddressInfo;
  return {
    base: `http://127.0.0.1:${port}`,
    app,
    dataDir,
    close: async () => {
      server.closeAllConnections();
      await new Promise<void>((r) => server.close(() => r()));
      await rm(dataDir, { recursive: true, force: true });
    },
  };
}

/** Synthetic media for unit tests (the live run uses real photographs). */
export async function makeFixtures(): Promise<{ dir: string; jpg: string; png: string; mp4: string; cleanup: () => Promise<void> }> {
  const dir = await mkdtemp(path.join(os.tmpdir(), "vg-fixtures-"));
  const jpg = path.join(dir, "room.jpg");
  const png = path.join(dir, "room.png");
  const mp4 = path.join(dir, "walk.mp4");
  const ff = async (args: string[]) => {
    const r = await runProcess("/usr/bin/ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", ...args], 60_000);
    if (r.code !== 0) throw new Error(`fixture ffmpeg failed: ${r.stderr}`);
  };
  await ff(["-f", "lavfi", "-i", "testsrc2=size=3000x2000:rate=1", "-frames:v", "1", jpg]);
  await ff(["-f", "lavfi", "-i", "testsrc2=size=800x1200:rate=1", "-frames:v", "1", png]);
  await ff(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=10", "-t", "3", "-pix_fmt", "yuv420p", mp4]);
  return { dir, jpg, png, mp4, cleanup: () => rm(dir, { recursive: true, force: true }) };
}

export function ownerHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return { "tailscale-user-login": OWNER, "x-forwarded-for": "100.64.0.2", ...extra };
}

export async function json(res: Response): Promise<any> {
  return JSON.parse(await res.text());
}
