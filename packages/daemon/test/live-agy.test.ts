import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { DaemonMessage, generateIdentityKeyPair, parsePairingUri } from "@kiteon/protocol";
import { DaemonCore, DEFAULT_AGY_ENGINE, KiteonNodeClient, KiteonWsServer } from "../src/index.js";

const LIVE_ENABLED = process.env.KITEON_LIVE_AGY === "1";

test("Live E2EE end-to-end smoke test against local agy acp", { skip: !LIVE_ENABLED, timeout: 90_000 }, async () => {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-live-data-"));
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-live-ws-"));
  const core = new DaemonCore({
    dataDir,
    daemonName: "Live Smoke Host",
    engines: [DEFAULT_AGY_ENGINE],
    defaultEngineId: "agy",
  });
  const server = new KiteonWsServer(core, { host: "127.0.0.1", port: 0 });
  try {
    const addr = await server.start();
    const wsUrl = `ws://127.0.0.1:${addr.port}${addr.wsPath}`;
    const pairUri = core.issuePairingToken(60_000).buildUri(wsUrl);
    const parsed = parsePairingUri(pairUri);

    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "live-smoke-client",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    await client.connect();

    const createRes = await client.request({ type: "create_thread", cwd: wsDir, engineId: "agy" });
    assert.equal(createRes.ok, true, `create_thread failed: ${JSON.stringify(createRes.error)}`);
    const threadId = (createRes.result!.thread as { threadId: string }).threadId;

    await client.request({ type: "subscribe_thread", threadId, afterSeq: 0 });

    const chunks: string[] = [];
    const donePromise = new Promise<string>((resolve, reject) => {
      const t = setTimeout(() => reject(new Error("Live agy prompt timed out")), 60_000);
      client.on("message", (m: DaemonMessage) => {
        if (m.type === "event") {
          if (m.event.kind === "message_chunk" && typeof m.event.payload.text === "string") {
            chunks.push(m.event.payload.text);
          } else if (m.event.kind === "turn_completed") {
            clearTimeout(t);
            resolve(String(m.event.payload.stopReason ?? ""));
          } else if (m.event.kind === "error") {
            clearTimeout(t);
            reject(new Error(`Turn error: ${JSON.stringify(m.event.payload)}`));
          }
        }
      });
    });

    const promptRes = await client.request({
      type: "send_prompt",
      threadId,
      text: "Compute 19 * 21 and reply with the number only. Do not call any tools.",
    });
    assert.equal(promptRes.ok, true);

    const stopReason = await donePromise;
    assert.equal(stopReason, "end_turn");
    const fullText = chunks.join("");
    assert.match(fullText, /399/);

    await client.close();
  } finally {
    await server.close();
    await core.shutdown();
    fs.rmSync(dataDir, { recursive: true, force: true });
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
});
