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
}
