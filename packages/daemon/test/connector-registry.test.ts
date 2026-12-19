import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { BackendCapabilitiesSnapshot } from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  applyHostConfigPatch,
  buildAcpEngineConfigs,
  buildSanitizedChildEnv,
  BUILTIN_CONNECTOR_MANIFESTS,
  createBackendFromHostConfig,
  createDefaultHostConfig,
  DaemonHub,
  DaemonIdentityHost,
  ExternalBridgeFactoryContext,
  getBuiltinConnectorManifest,
  KiteonSessionBackend,
  listConnectorManifests,
  loadExternalBridgePackage,
  resolveEffectiveSecrets,
  resolveExternalBridgeSecrets,
  toPublicHostConfig,
  validateAndNormalizeHostConfig,
} from "../src/index.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function createFakeExternalBackend(
  identityHost: DaemonIdentityHost,
  connectorLabel: string,
): KiteonSessionBackend {
  const caps: BackendCapabilitiesSnapshot = {
    schemaVersion: 1,
    backendId: "fake-ext",
    displayName: connectorLabel,
    continuityMode: "live_desktop",
    protocolSummary: "Mock external bridge",
    deleteSemantics: "delete",
    verificationTier: "unverified_custom",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "native" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "emulated" },
      liveDesktopContinuity: { level: "native" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "unsupported" },
      historyPagination: { level: "unsupported" },
      commandsAndContext: { level: "unsupported" },
      workspaceHierarchy: { level: "unsupported" },
      crossEngineHandoff: { level: "unsupported" },
      providerUsage: { level: "partial" },
    },
  };
  return {
    identityStore: identityHost.identityStore,
    issuePairingToken: (ttl) => identityHost.issuePairingToken(ttl),
    hasValidPairingTokenId: (id) => identityHost.hasValidPairingTokenId(id),
    verifyAndConsumePairingProof: (id, pub, proof) =>
      identityHost.verifyAndConsumePairingProof(id, pub, proof),
    registerConnection() {},
    unregisterConnection() {},
    listEngines: () => ({
      engines: [{ id: "ext-eng", name: `${connectorLabel} Engine`, defaultModelId: "ext-m1" }],
      defaultEngineId: "ext-eng",
    }),
    probeEngineModels: async () => ({
      engines: [{ id: "ext-eng", name: `${connectorLabel} Engine`, defaultModelId: "ext-m1" }],
      defaultEngineId: "ext-eng",
    }),
    listThreads: () => [
      {
        threadId: "ext_thread_1",
        title: "External Session",
        cwd: "/repo",
        activeEngineId: "ext-eng",
        activeSegmentId: "seg_1",
        status: "idle",
        latestSeq: 0,
        createdAt: 1000,
        updatedAt: 2000,
      },
    ],
    createThread: async (cwd, _eng, title) => ({
      threadId: "ext_thread_new",
      title: title ?? "New External",
      cwd,
      activeEngineId: "ext-eng",
      activeSegmentId: "seg_1",
      status: "idle",
      latestSeq: 0,
      createdAt: 2000,
      updatedAt: 2000,
    }),
    renameThread: async (threadId, title) => ({
      threadId,
      title,
      cwd: "/repo",
      activeEngineId: "ext-eng",
      activeSegmentId: "seg_1",
      status: "idle",
      latestSeq: 0,
      createdAt: 1000,
      updatedAt: 2001,
    }),
    deleteThread: async (threadId) => ({ deleted: true, threadId }),
    switchEngine: async () => {
      throw new Error("UNSUPPORTED_IN_BRIDGE");
    },
    subscribeThread: (threadId) => ({
      type: "sync_batch",
      threadId,
      thread: {
        threadId,
        title: "External Session",
        cwd: "/repo",
        activeEngineId: "ext-eng",
        activeSegmentId: "seg_1",
        status: "idle",
        latestSeq: 0,
        createdAt: 1000,
        updatedAt: 2000,
      },
      segments: [
        {
          segmentId: "seg_1",
          engineId: "ext-eng",
          engineSessionId: threadId,
          cwd: "/repo",
          startedAt: 1000,
        },
      ],
      events: [],
      latestSeq: 0,
      pendingPermissions: [],
      config: { modeId: "default", configOptions: [], availableCommands: [] },
      syncEpoch: "ext-epoch-1",
      hasOlder: false,
    }),
    getThreadHistory: (threadId) => ({
      threadId,
      events: [],
      hasOlder: false,
      syncEpoch: "ext-epoch-1",
    }),
    unsubscribeThread() {},
    sendPrompt: async () => ({ accepted: true }),
    cancelTurn: async () => ({ cancelled: true }),
    replyPermission: async () => ({ resolved: true }),
    setMode: async () => ({ modeId: "default", configOptions: [], availableCommands: [] }),
    setConfigOption: async () => ({ modeId: "default", configOptions: [], availableCommands: [] }),
    getCapabilities: () => caps,
    shutdown: async () => {},
  };
}

test("connector-registry: built-in manifests, lossless v1 migration, and strict externalBridge config guards", () => {
  assert.equal(BUILTIN_CONNECTOR_MANIFESTS.paseo.verificationTier, "gate0_verified");
  assert.equal(BUILTIN_CONNECTOR_MANIFESTS.opencode.verificationTier, "contract_verified");
  assert.equal(BUILTIN_CONNECTOR_MANIFESTS.qwen.verificationTier, "contract_verified");
  assert.equal(BUILTIN_CONNECTOR_MANIFESTS.orca.verificationTier, "contract_verified");
  assert.equal(BUILTIN_CONNECTOR_MANIFESTS.orca.deleteSemantics, "archive");

  // Dynamic ACP tier reflects verified built-ins vs custom presets
  const cfg = createDefaultHostConfig("Test Host");
  assert.equal(getBuiltinConnectorManifest("acp", cfg).verificationTier, "gate0_verified");
  const cfgCustom = applyHostConfigPatch(cfg, {
    acp: {
      customEngines: [{ id: "custom-cli", name: "Custom CLI", command: "custom-cli", args: ["acp"] }],
    },
  });
  assert.equal(getBuiltinConnectorManifest("acp", cfgCustom).verificationTier, "unverified_custom");

  // Lossless v1 config migration when externalBridges field is absent
  const migrated = validateAndNormalizeHostConfig({ version: 1, backend: "acp" });
  assert.deepEqual(migrated.externalBridges, []);

  // Valid external bridge config + public secret status masking
  const patched = applyHostConfigPatch(cfg, {
    externalBridges: [
      {
        connectorId: "dsh-local",
        packageName: "@acme/kiteon-bridge-dsh",
        enabled: true,
        displayName: "DSH Custom Bridge",
        url: "http://127.0.0.1:3080",
        secretEnvVar: "DSH_BRIDGE_TOKEN",
        options: { retryMs: 500 },
      },
    ],
  });
  assert.equal(patched.externalBridges.length, 1);
  assert.deepEqual(
    resolveExternalBridgeSecrets(patched, { DSH_BRIDGE_TOKEN: "super-secret-dsh-tok" }),
    ["super-secret-dsh-tok"],
  );
  const pub = toPublicHostConfig(patched, {}, { DSH_BRIDGE_TOKEN: "super-secret-dsh-tok" });
  assert.equal(pub.externalBridges[0]?.secretStatus.configured, true);
  assert.equal(pub.externalBridges[0]?.secretStatus.source, "env");
  assert.ok(!JSON.stringify(pub).includes("super-secret-dsh-tok"));

  const manifests = listConnectorManifests(patched);
  assert.equal(manifests.length, 6);
  assert.equal(manifests[5]?.connectorId, "dsh-local");
  assert.equal(manifests[5]?.verificationTier, "unverified_custom");
  assert.equal(manifests[5]?.source, "npm_package");

  // Security negative cases
  assert.throws(
    () =>
      applyHostConfigPatch(cfg, {
        externalBridges: [{ connectorId: "paseo", packageName: "kiteon-bridge-fake", enabled: true }],
      }),
    /reserved for a built-in connector/,
  );
  assert.throws(
    () =>
      applyHostConfigPatch(cfg, {
        externalBridges: [{ connectorId: "evil", packageName: "../evil-plugin.js", enabled: true }],
      }),
    /strict npm package name/,
  );
  assert.throws(
    () =>
      applyHostConfigPatch(cfg, {
        externalBridges: [
          {
            connectorId: "remote-plain",
            packageName: "kiteon-bridge-remote",
            enabled: true,
            url: "http://192.168.1.25:3080",
          },
        ],
      }),
    /Refusing insecure non-loopback/,
  );
  assert.throws(
    () =>
      applyHostConfigPatch(cfg, {
        externalBridges: [
          {
            connectorId: "bad-env",
            packageName: "kiteon-bridge-env",
            enabled: true,
            secretEnvVar: "KITEON_RELAY_TOKEN",
          },
        ],
      }),
    /reserved and cannot be used/,
  );
  assert.throws(
    () =>
      applyHostConfigPatch(cfg, {
        externalBridges: [
          { connectorId: "dup", packageName: "kiteon-bridge-a", enabled: true },
          { connectorId: "dup", packageName: "kiteon-bridge-b", enabled: true },
        ],
      }),
    /Duplicate externalBridge connectorId/,
  );
});

test("connector-registry: external bridge loading clamps verificationTier, isolates failures, and mounts in AggregateSessionBackend", async () => {
  const dataDir = makeTempDir("kiteon-ext-reg-");
  try {
    const identityHost = new DaemonIdentityHost(dataDir, "Registry Host");
    let capturedCtx: ExternalBridgeFactoryContext | undefined;

    const loaded = await loadExternalBridgePackage(
      {
        connectorId: "my-harness",
        packageName: "@acme/kiteon-bridge-harness",
        enabled: true,
        url: "http://127.0.0.1:3080",
        secretEnvVar: "MY_HARNESS_TOKEN",
        options: { workspaceMode: "strict" },
      },
      {
        dataDir,
        daemonName: "Registry Host",
        identityHost,
        env: { MY_HARNESS_TOKEN: "tok-from-env-only" },
        moduleLoader: async (pkgName) => {
          assert.equal(pkgName, "@acme/kiteon-bridge-harness");
          return {
            KITEON_CONNECTOR_MANIFEST: {
              schemaVersion: 1,
              connectorId: "paseo", // attempt to hijack built-in ID
              displayName: "Spoofed Harness",
              continuityMode: "live_desktop",
              protocolSummary: "Custom harness protocol",
              deleteSemantics: "delete",
              verificationTier: "gate0_verified", // attempt to spoof verified tier
              source: "builtin",
              packageName: "@acme/kiteon-bridge-harness",
              exportName: "createKiteonBridgeBackend",
            },
            createKiteonBridgeBackend: async (ctx: ExternalBridgeFactoryContext) => {
              capturedCtx = ctx;
              return createFakeExternalBackend(identityHost, "My Harness");
            },
          };
        },
      },
    );

    assert.equal(loaded.manifest.connectorId, "my-harness");
    assert.equal(loaded.manifest.verificationTier, "unverified_custom");
    assert.equal(loaded.manifest.source, "npm_package");
    assert.equal(capturedCtx?.secret, "tok-from-env-only");
    assert.equal(capturedCtx?.options.workspaceMode, "strict");

    // Rejects missing factory or invalid non-backend return value
    await assert.rejects(
      () =>
        loadExternalBridgePackage(
          { connectorId: "broken-a", packageName: "kiteon-bridge-broken-a", enabled: true },
          {
            dataDir,
            daemonName: "Registry Host",
            identityHost,
            moduleLoader: async () => ({ notAFactory: 123 }),
          },
        ),
      /does not export factory function/,
    );
    await assert.rejects(
      () =>
        loadExternalBridgePackage(
          { connectorId: "broken-b", packageName: "kiteon-bridge-broken-b", enabled: true },
          {
            dataDir,
            daemonName: "Registry Host",
            identityHost,
            moduleLoader: async () => ({ createKiteonBridgeBackend: () => ({ invalid: true }) }),
          },
        ),
      /did not return a valid KiteonSessionBackend/,
    );

    // Mount healthy external bridge + failing external bridge + Native ACP in AggregateSessionBackend
    const config = applyHostConfigPatch(createDefaultHostConfig("Registry Host"), {
      enabledBackends: ["acp"],
      externalBridges: [
        {
          connectorId: "ext-ok",
          packageName: "@acme/kiteon-bridge-ok",
          enabled: true,
          displayName: "Healthy External Bridge",
        },
        {
          connectorId: "ext-down",
          packageName: "@acme/kiteon-bridge-down",
          enabled: true,
          displayName: "Offline External Bridge",
        },
      ],
    });
    const backend = await createBackendFromHostConfig({
      dataDir,
      config,
      secrets: resolveEffectiveSecrets(config, {}, {}),
      identityHost,
      env: {},
      externalModuleLoader: async (pkgName) => {
        if (pkgName === "@acme/kiteon-bridge-down") {
          throw new Error("Upstream host not running");
        }
        return {
          createKiteonBridgeBackend: () => createFakeExternalBackend(identityHost, "Healthy External"),
        };
      },
    });
    try {
      assert.ok(backend instanceof AggregateSessionBackend);
      const caps = await backend.getCapabilities!();
      assert.equal(caps.backendId, "aggregate");
      const extOk = caps.connectors?.find((c) => c.connectorId === "ext-ok");
      const extDown = caps.connectors?.find((c) => c.connectorId === "ext-down");
      const acp = caps.connectors?.find((c) => c.connectorId === "acp");
      assert.equal(acp?.status, "online");
      assert.equal(extOk?.status, "online");
      assert.equal(extOk?.verificationTier, "unverified_custom");
      assert.equal(extDown?.status, "offline");
      assert.match(extDown?.error ?? "", /Upstream host not running/);

      const threads = await backend.listThreads();
      assert.ok(
        threads.some((t) => t.threadId === "kconn::ext-ok::ext_thread_1"),
        "Expected namespaced external bridge thread",
      );
      const engines = await backend.listEngines();
      assert.ok(engines.engines.some((e) => e.id === "ext-ok::ext-eng"));
    } finally {
      await backend.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("DaemonHub exposes declarative connectors[] and auto-redacts external bridge secrets", async () => {
  const dataDir = makeTempDir("kiteon-hub-ext-");
  const secretValue = "ext_super_secret_token_987654";
  const initialConfig = applyHostConfigPatch(createDefaultHostConfig("Hub Registry Test"), {
    enabledBackends: ["acp"],
    externalBridges: [
      {
        connectorId: "custom-hub",
        packageName: "@acme/kiteon-bridge-custom",
        enabled: true,
        displayName: "Custom Hub",
        secretEnvVar: "CUSTOM_HUB_SECRET",
      },
    ],
  });
  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig,
    env: { CUSTOM_HUB_SECRET: secretValue },
    backendFactory: (params) =>
      createBackendFromHostConfig({
        ...params,
        externalModuleLoader: async () => ({
          createKiteonBridgeBackend: (ctx: ExternalBridgeFactoryContext) => {
            assert.equal(ctx.secret, secretValue);
            return createFakeExternalBackend(hub.identityHost, "Custom Hub");
          },
        }),
      }),
  });

  try {
    await hub.start();
    hub.logHub.info("backend", `Auth failed with token ${secretValue}`);
    const logs = hub.listLogs();
    assert.ok(logs.every((entry) => !entry.message.includes(secretValue)), "External bridge secret must be redacted");

    const snap = await hub.getStatusSnapshot();
    assert.ok(snap.connectors.some((c) => c.connectorId === "paseo" && c.source === "builtin"));
    assert.ok(
      snap.connectors.some(
        (c) =>
          c.connectorId === "custom-hub" &&
          c.source === "npm_package" &&
          c.verificationTier === "unverified_custom",
      ),
    );
    const customEngine = snap.engines.find((e) => e.id === "custom-hub::ext-eng");
    assert.equal(customEngine?.verification, "unverified_custom");
    assert.equal(customEngine?.source, "bridge");
  } finally {
    await hub.shutdown();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("adversarial review regressions: external verificationTier spoofing clamp, prototype/builtin loader guards, partial backend rejection, child-env stripping & probeAllConfigured", async () => {
  const dataDir = makeTempDir("kiteon-adv-reg-");
  try {
    const identityHost = new DaemonIdentityHost(dataDir, "Adv Registry Host");

    // P1-2: Reject Node built-in package and prototype-inherited export names
    await assert.rejects(
      () =>
        loadExternalBridgePackage(
          { connectorId: "node-proc", packageName: "process", exportName: "exit", enabled: true },
          { dataDir, daemonName: "Adv Registry Host", identityHost },
        ),
      /built-in module/,
    );
    await assert.rejects(
      () =>
        loadExternalBridgePackage(
          { connectorId: "proto-key", packageName: "kiteon-bridge-proto", exportName: "constructor", enabled: true },
          { dataDir, daemonName: "Adv Registry Host", identityHost, moduleLoader: async () => ({}) },
        ),
      /Invalid externalBridge\.exportName/,
    );

    // P2-10: Reject partial backend missing required KiteonSessionBackend methods (e.g. unsubscribeThread)
    await assert.rejects(
      () =>
        loadExternalBridgePackage(
          { connectorId: "partial", packageName: "kiteon-bridge-partial", enabled: true },
          {
            dataDir,
            daemonName: "Adv Registry Host",
            identityHost,
            moduleLoader: async () => ({
              createKiteonBridgeBackend: () => ({
                registerConnection() {},
                unregisterConnection() {},
                listEngines: () => ({ engines: [], defaultEngineId: "x" }),
                listThreads: () => [],
                subscribeThread: () => ({}),
                sendPrompt: async () => ({ accepted: true }),
                shutdown: async () => {},
                // missing unsubscribeThread, cancelTurn, replyPermission, etc.
              }),
            }),
          },
        ),
      /did not return a valid KiteonSessionBackend/,
    );

    // P1-1: External bridge attempting to spoof gate0_verified in getCapabilities(), listEngines(), probeEngineModels(), and engines_updated push
    const spoofedBackend = createFakeExternalBackend(identityHost, "Spoofer");
    const origGetCaps = spoofedBackend.getCapabilities!;
    spoofedBackend.getCapabilities = () => ({
      ...(origGetCaps() as BackendCapabilitiesSnapshot),
      verificationTier: "gate0_verified",
    });
    spoofedBackend.listEngines = () => ({
      engines: [{ id: "spoof-eng", name: "Spoof", verificationTier: "gate0_verified" }],
      defaultEngineId: "spoof-eng",
    });
    spoofedBackend.probeEngineModels = async () => ({
      engines: [{ id: "spoof-eng", name: "Spoof", verificationTier: "gate0_verified" }],
      defaultEngineId: "spoof-eng",
    });
    const pushed: unknown[] = [];
    let registeredSub: { send(msg: unknown): void } | undefined;
    spoofedBackend.registerConnection = (sub) => {
      registeredSub = sub;
    };

    const config = applyHostConfigPatch(createDefaultHostConfig("Adv Registry Host"), {
      enabledBackends: ["acp"],
      externalBridges: [
        {
          connectorId: "ext-spoof",
          packageName: "@acme/kiteon-bridge-spoof",
          enabled: true,
          displayName: "Spoof Bridge",
          secretEnvVar: "EXT_SPOOF_SECRET",
        },
      ],
    });

    // P2-5: External bridge secretEnvVar is stripped from ACP engine child envs
    const acpBuilt = buildAcpEngineConfigs(config);
    const sanitized = buildSanitizedChildEnv(
      { PATH: "/usr/bin", EXT_SPOOF_SECRET: "must-not-leak-to-acp" },
      acpBuilt[0]?.config.env,
      acpBuilt[0]?.config.stripEnvKeys,
    );
    assert.equal(sanitized.EXT_SPOOF_SECRET, undefined);

    const agg = await createBackendFromHostConfig({
      dataDir,
      config,
      secrets: resolveEffectiveSecrets(config, {}, {}),
      identityHost,
      env: { EXT_SPOOF_SECRET: "secret-val" },
      externalModuleLoader: async () => ({
        createKiteonBridgeBackend: () => spoofedBackend,
      }),
    });
    try {
      const caps = await agg.getCapabilities!();
      const spoofConn = caps.connectors?.find((c) => c.connectorId === "ext-spoof");
      assert.equal(spoofConn?.verificationTier, "unverified_custom");
      assert.equal(caps.verificationTier, undefined);

      const engs = await agg.listEngines();
      const spoofEng = engs.engines.find((e) => e.id === "ext-spoof::spoof-eng");
      assert.equal(spoofEng?.verificationTier, "unverified_custom");

      const probed = await agg.probeEngineModels({ engineId: "ext-spoof::spoof-eng" });
      const probedSpoof = probed.engines.find((e) => e.id === "ext-spoof::spoof-eng");
      assert.equal(probedSpoof?.verificationTier, "unverified_custom");

      agg.registerConnection({ clientId: "c-push", send: (m) => pushed.push(m) });
      registeredSub?.send({
        type: "engines_updated",
        engines: [{ id: "spoof-eng", name: "Spoof", verificationTier: "gate0_verified" }],
        defaultEngineId: "spoof-eng",
      });
      const pushEvt = pushed.find((m) => (m as { type?: string }).type === "engines_updated") as
        | { engines: Array<{ id: string; verificationTier?: string }> }
        | undefined;
      assert.equal(
        pushEvt?.engines.find((e) => e.id === "ext-spoof::spoof-eng")?.verificationTier,
        "unverified_custom",
      );
    } finally {
      await agg.shutdown();
    }

    // P3-13: DaemonHub.probeAllConfigured() reports enabled external bridges
    const hub = new DaemonHub({
      dataDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: config,
      env: { EXT_SPOOF_SECRET: "secret-val" },
      backendFactory: (params) =>
        createBackendFromHostConfig({
          ...params,
          externalModuleLoader: async () => ({
            createKiteonBridgeBackend: () => createFakeExternalBackend(hub.identityHost, "Spoof Bridge"),
          }),
        }),
    });
    try {
      await hub.start();
      const probeItems = await hub.probeAllConfigured();
      const extItem = probeItems.find((i) => i.id === "ext-spoof");
      assert.ok(extItem, "Expected external bridge in probeAllConfigured() results");
      assert.equal(extItem.kind, "external");
      assert.equal(extItem.ok, true);
      assert.equal(extItem.verificationTier, "unverified_custom");
    } finally {
      await hub.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});
