import 'dart:convert';
import 'dart:io';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

/// Live cross-language integration test:
/// Real Dart `KiteonClient` <-> Real TypeScript `@kiteon/daemon` (`KiteonWsServer` + `DaemonCore` + `fake-acp-agent.mjs`).
void main() {
  test('Dart KiteonClient <-> TypeScript @kiteon/daemon full E2EE pairing, streaming, permission, reconnect & cancel',
      () async {
    final repoRoot = Directory('../../../../').resolveSymbolicLinksSync();
    final daemonScript = r'''
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DaemonCore, KiteonWsServer } from "./packages/daemon/dist/src/index.js";

const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-e2e-data-"));
const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-e2e-ws-"));
const fakeAgent = path.resolve("./packages/daemon/test/fake-acp-agent.mjs");

const core = new DaemonCore({
  dataDir,
  daemonName: "CrossLang Host",
  engines: [{ id: "fake", command: process.execPath, args: [fakeAgent] }],
  defaultEngineId: "fake",
});
const server = new KiteonWsServer(core, { host: "127.0.0.1", port: 0 });
const addr = await server.start();
const wsUrl = `ws://127.0.0.1:${addr.port}${addr.wsPath}`;
const issued = core.issuePairingToken(60_000);
console.log(JSON.stringify({
  ready: true,
  wsUrl,
  pairingUri: issued.buildUri(wsUrl),
  wsDir,
  daemonIdentityPub: core.identityStore.identityPublicKeyBase64Url,
}));

process.stdin.resume();
process.stdin.on("end", async () => {
  await server.close();
  await core.shutdown();
  fs.rmSync(dataDir, { recursive: true, force: true });
  fs.rmSync(wsDir, { recursive: true, force: true });
  process.exit(0);
});
''';

    final proc = await Process.start(
      'node',
      ['--input-type=module', '-e', daemonScript],
      workingDirectory: repoRoot,
    );

    final stderrBuf = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);

    try {
      final firstLine = await proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 15));

      final info = jsonDecode(firstLine) as Map<String, dynamic>;
      expect(info['ready'], isTrue, reason: 'Daemon stderr: $stderrBuf');

      final pairing = parsePairingUri(info['pairingUri'] as String);
      final wsDir = info['wsDir'] as String;
      final clientIdentity = await generateIdentityKeyPair();

      // 1. MITM defense: wrong pinned daemon public key must fail before auth
      final wrongDaemon = await generateIdentityKeyPair();
      final mitmClient = KiteonClient(KiteonClientOptions(
        url: pairing.url,
        clientId: 'dart-mitm-check',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: wrongDaemon.publicKeyBase64Url,
        pairingToken: pairing.pairingToken,
      ));
      await expectLater(mitmClient.connect(), throwsA(isA<KiteonClientException>()));
      await mitmClient.dispose();

      // 2. Real QR Pairing over E2EE WebSocket (Dart <-> TS)
      final client = KiteonClient(KiteonClientOptions(
        url: pairing.url,
        clientId: 'dart-phone-1',
        clientLabel: 'Dart Phone',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
        pairingToken: pairing.pairingToken,
      ));
      final ready = await client.connect();
      expect(ready.paired, isTrue);
      expect(ready.daemonName, equals('CrossLang Host'));

      final serverTs = await client.ping();
      expect(serverTs, greaterThan(0));

      // 2b. Verify live cross-language BackendCapabilitiesSnapshot wire parity
      final caps = await client.getCapabilities();
      expect(caps, isNotNull);
      expect(caps!.schemaVersion, equals(1));
      expect(caps.backendId, equals('acp'));
      expect(caps.continuityMode, equals(BackendContinuityMode.headlessLocal));
      expect(caps.deleteSemantics, equals(ThreadDeleteSemantics.delete));
      expect(caps.isLiveDesktop, isFalse);
      expect(caps.capabilities.compliantAccess.level, equals(CapabilitySupportLevel.native));
      expect(caps.capabilities.liveDesktopContinuity.level, equals(CapabilitySupportLevel.unsupported));
      expect(caps.capabilities.workspaceHierarchy.level, equals(CapabilitySupportLevel.unsupported));
      expect(caps.capabilities.crossEngineHandoff.level, equals(CapabilitySupportLevel.native));
      expect(caps.capabilities.providerUsage.level, equals(CapabilitySupportLevel.partial));

      // 3. Create thread, subscribe, stream thought + tool + permission + approval
      final thread = await client.createThread(cwd: wsDir);
      final timeline = ThreadTimelineState(threadId: thread.threadId);
      final subEv = client.events.listen(timeline.applyEvent);

      final initialBatch = await client.subscribeThread(thread.threadId, afterSeq: 0);
      timeline.applySyncBatch(initialBatch);
      expect(initialBatch.config.availableCommands.any((c) => c.name == 'plan'), isTrue);

      final permFuture = client.events.firstWhere((e) => e.kind == 'permission_request');
      final doneFuture = client.events.firstWhere((e) => e.kind == 'turn_completed');

      await client.sendPrompt(thread.threadId, '[PERMISSION] edit file from dart');
      final permEvent = await permFuture.timeout(const Duration(seconds: 10));
      final reqId = permEvent.payload['requestId']! as String;
      expect(permEvent.payload['locations'], equals(['C:/workspace/demo.txt']));

      await client.replyPermission(
        threadId: thread.threadId,
        requestId: reqId,
        outcome: 'selected',
        optionId: 'allow',
      );
      final doneEvent = await doneFuture.timeout(const Duration(seconds: 10));
      expect(doneEvent.payload['stopReason'], equals('end_turn'));
      expect(timeline.pendingPermissions, isEmpty);
      expect(timeline.entries.any((e) => e.text == 'Permission outcome=selected:allow'), isTrue);

      final seqBeforeDisconnect = timeline.lastSeq;
      await subEv.cancel();
      await client.dispose();

      // 4. Spoofing another clientId with same paired identity key must be rejected by TS daemon
      final spoofClient = KiteonClient(KiteonClientOptions(
        url: pairing.url,
        clientId: 'spoofed-id',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
      ));
      await expectLater(spoofClient.connect(), throwsA(isA<KiteonClientException>()));
      await spoofClient.dispose();

      // 5. Reconnect WITHOUT pairingToken using pinned Ed25519 identity + afterSeq lossless sync + cancel
      final reconnected = KiteonClient(KiteonClientOptions(
        url: pairing.url,
        clientId: 'dart-phone-1',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
      ));
      final ready2 = await reconnected.connect();
      expect(ready2.paired, isTrue);

      final deltaBatch = await reconnected.subscribeThread(thread.threadId, afterSeq: seqBeforeDisconnect);
      expect(deltaBatch.events, isEmpty);
      expect(deltaBatch.latestSeq, equals(seqBeforeDisconnect));

      final subEv2 = reconnected.events.listen(timeline.applyEvent);
      final slowChunkFuture = reconnected.events.firstWhere(
        (e) => e.kind == 'message_chunk' && e.payload['text'] == 'Part 1...',
      );
      final cancelDoneFuture = reconnected.events.firstWhere((e) => e.kind == 'turn_completed');
      await reconnected.sendPrompt(thread.threadId, '[SLOW] cancel from dart');
      await slowChunkFuture.timeout(const Duration(seconds: 10));
      final cancelled = await reconnected.cancelTurn(thread.threadId);
      expect(cancelled, isTrue);
      final cancelDone = await cancelDoneFuture.timeout(const Duration(seconds: 10));
      expect(cancelDone.payload['stopReason'], equals('cancelled'));

      final updatedCfg = await reconnected.setMode(thread.threadId, 'plan');
      expect(updatedCfg.currentModeId, equals('plan'));

      // 6. Cross-language Dart -> TS multimodal ACP image attachment E2E
      final imgEchoFuture = reconnected.events.firstWhere(
        (e) => e.kind == 'message_chunk' && (e.payload['text'] as String? ?? '').contains('[images=1:image/png]'),
      );
      final imgDoneFuture = reconnected.events.firstWhere((e) => e.kind == 'turn_completed');
      final tinyPngB64 = base64Encode(const [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
      await reconnected.sendPrompt(
        thread.threadId,
        'Inspect screenshot',
        attachments: [
          PromptImageAttachment(mimeType: 'image/png', data: tinyPngB64, fileName: 'annotated.png'),
        ],
      );
      await imgEchoFuture.timeout(const Duration(seconds: 10));
      await imgDoneFuture.timeout(const Duration(seconds: 10));
      expect(
        timeline.entries.any(
          (e) =>
              e.kind == TimelineEntryKind.userMessage &&
              e.attachments.length == 1 &&
              e.attachments.first.fileName == 'annotated.png' &&
              e.attachments.first.sizeBytes == 12,
        ),
        isTrue,
      );

      await subEv2.cancel();
      await reconnected.dispose();
    } finally {
      await proc.stdin.close();
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill();
          return -1;
        },
      );
    }
  });

  test('Dart KiteonClient <-> TypeScript @kiteon/daemon multi-engine listEngines & same-thread handoff to zcode-acp',
      () async {
    final repoRoot = Directory('../../../../').resolveSymbolicLinksSync();
    final daemonScript = r'''
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DaemonCore, KiteonWsServer } from "./packages/daemon/dist/src/index.js";

const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-handoff-data-"));
const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-handoff-ws-"));
const fakeBuiltin = path.join(wsDir, "zcode-builtin.json");
fs.writeFileSync(fakeBuiltin, "{}", "utf8");
const fakeAgy = path.resolve("./packages/daemon/test/fake-acp-agent.mjs");
const zcodeAcpCli = path.resolve("./packages/adapters/zcode-acp/dist/src/cli.js");
const fakeZCode = path.resolve("./packages/adapters/zcode-acp/test/fake-zcode-server.mjs");

const core = new DaemonCore({
  dataDir,
  daemonName: "Multi-Engine Host",
  engines: [
    { id: "agy", name: "Antigravity (agy)", command: process.execPath, args: [fakeAgy] },
    {
      id: "zcode",
      name: "ZCode (zcode-acp)",
      command: process.execPath,
      args: [zcodeAcpCli, "--zcode-cli", fakeZCode, "--builtin-provider-config", fakeBuiltin],
    },
  ],
  defaultEngineId: "agy",
});
const server = new KiteonWsServer(core, { host: "127.0.0.1", port: 0 });
const addr = await server.start();
const wsUrl = `ws://127.0.0.1:${addr.port}${addr.wsPath}`;
const issued = core.issuePairingToken(60_000);
console.log(JSON.stringify({
  ready: true,
  wsUrl,
  pairingUri: issued.buildUri(wsUrl),
  wsDir,
}));

process.stdin.resume();
process.stdin.on("end", async () => {
  await server.close();
  await core.shutdown();
  fs.rmSync(dataDir, { recursive: true, force: true });
  fs.rmSync(wsDir, { recursive: true, force: true });
  process.exit(0);
});
''';

    final proc = await Process.start(
      'node',
      ['--input-type=module', '-e', daemonScript],
      workingDirectory: repoRoot,
    );

    final stderrBuf = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);

    try {
      final firstLine = await proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 15));

      final info = jsonDecode(firstLine) as Map<String, dynamic>;
      expect(info['ready'], isTrue, reason: 'Daemon stderr: $stderrBuf');

      final pairing = parsePairingUri(info['pairingUri'] as String);
      final wsDir = info['wsDir'] as String;
      final clientIdentity = await generateIdentityKeyPair();

      final client = KiteonClient(KiteonClientOptions(
        url: pairing.url,
        clientId: 'dart-handoff-phone',
        clientLabel: 'Dart Handoff Phone',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
        pairingToken: pairing.pairingToken,
      ));
      await client.connect();

      // 1. Discover engines
      final catalog = await client.listEngines();
      expect(catalog.defaultEngineId, equals('agy'));
      expect(catalog.engines.map((e) => e.id).toList(), equals(['agy', 'zcode']));
      expect(catalog.engines.first.isDefault, isTrue);

      // 2. Start thread on agy and run one turn
      final thread = await client.createThread(cwd: wsDir, engineId: 'agy');
      expect(thread.activeEngineId, equals('agy'));

      final timeline = ThreadTimelineState(threadId: thread.threadId);
      final subEv = client.events.listen(timeline.applyEvent);
      final initBatch = await client.subscribeThread(thread.threadId, afterSeq: 0);
      timeline.applySyncBatch(initBatch);
      expect(timeline.config.currentModeId, equals('default'));

      final turn1Done = client.events.firstWhere((e) => e.kind == 'turn_completed');
      await client.sendPrompt(thread.threadId, 'Analyze auth module on agy');
      await turn1Done.timeout(const Duration(seconds: 10));

      // 3. Switch same thread mid-conversation from agy -> zcode with handoff context + note
      final switched = await client.switchEngine(
        threadId: thread.threadId,
        engineId: 'zcode',
        includeHandoffContext: true,
        handoffNote: 'Write regression tests next',
      );
      expect(switched.thread.activeEngineId, equals('zcode'));
      expect(switched.segment.engineId, equals('zcode'));
      expect(switched.segment.handoffFromEngineId, equals('agy'));
      expect(switched.config.currentModeId, equals('build'));

      // Allow queued broadcast events (segment_started + config_update) to settle
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final handoffDivider = timeline.entries.lastWhere((e) => e.kind == TimelineEntryKind.segmentDivider);
      expect(handoffDivider.isHandoff, isTrue);
      expect(handoffDivider.previousEngineId, equals('agy'));
      expect(handoffDivider.engineId, equals('zcode'));
      expect(handoffDivider.handoffContextIncluded, isTrue);
      expect(handoffDivider.handoffPreview, isNotNull);
      expect(handoffDivider.handoffPreview, contains('recent msgs'));
      expect(handoffDivider.handoffPreview, contains('note'));
      // Stale agy config was replaced cleanly by zcode config
      expect(timeline.config.currentModeId, equals('build'));

      // Verify SWR cache roundtrip preserves handoff metadata
      final roundtripped = TimelineEntry.tryFromJson(handoffDivider.toJson());
      expect(roundtripped, isNotNull);
      expect(roundtripped!.isHandoff, isTrue);
      expect(roundtripped.previousEngineId, equals('agy'));
      expect(roundtripped.handoffContextIncluded, isTrue);
      expect(roundtripped.handoffPreview, equals(handoffDivider.handoffPreview));

      // 4. First prompt on zcode carries handoff context + note, while timeline user_message stays clean
      final turn2Done = client.events.firstWhere((e) => e.kind == 'turn_completed');
      await client.sendPrompt(thread.threadId, 'Proceed with zcode');
      await turn2Done.timeout(const Duration(seconds: 10));

      final zcodeTurn1 = timeline.entries.lastWhere((e) => e.kind == TimelineEntryKind.assistantTurn);
      expect(zcodeTurn1.text, contains('<kiteon_handoff_context>'));
      expect(zcodeTurn1.text, contains('Write regression tests next'));
      expect(zcodeTurn1.text, contains('Proceed with zcode'));

      final lastUser = timeline.entries.lastWhere((e) => e.kind == TimelineEntryKind.userMessage);
      expect(lastUser.text, equals('Proceed with zcode'));

      // 5. Second prompt on zcode must NOT re-inject handoff context (single-shot)
      final turn3Done = client.events.firstWhere((e) => e.kind == 'turn_completed');
      await client.sendPrompt(thread.threadId, 'Second zcode turn');
      await turn3Done.timeout(const Duration(seconds: 10));

      final zcodeTurn2 = timeline.entries.lastWhere((e) => e.kind == TimelineEntryKind.assistantTurn);
      expect(zcodeTurn2.text, isNot(contains('<kiteon_handoff_context>')));
      expect(zcodeTurn2.text, contains('Second zcode turn'));

      await subEv.cancel();
      await client.dispose();
    } finally {
      await proc.stdin.close();
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill();
          return -1;
        },
      );
    }
  });

  test('Dart KiteonClient <-> Node KiteonRelayServer <-> Node RelayUplinkClient + DaemonCore <-> zcode-acp E2EE & zero-plaintext capture',
      () async {
    final repoRoot = Directory('../../../../').resolveSymbolicLinksSync();
    final relayHostScript = r'''
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DaemonCore, RelayUplinkClient } from "./packages/daemon/dist/src/index.js";
import { KiteonRelayServer } from "./packages/relay/dist/src/index.js";

const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-relay-data-"));
const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-dart-relay-ws-"));
const fakeBuiltin = path.join(wsDir, "zcode-builtin.json");
fs.writeFileSync(fakeBuiltin, "{}", "utf8");
const zcodeAcpCli = path.resolve("./packages/adapters/zcode-acp/dist/src/cli.js");
const fakeZCode = path.resolve("./packages/adapters/zcode-acp/test/fake-zcode-server.mjs");

const observed = [];
const relayToken = "dart-e2e-relay-token";
const relay = new KiteonRelayServer({
  host: "127.0.0.1",
  port: 0,
  accessToken: relayToken,
  onObservedFrame: (ev) => observed.push(ev.payload),
});
const relayInfo = await relay.start();

const core = new DaemonCore({
  dataDir,
  daemonName: "Blind Relay Host",
  engines: [
    {
      id: "zcode",
      name: "ZCode (zcode-acp)",
      command: process.execPath,
      args: [zcodeAcpCli, "--zcode-cli", fakeZCode, "--builtin-provider-config", fakeBuiltin],
    },
  ],
  defaultEngineId: "zcode",
});

const uplink = new RelayUplinkClient({
  core,
  relayBaseUrl: relayInfo.baseUrl,
  accessToken: relayToken,
});
uplink.start();
await uplink.waitUntilConnected(5_000);

const issued = core.issuePairingToken(60_000);
// Deliberately embed an unreachable LAN URL alongside the live Blind Relay clientUrl
const pairingUri = issued.buildUri("ws://192.0.2.1:8765/ws", uplink.clientUrl);
console.log(JSON.stringify({
  ready: true,
  pairingUri,
  wsDir,
  rawPairingToken: issued.token,
}));

let buf = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  if (buf.includes("REPORT")) {
    const sentinels = [
      "DART_BLIND_RELAY_SECRET_98765",
      "ZCode echo:",
      "Renamed Over Relay",
      issued.token,
    ];
    let leaks = 0;
    for (const payload of observed) {
      for (const s of sentinels) {
        if (payload.includes(s)) leaks += 1;
      }
    }
    console.log(JSON.stringify({ report: true, observedCount: observed.length, leaks }));
  }
});
process.stdin.on("end", async () => {
  await uplink.stop();
  await relay.stop();
  await core.shutdown();
  fs.rmSync(dataDir, { recursive: true, force: true });
  fs.rmSync(wsDir, { recursive: true, force: true });
  process.exit(0);
});
''';

    final proc = await Process.start(
      'node',
      ['--input-type=module', '-e', relayHostScript],
      workingDirectory: repoRoot,
    );

    final stderrBuf = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);
    final lines = proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();

    try {
      final firstLine = await lines.first.timeout(const Duration(seconds: 15));
      final info = jsonDecode(firstLine) as Map<String, dynamic>;
      expect(info['ready'], isTrue, reason: 'Relay host stderr: $stderrBuf');

      final pairing = parsePairingUri(info['pairingUri'] as String);
      expect(pairing.relayUrl, isNotNull);
      final wsDir = info['wsDir'] as String;
      final clientIdentity = await generateIdentityKeyPair();

      // 1. Pair and connect purely over the Blind Relay endpoint
      final client = KiteonClient(KiteonClientOptions(
        url: pairing.relayUrl!,
        clientId: 'dart-relay-phone',
        clientLabel: 'Dart Relay Phone',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
        pairingToken: pairing.pairingToken,
      ));
      final ready = await client.connect();
      expect(ready.paired, isTrue);
      expect(ready.daemonName, equals('Blind Relay Host'));

      // 2. Create thread on zcode-acp, send sensitive prompt, verify decrypted reply, rename thread
      final thread = await client.createThread(cwd: wsDir, engineId: 'zcode');
      final timeline = ThreadTimelineState(threadId: thread.threadId);
      final subEv = client.events.listen(timeline.applyEvent);
      timeline.applySyncBatch(await client.subscribeThread(thread.threadId, afterSeq: 0));

      final doneFuture = client.events.firstWhere((e) => e.kind == 'turn_completed');
      await client.sendPrompt(thread.threadId, 'DART_BLIND_RELAY_SECRET_98765');
      await doneFuture.timeout(const Duration(seconds: 10));

      expect(
        timeline.entries.any(
          (e) =>
              e.kind == TimelineEntryKind.assistantTurn &&
              e.text.contains('ZCode echo: DART_BLIND_RELAY_SECRET_98765'),
        ),
        isTrue,
      );

      final renamed = await client.renameThread(threadId: thread.threadId, title: 'Renamed Over Relay');
      expect(renamed.title, equals('Renamed Over Relay'));
      final seqBeforeReconnect = timeline.lastSeq;

      await subEv.cancel();
      await client.dispose();

      // 3. Reconnect purely over Blind Relay WITHOUT pairingToken using pinned Ed25519 identity
      final client2 = KiteonClient(KiteonClientOptions(
        url: pairing.relayUrl!,
        clientId: 'dart-relay-phone',
        clientIdentity: clientIdentity,
        pinnedDaemonIdentityPub: pairing.daemonIdentityPub,
      ));
      expect((await client2.connect()).paired, isTrue);
      final delta = await client2.subscribeThread(thread.threadId, afterSeq: seqBeforeReconnect);
      expect(delta.thread.title, equals('Renamed Over Relay'));
      expect(delta.latestSeq, greaterThanOrEqualTo(seqBeforeReconnect));
      await client2.dispose();

      // 4. Verify zero-knowledge wire capture on the Node blind relay
      final reportFuture = lines.firstWhere((line) => line.contains('"report":true'));
      proc.stdin.writeln('REPORT');
      await proc.stdin.flush();
      final reportLine = await reportFuture.timeout(const Duration(seconds: 5));
      final report = jsonDecode(reportLine) as Map<String, dynamic>;
      expect(report['observedCount'] as int, greaterThanOrEqualTo(8));
      expect(report['leaks'], equals(0));
    } finally {
      await proc.stdin.close();
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill();
          return -1;
        },
      );
    }
  });
}
