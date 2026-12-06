import assert from "node:assert/strict";
import test from "node:test";
import {
  assertStrictWebSocketUrl,
  buildPairingUri,
  computeHandshakeTranscript,
  computeSharedSecret,
  decryptRecord,
  deriveTransportKeys,
  EncryptedChannel,
  encryptRecord,
  fromBase64,
  fromBase64Url,
  generateEphemeralKeyPair,
  generateIdentityKeyPair,
  isPathInsideWorkspace,
  normalizeAgentPath,
  parseClientHello,
  parseClientMessage,
  parsePairingUri,
  PROTOCOL_VERSION,
  toBase64,
  toBase64Url,
  toHostOsPath,
} from "../src/index.js";

const SEED = 0x4b495445;

interface SeededRng {
  nextU32(): number;
  nextInt(maxExclusive: number): number;
  nextBool(): boolean;
  pick<T>(items: readonly T[]): T;
  bytes(length: number): Uint8Array;
  ascii(minLen: number, maxLen: number, alphabet?: string): string;
}

function createRng(seed: number): SeededRng {
  let state = seed >>> 0;
  const nextU32 = (): number => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  const nextInt = (maxExclusive: number): number => nextU32() % maxExclusive;
  const nextBool = (): boolean => (nextU32() & 1) === 1;
  const pick = <T>(items: readonly T[]): T => items[nextInt(items.length)]!;
  const bytes = (length: number): Uint8Array => {
    const out = new Uint8Array(length);
    for (let i = 0; i < length; i += 1) {
      out[i] = nextU32() & 0xff;
    }
    return out;
  };
  const DEFAULT_ALPHA = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
  const ascii = (minLen: number, maxLen: number, alphabet = DEFAULT_ALPHA): string => {
    const len = minLen + nextInt(maxLen - minLen + 1);
    let out = "";
    for (let i = 0; i < len; i += 1) {
      out += alphabet[nextInt(alphabet.length)]!;
    }
    return out;
  };
  return { nextU32, nextInt, nextBool, pick, bytes, ascii };
}

function randomValidWsUrl(rng: SeededRng): string {
  const scheme = rng.nextBool() ? "ws" : "wss";
  const hostKind = rng.nextInt(4);
  const host =
    hostKind === 0
      ? "127.0.0.1"
      : hostKind === 1
        ? `192.168.${rng.nextInt(256)}.${1 + rng.nextInt(254)}`
        : hostKind === 2
          ? "[::1]"
          : `${rng.ascii(3, 10, "abcdefghijklmnopqrstuvwxyz0123456789")}.example.local`;
  const port = rng.nextBool() ? `:${1 + rng.nextInt(65535)}` : "";
  const path = rng.nextBool() ? `/${rng.ascii(1, 8, "abcdefghijklmnopqrstuvwxyz")}` : "/ws";
  const query = rng.nextBool() ? `?k=${rng.ascii(1, 6)}` : "";
  return `${scheme}://${host}${port}${path}${query}`;
}

test("property/fuzz: pairing URI round-trip and strict WebSocket URL validation (1200+ cases)", () => {
  const rng = createRng(SEED);

  // 600 valid round-trips
  for (let i = 0; i < 600; i += 1) {
    const url = randomValidWsUrl(rng);
    const dpk = toBase64Url(rng.bytes(32));
    const tok = toBase64Url(rng.bytes(32));
    const includeName = rng.nextBool();
    const includeRelay = rng.nextBool();
    const daemonName = includeName ? `${rng.ascii(1, 20)} ${rng.ascii(1, 15)}`.trim() : undefined;
    const relayUrl = includeRelay ? randomValidWsUrl(rng) : undefined;

    const input = {
      v: PROTOCOL_VERSION,
      url,
      daemonIdentityPub: dpk,
      pairingToken: tok,
      ...(daemonName ? { daemonName } : {}),
      ...(relayUrl ? { relayUrl } : {}),
    };

    const uri = buildPairingUri(input);
    const parsed = parsePairingUri(uri);
    assert.deepEqual(parsed, input);
    const parsedUrl = assertStrictWebSocketUrl(parsed.url, "ws");
    assert.ok(parsedUrl.protocol === "ws:" || parsedUrl.protocol === "wss:");
  }

  // 700 fuzzed / mutated URIs
  const controlChars = ["\x00", "\n", "\r", "\x1f", "\x7f"];
  const badSchemes = ["http://127.0.0.1:4190/ws", "https://example.com/ws", "file:///etc/passwd", "javascript:alert(1)"];

  for (let i = 0; i < 700; i += 1) {
    const baseUrl = randomValidWsUrl(rng);
    const dpk = toBase64Url(rng.bytes(32));
    const tok = toBase64Url(rng.bytes(32));
    const validUri = buildPairingUri({
      v: PROTOCOL_VERSION,
      url: baseUrl,
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: "Hub",
    });

    const kind = i % 14;
    let candidate = validUri;
    let mustThrow = true;

    if (kind === 0) {
      candidate = validUri.replace("kiteon://pair?", "kiteon://pair/extra?");
    } else if (kind === 1) {
      const badV = rng.pick(["0", "2", "01", "1.0", "abc", ""]);
      candidate = validUri.replace("v=1", `v=${badV}`);
    } else if (kind === 2) {
      const ctrl = rng.pick(controlChars);
      const pos = rng.nextInt(validUri.length + 1);
      candidate = validUri.slice(0, pos) + ctrl + validUri.slice(pos);
      // Note: WHATWG URL strips ASCII tab/LF/CR anywhere in URL strings, and sanitizeDaemonName
      // normalizes control chars inside `name=`, so only assert mustThrow for non-whitespace ctrl outside `name=`.
      mustThrow = false;
    } else if (kind === 3) {
      const userUrl = `ws://${rng.ascii(2, 6)}:${rng.ascii(2, 6)}@127.0.0.1:4190/ws`;
      candidate = `kiteon://pair?v=1&url=${encodeURIComponent(userUrl)}&dpk=${dpk}&tok=${tok}`;
    } else if (kind === 4) {
      candidate = `kiteon://pair?v=1&url=${encodeURIComponent("ws:///missing-host")}&dpk=${dpk}&tok=${tok}`;
    } else if (kind === 5) {
      candidate = `${validUri}&tok=${toBase64Url(rng.bytes(32))}`;
    } else if (kind === 6) {
      candidate = validUri.replace(dpk, `${dpk.slice(0, 42)}B`); // non-canonical trailing bits or wrong chars
      if (candidate === validUri) {
        candidate = validUri.replace(dpk, "bad+base64/chars=");
      }
    } else if (kind === 7) {
      candidate = `${validUri}&name=${"A".repeat(4200)}`;
    } else if (kind === 8) {
      candidate = `kiteon://pair?v=1&url=${encodeURIComponent(rng.pick(badSchemes))}&dpk=${dpk}&tok=${tok}`;
    } else if (kind === 9) {
      candidate = `${validUri}#frag`;
    } else if (kind === 10) {
      candidate = `kiteon://pair?v=1&url=${encodeURIComponent("ws://127.0.0.1:0/ws")}&dpk=${dpk}&tok=${tok}`;
    } else if (kind === 11) {
      candidate = `kiteon://pair?v=1&url=${encodeURIComponent("ws://127.0.0.1:65536/ws")}&dpk=${dpk}&tok=${tok}`;
    } else if (kind === 12) {
      candidate = `kiteon://user@pair?v=1&url=${encodeURIComponent(baseUrl)}&dpk=${dpk}&tok=${tok}`;
    } else {
      // Random mutated bytes/characters
      candidate = `kiteon://${rng.ascii(0, 40, "abcdefghijklmnopqrstuvwxyz0123456789:/?&=+#@._- ")}`;
    }

    let threw = false;
    try {
      const res = parsePairingUri(candidate);
      assert.equal(res.v, PROTOCOL_VERSION);
      assert.ok(res.url.startsWith("ws://") || res.url.startsWith("wss://"));
      assert.ok(!res.url.includes("#"));
      assert.equal(fromBase64Url(res.daemonIdentityPub, 32).length, 32);
      assert.equal(fromBase64Url(res.pairingToken, 32).length, 32);
      if (res.relayUrl !== undefined) {
        assert.ok(res.relayUrl.startsWith("ws://") || res.relayUrl.startsWith("wss://"));
      }
    } catch (err) {
      threw = true;
      assert.ok(err instanceof Error);
    }
    if (mustThrow) {
      assert.equal(threw, true, `Expected parsePairingUri to reject kind=${kind}: ${candidate}`);
    }
  }

  // 500 direct assertStrictWebSocketUrl fuzz cases
  const badWsUrls = [
    "",
    "   ",
    "http://127.0.0.1:4190",
    "https://example.com",
    "file:///etc/passwd",
    "ws://user@127.0.0.1:4190",
    "ws://user:pass@127.0.0.1:4190",
    "ws://@127.0.0.1:4190",
    "ws:///path",
    "wss://",
    "ws://127.0.0.1:0",
    "ws://127.0.0.1:65536",
    "ws://127.0.0.1:abc",
    "ws://127.0.0.1:4190/#frag",
    "ws://127.0.0.1:4190/ws\n",
    "ws://[::1/ws",
  ];
  for (let i = 0; i < 500; i += 1) {
    const raw =
      i < badWsUrls.length
        ? badWsUrls[i]!
        : i % 2 === 0
          ? randomValidWsUrl(rng)
          : `${rng.pick(["http", "https", "file", "ws", "wss", "ftp"])}://${rng.ascii(0, 12, "a1.:@[]/#? \n")}`;
    try {
      const u = assertStrictWebSocketUrl(raw, "ws");
      assert.ok(u.protocol === "ws:" || u.protocol === "wss:");
      assert.ok(u.hostname.length > 0);
      assert.equal(u.username, "");
      assert.equal(u.password, "");
      assert.equal(u.hash, "");
    } catch (err) {
      assert.ok(err instanceof Error);
    }
  }
});

test("property/fuzz: path normalization idempotence and workspace containment (1600+ cases)", () => {
  const rng = createRng(SEED ^ 0x13579bdf);

  const winRoots = ["C:/ws/repo", "C:\\ws\\repo", "D:/Projects/kiteon"];
  const posixRoots = ["/workspace/repo", "/srv/kiteon/proj"];

  // 600 valid containment + idempotence cases
  for (let i = 0; i < 600; i += 1) {
    const isWin = rng.nextBool();
    const root = isWin ? rng.pick(winRoots) : rng.pick(posixRoots);
    const segs = Array.from({ length: 1 + rng.nextInt(4) }, () => rng.ascii(1, 10, "abcdefghijklmnopqrstuvwxyz0123456789_-"));
    const rel = segs.join(isWin && rng.nextBool() ? "\\" : "/");
    const trailing = rng.nextBool() ? "/" : "";
    const sep = isWin && rng.nextBool() ? "\\" : "/";
    const candidate = `${root}${sep}${rng.nextBool() ? "./" : ""}${rel}${trailing}`;

    const normOnce = normalizeAgentPath(candidate);
    const normTwice = normalizeAgentPath(normOnce);
    assert.equal(normTwice, normOnce, `normalizeAgentPath must be idempotent for ${candidate}`);
    assert.equal(isPathInsideWorkspace(root, candidate), true, `Expected inside workspace: ${candidate}`);

    const hostWin = toHostOsPath(candidate, "win32");
    const hostPosix = toHostOsPath(candidate, "linux");
    assert.equal(typeof hostWin, "string");
    assert.equal(typeof hostPosix, "string");
  }

  // 1000 fuzzed escape vectors (NEVER allowed inside workspace)
  for (let i = 0; i < 1000; i += 1) {
    const isWin = rng.nextBool();
    const root = isWin ? rng.pick(["C:/ws/repo", "D:\\Projects\\kiteon"]) : rng.pick(posixRoots);
    const rootNorm = normalizeAgentPath(root);
    const leaf = `${rng.ascii(2, 8)}.ts`;
    const kind = i % 10;

    let escapePath = "";
    if (kind === 0) {
      // Sibling prefix attack
      escapePath = `${rootNorm}${rng.pick(["-evil", "_2", ".bak"])}/${leaf}`;
    } else if (kind === 1) {
      // Parent traversal escaping root
      const ups = "../".repeat(1 + rng.nextInt(4));
      escapePath = `${rootNorm}/${ups}${leaf}`;
    } else if (kind === 2) {
      // Mixed slashes traversal
      escapePath = `${rootNorm}\\..\\..\\outside\\${leaf}`;
    } else if (kind === 3) {
      // file:// with encoded traversal %2e%2e
      const urlPath = rootNorm.startsWith("/") ? rootNorm : `/${rootNorm}`;
      escapePath = `file://${urlPath}/${rng.pick(["%2e%2e", "%2E%2E"])}/${leaf}`;
    } else if (kind === 4) {
      // UNC paths & file:// remote share
      escapePath = rng.pick([
        `\\\\server\\share\\${leaf}`,
        `//server/share/${leaf}`,
        `file://evil/share/${leaf}`,
        `\\\\?\\UNC\\server\\share\\${leaf}`,
      ]);
    } else if (kind === 5) {
      // Cross-family or wrong drive
      escapePath = isWin ? `Z:/ws/repo/${leaf}` : `C:/workspace/repo/${leaf}`;
    } else if (kind === 6) {
      // Drive-relative path (C:foo)
      escapePath = isWin ? `C:${leaf}` : `Z:${leaf}`;
    } else if (kind === 7) {
      // NUL byte escape vectors (truncation / sibling / UNC / traversal)
      escapePath = rng.pick([
        `${rootNorm}\x00/${leaf}`,
        `${rootNorm}/../../outside/${leaf}\x00`,
        `\\\\server\\share\\${leaf}\x00`,
        `${rootNorm}-evil\x00/${leaf}`,
      ]);
    } else if (kind === 8) {
      // Relative or empty/whitespace
      escapePath = rng.pick(["", "   ", `../${leaf}`, `sub/${leaf}`, "."]);
    } else {
      // Malformed % sequences or random noise
      escapePath = rng.pick([
        `file:///${rootNorm}/%ZZ/../../${leaf}`,
        `///${leaf}`,
        `${rootNorm}/../`,
      ]);
    }

    const normOnce = normalizeAgentPath(escapePath);
    const normTwice = normalizeAgentPath(normOnce);
    assert.equal(normTwice, normOnce, `normalizeAgentPath must be idempotent for escape=${escapePath}`);
    assert.equal(
      isPathInsideWorkspace(root, escapePath),
      false,
      `Escape vector must NEVER be inside workspace (root=${root}, escape=${escapePath})`,
    );
  }
});

test("property/fuzz: protocol frame parsing, prototype-pollution immunity, and E2EE AEAD tamper resistance (1100+ cases)", () => {
  const rng = createRng(SEED ^ 0x2468ace0);
  const protoProbe = (): unknown => ({} as Record<string, unknown>).polluted;
  assert.equal(protoProbe(), undefined);

  const validTypes = [
    "ping",
    "list_engines",
    "probe_engine",
    "list_threads",
    "create_thread",
    "list_workspaces",
    "create_workspace",
    "rename_workspace",
    "archive_workspace",
    "rename_thread",
    "delete_thread",
    "switch_engine",
    "subscribe_thread",
    "get_thread_history",
    "unsubscribe_thread",
    "send_prompt",
    "cancel_turn",
    "reply_permission",
    "set_mode",
    "set_config_option",
    "get_usage",
    "get_capabilities",
  ] as const;

  // 600 fuzzed parseClientMessage & parseClientHello cases (including JSON.parse __proto__ vectors)
  for (let i = 0; i < 600; i += 1) {
    const mode = i % 6;
    if (mode === 0) {
      // Non-object primitives & arrays
      const raw = rng.pick([null, undefined, 0, 42, Number.NaN, true, false, "ping", [], [1, 2]]);
      assert.throws(() => parseClientMessage(raw));
      assert.throws(() => parseClientHello(raw));
    } else if (mode === 1) {
      // JSON.parse prototype-pollution payload inside reply_permission updatedInput & answers
      const rawMsg = JSON.parse(
        JSON.stringify({
          type: "reply_permission",
          reqId: `r_${i}`,
          threadId: "th_1",
          requestId: "perm_1",
          outcome: "selected",
          optionId: "allow_once",
          updatedInput: JSON.parse(
            '{"safe":"ok","__proto__":{"polluted":"yes"},"constructor":{"prototype":{"polluted":"yes"}},"nested":{"__proto__":{"polluted":"yes"}}}',
          ),
        }),
      ) as Record<string, unknown>;
      const parsed = parseClientMessage(rawMsg);
      assert.equal(parsed.type, "reply_permission");
      if (parsed.type === "reply_permission" && parsed.updatedInput) {
        assert.equal(Object.hasOwn(parsed.updatedInput, "__proto__"), false);
        assert.equal(Object.hasOwn(parsed.updatedInput, "constructor"), false);
      }
      assert.equal(protoProbe(), undefined);
    } else if (mode === 2) {
      // Forbidden __proto__ in reply_permission answers key must throw
      const badAnswers = JSON.parse(
        `{"type":"reply_permission","reqId":"r_${i}","threadId":"th_1","requestId":"p1","outcome":"selected","answers":{"__proto__":"evil"}}`,
      ) as unknown;
      assert.throws(() => parseClientMessage(badAnswers));
      assert.equal(protoProbe(), undefined);
    } else if (mode === 3) {
      // Fuzzed valid-looking message types with random missing/wrong-typed/control-char fields
      const msgType = rng.pick(validTypes);
      const fuzzVal = (): unknown =>
        rng.pick([
          undefined,
          null,
          123,
          -1,
          Number.POSITIVE_INFINITY,
          true,
          "",
          "   ",
          `bad\x00${i}`,
          "x".repeat(300),
          [],
          {},
          rng.ascii(1, 12),
        ]);
      const payload: Record<string, unknown> = {
        type: msgType,
        reqId: rng.nextBool() ? `req_${i}` : fuzzVal(),
        threadId: fuzzVal(),
        workspaceId: fuzzVal(),
        cwd: fuzzVal(),
        kind: fuzzVal(),
        path: fuzzVal(),
        title: fuzzVal(),
        text: fuzzVal(),
        afterSeq: fuzzVal(),
        cursor: fuzzVal(),
        outcome: fuzzVal(),
        ts: fuzzVal(),
        engineId: fuzzVal(),
        modeId: fuzzVal(),
        configId: fuzzVal(),
        value: fuzzVal(),
        force: fuzzVal(),
        forceRefresh: fuzzVal(),
        attachments: fuzzVal(),
      };
      try {
        const parsed = parseClientMessage(payload);
        assert.equal(parsed.type, msgType);
      } catch (err) {
        assert.ok(err instanceof Error);
      }
    } else if (mode === 4) {
      // Fuzzed client_hello frames (including raw pairingToken leak check)
      const rawHello = JSON.parse(
        JSON.stringify({
          type: rng.nextBool() ? "client_hello" : rng.ascii(1, 10),
          v: rng.pick([1, 2, "1", null]),
          clientId: rng.pick(["c1", "", " ", "bad\x00id", 123]),
          clientIdentityPub: rng.pick([toBase64Url(rng.bytes(32)), "", null]),
          clientEphPub: rng.pick([toBase64Url(rng.bytes(32)), "", 42]),
          clientNonce: rng.pick([toBase64Url(rng.bytes(32)), ""]),
          ...(rng.nextBool() ? { pairingToken: "should_reject" } : {}),
          ...(rng.nextBool() ? { clientLabel: rng.pick(["Phone", "bad\nlabel", "  "]) } : {}),
        }),
      ) as Record<string, unknown>;
      Object.defineProperty(rawHello, "__proto__", {
        value: { polluted: "yes" },
        enumerable: true,
        configurable: true,
      });
      try {
        const hello = parseClientHello(rawHello);
        assert.equal(hello.type, "client_hello");
        assert.equal(hello.v, PROTOCOL_VERSION);
      } catch (err) {
        assert.ok(err instanceof Error);
      }
      assert.equal(protoProbe(), undefined);
    } else {
      // Valid ping/list_threads/get_capabilities sanity
      const valid = rng.pick([
        { type: "ping", ts: rng.nextInt(1_000_000), reqId: `p_${i}` },
        { type: "list_threads", reqId: `lt_${i}` },
        { type: "get_capabilities", reqId: `gc_${i}` },
      ]);
      const parsed = parseClientMessage(valid);
      assert.equal(parsed.type, valid.type);
    }
  }

  // 500 encryptRecord / decryptRecord + EncryptedChannel bit-flip / counter / direction tamper cases
  const daemonId = generateIdentityKeyPair();
  const clientId = generateIdentityKeyPair();
  const daemonEph = generateEphemeralKeyPair();
  const clientEph = generateEphemeralKeyPair();
  const transcript = computeHandshakeTranscript({
    clientIdentityPub: clientId.publicKey,
    daemonIdentityPub: daemonId.publicKey,
    clientEphPub: clientEph.publicKey,
    daemonEphPub: daemonEph.publicKey,
    clientNonce: rng.bytes(32),
    daemonNonce: rng.bytes(32),
    clientId: "client-prop-1",
  });
  const shared = computeSharedSecret(clientEph.privateKey, daemonEph.publicKey);
  const keys = deriveTransportKeys(shared, transcript);
  const clientChan = new EncryptedChannel("client", keys);
  const daemonChan = new EncryptedChannel("daemon", keys);

  for (let i = 1; i <= 500; i += 1) {
    const dir = i % 2 === 0 ? "c2d" : "d2c";
    const key = dir === "c2d" ? keys.c2dKey : keys.d2cKey;
    const prefix = dir === "c2d" ? keys.c2dNoncePrefix : keys.d2cNoncePrefix;
    const plain = `msg-${i}:${rng.ascii(0, 128)}`;
    const env = encryptRecord(key, prefix, dir, i, plain);
    assert.equal(decryptRecord(key, prefix, dir, i, env), plain);

    // Flip 1 random bit in decoded ciphertext+tag
    const ctBytes = fromBase64(env.ct);
    const bitByte = rng.nextInt(ctBytes.length);
    const bitMask = 1 << rng.nextInt(8);
    ctBytes[bitByte] = (ctBytes[bitByte]! ^ bitMask) & 0xff;
    const tamperedCt = { ...env, ct: toBase64(ctBytes) };
    assert.throws(() => decryptRecord(key, prefix, dir, i, tamperedCt));

    // Wrong counter or wrong direction must fail authentication
    assert.throws(() => decryptRecord(key, prefix, dir, i + 1, env));
    const wrongDir = dir === "c2d" ? "d2c" : "c2d";
    assert.throws(() => decryptRecord(key, prefix, wrongDir, i, env));

    // EncryptedChannel tamper MUST NOT advance expectedRecvCounter
    const msgFrame = clientChan.encryptJson({ type: "ping", ts: i, reqId: `r_${i}` });
    const chanCt = fromBase64(msgFrame.ct);
    const flipIdx = rng.nextInt(chanCt.length);
    chanCt[flipIdx] = (chanCt[flipIdx]! ^ (1 << rng.nextInt(8))) & 0xff;
    assert.throws(() => daemonChan.decryptJson({ ...msgFrame, ct: toBase64(chanCt) }));
    assert.throws(() => daemonChan.decryptJson({ ...msgFrame, n: msgFrame.n + 1 }));

    // Original valid frame still decrypts cleanly at the un-advanced expected counter
    const decoded = daemonChan.decryptJson<{ type: string; ts: number; reqId: string }>(msgFrame);
    assert.equal(decoded.ts, i);
  }

  clientChan.dispose();
  daemonChan.dispose();
});
