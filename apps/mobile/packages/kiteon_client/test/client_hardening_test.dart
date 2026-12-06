import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

Future<({HttpServer server, Uri wsUri, Stream<WebSocket> sockets})>
    _startWsServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final controller = StreamController<WebSocket>.broadcast();
  unawaited(() async {
    await for (final req in server) {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        if (!controller.isClosed) controller.add(ws);
      } else {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      }
    }
    await controller.close();
  }());
  return (
    server: server,
    wsUri: Uri.parse('ws://127.0.0.1:${server.port}/ws'),
    sockets: controller.stream
  );
}

Future<
    ({
      HttpServer server,
      WebSocket serverWs,
      KiteonClient client,
      EncryptedChannel daemonEnc
    })> _establishLoopbackClient({
  Future<void> Function(Map<String, Object?> msg,
          Future<void> Function(Map<String, Object?>) send)?
      onDecryptedMessage,
  Duration keepaliveInterval = const Duration(seconds: 25),
  Duration keepaliveTimeout = const Duration(seconds: 10),
  bool autoRecoverHistory = true,
}) async {
  final srv = await _startWsServer();
  final clientId = await generateIdentityKeyPair();
  final daemonId = await generateIdentityKeyPair();
  final daemonEph = await generateEphemeralKeyPair();
  final daemonNonce = randomBytes(kiteonNonceBytes);

  final encCompleter = Completer<EncryptedChannel>();
  final wsCompleter = Completer<WebSocket>();

  srv.sockets.listen((ws) {
    if (!wsCompleter.isCompleted) wsCompleter.complete(ws);
    EncryptedChannel? activeEnc;
    Future<void> sendQueue = Future<void>.value();
    Future<void> recvQueue = Future<void>.value();
    Future<void> sendEncrypted(Map<String, Object?> payload) {
      final completer = Completer<void>();
      sendQueue = sendQueue.then((_) async {
        try {
          final env = await activeEnc!.encryptJson(payload);
          ws.add(jsonEncode(env.toJson()));
          completer.complete();
        } catch (err, st) {
          completer.completeError(err, st);
        }
      });
      return completer.future;
    }

    ws.listen((raw) {
      recvQueue = recvQueue.then((_) async {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['type'] == 'client_hello') {
          final clientEphPub = fromBase64Url(msg['clientEphPub'] as String,
              expectedBytes: kiteonKeyBytes);
          final clientNonce = fromBase64Url(msg['clientNonce'] as String,
              expectedBytes: kiteonNonceBytes);
          final transcriptHash = await computeHandshakeTranscript(
            clientIdentityPub: clientId.publicKey,
            daemonIdentityPub: daemonId.publicKey,
            clientEphPub: clientEphPub,
            daemonEphPub: daemonEph.publicKey,
            clientNonce: clientNonce,
            daemonNonce: daemonNonce,
            clientId: 'cli_mock',
            clientLabel: 'Mock',
          );
          final shared =
              await computeSharedSecret(daemonEph.privateKey, clientEphPub);
          final keys = await deriveTransportKeys(shared, transcriptHash);
          activeEnc = EncryptedChannel(isClient: false, keys: keys);
          if (!encCompleter.isCompleted) {
            encCompleter.complete(activeEnc);
          }
          final serverSig = await signHandshake(
              'server', transcriptHash, daemonId.privateKey);
          ws.add(jsonEncode({
            'type': 'server_hello',
            'v': 1,
            'daemonIdentityPub': daemonId.publicKeyBase64Url,
            'daemonEphPub': daemonEph.publicKeyBase64Url,
            'daemonNonce': toBase64Url(daemonNonce),
            'serverSig': toBase64Url(serverSig),
          }));
        } else if (msg['type'] == 'client_auth') {
          ws.add(jsonEncode({
            'type': 'server_ready',
            'v': 1,
            'daemonId': 'daemon_mock',
            'daemonName': 'Mock',
            'paired': true,
          }));
        } else if (msg['type'] == 'enc' &&
            activeEnc != null &&
            onDecryptedMessage != null) {
          final env =
              EncryptedEnvelope.fromJson(msg.map((k, v) => MapEntry(k, v)));
          final decrypted = await activeEnc!.decryptJson(env);
          await onDecryptedMessage(decrypted, sendEncrypted);
        }
      });
    });
  });

  final client = KiteonClient(KiteonClientOptions(
    url: srv.wsUri.toString(),
    clientId: 'cli_mock',
    clientLabel: 'Mock',
    clientIdentity: clientId,
    pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
    keepaliveInterval: keepaliveInterval,
    keepaliveTimeout: keepaliveTimeout,
    autoRecoverHistory: autoRecoverHistory,
  ));

  await client.connect();
  final serverWs = await wsCompleter.future;
  final daemonEnc = await encCompleter.future;
  return (
    server: srv.server,
    serverWs: serverWs,
    client: client,
    daemonEnc: daemonEnc
  );
}

void main() {
  test(
      'P1-1: Invalid UTF-8 binary frame during handshake & after established fails cleanly without unhandled errors',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      final srv = await _startWsServer();
      final clientId = await generateIdentityKeyPair();
      final daemonId = await generateIdentityKeyPair();

      srv.sockets.listen((ws) {
        ws.listen((_) {
          // Send malformed UTF-8 bytes as a binary WebSocket frame
          ws.add(Uint8List.fromList([0xFF, 0xFE, 0xFD]));
        });
      });

      final client = KiteonClient(KiteonClientOptions(
        url: srv.wsUri.toString(),
        clientId: 'cli_1',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
      ));

      await expectLater(
        client.connect(),
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(client.connectionState, equals(KiteonConnectionState.error));
      await client.dispose();
      await srv.server.close(force: true);

      // Also test invalid UTF-8 after established
      final est = await _establishLoopbackClient();
      final errState = est.client.connectionStates
          .firstWhere((s) => s == KiteonConnectionState.error);
      est.serverWs.add(Uint8List.fromList([0xFF, 0xFE]));
      expect(await errState.timeout(const Duration(seconds: 2)),
          equals(KiteonConnectionState.error));
      await est.client.dispose();
      await est.server.close(force: true);
    }, (err, _) {
      uncaught.add(err);
    });

    expect(uncaught, isEmpty);
  });

  test(
      'P1-1: Concurrent connect() rejected & disconnect() during stalled ws.ready cleanly aborts and cancels timer',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      // Raw TCP server that accepts connections but never answers HTTP Upgrade -> stalls ws.ready
      final stalledTcp =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      stalledTcp.listen(accepted.add);

      final clientId = await generateIdentityKeyPair();
      final daemonId = await generateIdentityKeyPair();

      final client = KiteonClient(KiteonClientOptions(
        url: 'ws://127.0.0.1:${stalledTcp.port}/ws',
        clientId: 'cli_2',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
        connectTimeout: const Duration(milliseconds: 200),
      ));

      final f1 = client.connect();
      // Attach expectation BEFORE disconnect() completes f1 across an async gap
      final f1Expect = expectLater(
        f1,
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'DISCONNECTED')),
      );
      // Second concurrent connect() before first finishes must reject immediately
      await expectLater(
        client.connect(),
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'ALREADY_CONNECTING')),
      );

      // Disconnect while ws.ready is still hanging
      await client.disconnect();
      await f1Expect;
      expect(
          client.connectionState, equals(KiteonConnectionState.disconnected));

      // Wait past original connectTimeout to ensure timer was cancelled and does not flip state to error
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(
          client.connectionState, equals(KiteonConnectionState.disconnected));
      await client.dispose();
      for (final s in accepted) {
        s.destroy();
      }
      await stalledTcp.close();
    }, (err, _) {
      uncaught.add(err);
    });

    expect(uncaught, isEmpty);
  });

  test(
      'P1-2: subscribeThread + immediate dispose/disconnect rejects fast with zero unhandled errors',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      // Case A: dispose() while subscribeThread _request is pending
      final est1 = await _establishLoopbackClient();
      final subFuture1 = est1.client.subscribeThread('thr_1');
      final sub1Expect = expectLater(
        subFuture1,
        throwsA(isA<KiteonClientException>().having(
          (e) => e.code,
          'code',
          anyOf('DISCONNECTED', 'NOT_CONNECTED'),
        )),
      );
      // Yield a microtask so _subscribeThreadOnce registers its listener before dispose()
      await Future<void>.delayed(Duration.zero);
      await est1.client.dispose();
      await sub1Expect;
      await est1.server.close(force: true);

      // Case B: disconnect() AFTER response arrives (while waiting for sync_batch) must NOT hang 60s
      final srv = await _startWsServer();
      final clientId = await generateIdentityKeyPair();
      final daemonId = await generateIdentityKeyPair();
      final daemonEph = await generateEphemeralKeyPair();
      final daemonNonce = randomBytes(kiteonNonceBytes);

      late KiteonClient client;
      srv.sockets.listen((ws) {
        EncryptedChannel? daemonEnc;
        ws.listen((raw) async {
          final msg = jsonDecode(raw as String) as Map<String, Object?>;
          if (msg['type'] == 'client_hello') {
            final clientEphPub = fromBase64Url(msg['clientEphPub']! as String,
                expectedBytes: kiteonKeyBytes);
            final clientNonce = fromBase64Url(msg['clientNonce']! as String,
                expectedBytes: kiteonNonceBytes);
            final transcriptHash = await computeHandshakeTranscript(
              clientIdentityPub: clientId.publicKey,
              daemonIdentityPub: daemonId.publicKey,
              clientEphPub: clientEphPub,
              daemonEphPub: daemonEph.publicKey,
              clientNonce: clientNonce,
              daemonNonce: daemonNonce,
              clientId: 'cli_sub',
              clientLabel: 'Sub',
            );
            final shared =
                await computeSharedSecret(daemonEph.privateKey, clientEphPub);
            final keys = await deriveTransportKeys(shared, transcriptHash);
            daemonEnc = EncryptedChannel(isClient: false, keys: keys);
            final serverSig = await signHandshake(
                'server', transcriptHash, daemonId.privateKey);
            ws.add(jsonEncode({
              'type': 'server_hello',
              'v': 1,
              'daemonIdentityPub': daemonId.publicKeyBase64Url,
              'daemonEphPub': daemonEph.publicKeyBase64Url,
              'daemonNonce': toBase64Url(daemonNonce),
              'serverSig': toBase64Url(serverSig),
            }));
          } else if (msg['type'] == 'client_auth') {
            ws.add(jsonEncode({
              'type': 'server_ready',
              'v': 1,
              'daemonId': 'daemon_mock',
              'daemonName': 'Mock',
              'paired': true,
            }));
          } else if (msg['type'] == 'enc' && daemonEnc != null) {
            final req =
                await daemonEnc!.decryptJson(EncryptedEnvelope.fromJson(msg));
            if (req['type'] == 'subscribe_thread') {
              final respEnv = await daemonEnc!.encryptJson({
                'type': 'response',
                'reqId': req['reqId'],
                'ok': true,
                'result': {'subscribed': true},
              });
              ws.add(jsonEncode(respEnv.toJson()));
              // Deliberately do NOT send sync_batch; disconnect shortly after
              Future<void>.delayed(const Duration(milliseconds: 30),
                  () => unawaited(client.disconnect()));
            }
          }
        });
      });

      client = KiteonClient(KiteonClientOptions(
        url: srv.wsUri.toString(),
        clientId: 'cli_sub',
        clientLabel: 'Sub',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
      ));
      await client.connect();

      final sw = Stopwatch()..start();
      await expectLater(
        client.subscribeThread('thr_1'),
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'DISCONNECTED')),
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(2000));
      await client.dispose();
      await srv.server.close(force: true);
    }, (err, _) {
      uncaught.add(err);
    });

    expect(uncaught, isEmpty);
  });

  test(
      'P2-8: Plaintext handshake_error frame is rejected once session is established',
      () async {
    final est = await _establishLoopbackClient();
    final errState = est.client.connectionStates
        .firstWhere((s) => s == KiteonConnectionState.error);
    est.serverWs.add(jsonEncode({
      'type': 'handshake_error',
      'v': 1,
      'code': 'SPOOFED',
      'message': 'Plaintext injection after established',
    }));
    expect(await errState.timeout(const Duration(seconds: 2)),
        equals(KiteonConnectionState.error));
    expect(est.client.isConnected, isFalse);
    await est.client.dispose();
    await est.server.close(force: true);
  });

  test(
      'P1-6: ThreadTimelineState preserves tool title, avoids empty toolCallId collision, and guards malformed events',
      () {
    final state = ThreadTimelineState(threadId: 'thr_1');

    // Tool call with title, followed by update omitting title -> title preserved
    expect(
      state.applyEvent(const EventRecord(
        seq: 1,
        ts: 1,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'tool_call',
        payload: {
          'toolCallId': 'tc_1',
          'title': 'Read main.dart',
          'status': 'in_progress'
        },
      )),
      isTrue,
    );
    expect(
      state.applyEvent(const EventRecord(
        seq: 2,
        ts: 2,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'tool_call_update',
        payload: {'toolCallId': 'tc_1', 'status': 'completed'},
      )),
      isTrue,
    );
    expect(state.entries.length, equals(1));
    expect(state.entries.first.title, equals('Read main.dart'));
    expect(state.entries.first.status, equals('completed'));

    // Two tool calls with empty toolCallId -> must NOT collide on ""
    state.applyEvent(const EventRecord(
      seq: 3,
      ts: 3,
      threadId: 'thr_1',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {'toolCallId': '', 'title': 'Step A'},
    ));
    state.applyEvent(const EventRecord(
      seq: 4,
      ts: 4,
      threadId: 'thr_1',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {'toolCallId': '', 'title': 'Step B'},
    ));
    expect(state.entries.length, equals(3));

    // Malformed permission_request -> returns false, does NOT throw, does NOT corrupt lastSeq
    expect(
      state.applyEvent(const EventRecord(
        seq: 5,
        ts: 5,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_request',
        payload: {'bad': 'payload'},
      )),
      isFalse,
    );
    expect(state.lastSeq, equals(4));

    // Malformed diff inside tool_call -> skipped safely without throwing
    expect(
      state.applyEvent(const EventRecord(
        seq: 6,
        ts: 6,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'tool_call',
        payload: {
          'toolCallId': 'tc_diff',
          'title': 'Edit file',
          'diffs': [
            {'path': 'missing_new_text.dart'},
            {'path': 'ok.dart', 'newText': 'hello'},
          ],
        },
      )),
      isTrue,
    );
    expect(state.entries.last.diffs.length, equals(1));
    expect(state.entries.last.diffs.first.path, equals('ok.dart'));
  });

  test(
      'P3: Strict protocol parsing, handshake role validation, non-aliased HKDF keys, duplicate URI params',
      () async {
    expect(() => SyncBatch.fromJson(const {'threadId': 't1', 'latestSeq': 1}),
        throwsA(isA<FormatException>()));
    expect(
      () => EventRecord.fromJson(const {
        'seq': 1.5,
        'ts': 1,
        'threadId': 't1',
        'segmentId': 's1',
        'kind': 'user_message',
      }),
      throwsA(isA<FormatException>()),
    );

    final id = await generateIdentityKeyPair();
    final h = randomBytes(32);
    await expectLater(signHandshake('admin', h, id.privateKey),
        throwsA(isA<KiteonCryptoException>()));
    await expectLater(
      verifyHandshake('admin', h, Uint8List(64), id.publicKey),
      throwsA(isA<KiteonCryptoException>()),
    );

    final keys = await deriveTransportKeys(randomBytes(32), h);
    expect(identical(keys.c2dKey.buffer, keys.d2cKey.buffer), isFalse);

    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
  });

  test(
      'Cross-phase audit: applySyncBatch keeps authoritative status/permissions, ignores events on cached preview, isolates toolCallIds across segments, and applies live commands/usage',
      () {
    // 1. Historical unresolved permission_request in batch.events MUST NOT override authoritative idle/empty pendingPermissions
    final state = ThreadTimelineState(threadId: 'thr_auth_sync');
    state.applySyncBatch(const SyncBatch(
      threadId: 'thr_auth_sync',
      thread: ThreadSummary(
        threadId: 'thr_auth_sync',
        title: 'Recovered Thread',
        cwd: '/workspace/app',
        activeSegmentId: 'seg_2',
        activeEngineId: 'agy',
        status: 'idle',
        latestSeq: 3,
        createdAt: 1,
        updatedAt: 3,
      ),
      segments: [
        EngineSegment(
            segmentId: 'seg_1',
            engineId: 'agy',
            engineSessionId: 's1',
            cwd: '/workspace/app',
            startedAt: 1),
        EngineSegment(
            segmentId: 'seg_2',
            engineId: 'agy',
            engineSessionId: 's2',
            cwd: '/workspace/app',
            startedAt: 2),
      ],
      config: SessionConfigSnapshot(currentModeId: 'code'),
      pendingPermissions: [],
      latestSeq: 3,
      events: [
        EventRecord(
          seq: 1,
          ts: 1,
          threadId: 'thr_auth_sync',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'shared_id',
            'title': 'Segment 1 Tool',
            'status': 'completed'
          },
        ),
        EventRecord(
          seq: 2,
          ts: 2,
          threadId: 'thr_auth_sync',
          segmentId: 'seg_1',
          kind: 'permission_request',
          payload: {
            'requestId': 'stale_perm_before_restart',
            'title': 'Stale Permission',
            'options': [
              {'optionId': 'allow', 'name': 'Allow'},
            ],
          },
        ),
        EventRecord(
          seq: 3,
          ts: 3,
          threadId: 'thr_auth_sync',
          segmentId: 'seg_2',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'shared_id',
            'title': 'Segment 2 Tool',
            'status': 'in_progress'
          },
        ),
      ],
    ));
    expect(state.status, equals('idle'));
    expect(state.pendingPermissions, isEmpty);
    // Tool call IDs in seg_1 vs seg_2 must stay distinct!
    expect(state.entries.length, equals(2));
    expect(state.entries[0].title, equals('Segment 1 Tool'));
    expect(state.entries[1].title, equals('Segment 2 Tool'));

    // Updating shared_id in seg_2 must not touch seg_1's entry
    state.applyEvent(const EventRecord(
      seq: 4,
      ts: 4,
      threadId: 'thr_auth_sync',
      segmentId: 'seg_2',
      kind: 'tool_call_update',
      payload: {'toolCallId': 'shared_id', 'status': 'completed'},
    ));
    expect(state.entries[0].title, equals('Segment 1 Tool'));
    expect(state.entries[1].status, equals('completed'));

    // Live usage_update and commands_update advance lastSeq and update contextUsed/availableCommands
    expect(
      state.applyEvent(const EventRecord(
        seq: 5,
        ts: 5,
        threadId: 'thr_auth_sync',
        segmentId: 'seg_2',
        kind: 'usage_update',
        payload: {'used': 1500, 'size': 32000},
      )),
      isTrue,
    );
    expect(
      state.applyEvent(const EventRecord(
        seq: 6,
        ts: 6,
        threadId: 'thr_auth_sync',
        segmentId: 'seg_2',
        kind: 'commands_update',
        payload: {
          'commands': [
            {'name': 'plan', 'description': 'Plan mode'},
          ],
        },
      )),
      isTrue,
    );
    expect(state.lastSeq, equals(6));
    expect(state.config.contextUsed, equals(1500));
    expect(state.config.contextSize, equals(32000));
    expect(state.config.availableCommands.map((c) => c.name), equals(['plan']));

    // 2. Cached preview ignores live events until replaced by an authoritative SyncBatch
    final cached = ThreadTimelineState(threadId: 'thr_auth_sync')
      ..hydrateCachedPreview(
        title: state.title,
        config: state.config,
        entries: state.entries,
      );
    expect(cached.isCachedPreview, isTrue);
    final cachedCountBefore = cached.entries.length;
    expect(
      cached.applyEvent(const EventRecord(
        seq: 7,
        ts: 7,
        threadId: 'thr_auth_sync',
        segmentId: 'seg_2',
        kind: 'user_message',
        payload: {'text': 'Should be ignored while cached'},
      )),
      isFalse,
    );
    expect(cached.isCachedPreview, isTrue);
    expect(cached.entries.length, equals(cachedCountBefore));
    expect(cached.lastSeq, equals(0));

    // 3. Phase 3 Batch 2 P2-5 regression: handoff segment_started resets error status & stale config
    final errState = ThreadTimelineState(threadId: 'thr_err_handoff');
    errState.applyEvent(const EventRecord(
      seq: 1,
      ts: 1,
      threadId: 'thr_err_handoff',
      segmentId: 'seg_1',
      kind: 'config_update',
      payload: {
        'currentModeId': 'architect',
        'contextUsed': 5000,
        'contextSize': 32000
      },
    ));
    errState.applyEvent(const EventRecord(
      seq: 2,
      ts: 2,
      threadId: 'thr_err_handoff',
      segmentId: 'seg_1',
      kind: 'error',
      payload: {'message': 'Engine A failed'},
    ));
    expect(errState.status, equals('error'));
    errState.applyEvent(const EventRecord(
      seq: 3,
      ts: 3,
      threadId: 'thr_err_handoff',
      segmentId: 'seg_2',
      kind: 'segment_started',
      payload: {
        'engineId': 'zcode',
        'previousEngineId': 'agy',
        'handoff': true,
        'handoffContextIncluded': true,
        'handoffPreview': '1 recent msg',
      },
    ));
    expect(errState.status, equals('idle'));
    expect(errState.config.currentModeId, isNull);
    expect(errState.config.contextUsed, isNull);
  });

  test(
      'Phase 4 Batch 1: computeRelayChannelId cross-language parity & strict relayUrl pairing URI validation',
      () async {
    // Same daemonIdentityPub from packages/protocol/test-vectors/e2ee-v1.json
    final daemonPubHex =
        'e7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0';
    final daemonPub = Uint8List.fromList([
      for (var i = 0; i < daemonPubHex.length; i += 2)
        int.parse(daemonPubHex.substring(i, i + 2), radix: 16),
    ]);
    final channelId = await computeRelayChannelId(daemonPub);
    expect(channelId, equals('BDCywFe-5q2Ck5FjjTYW3-NHNGtfd-aVWmQxf381KHU'));
    expect(channelId.length, equals(43));
    expect(fromBase64Url(channelId, expectedBytes: 32).length, equals(32));

    // Round-trip pairing URI with optional relayUrl
    final dpk = toBase64Url(daemonPub);
    final tok = toBase64Url(randomBytes(32));
    final relayUrl = 'wss://relay.example.com/c/$channelId';
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://192.168.1.50:8765/ws',
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: 'Workstation',
      relayUrl: relayUrl,
    ));
    final parsed = parsePairingUri(uri);
    expect(parsed.url, equals('ws://192.168.1.50:8765/ws'));
    expect(parsed.relayUrl, equals(relayUrl));

    // Strict port :0 and malformed relayUrl checks
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A0%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&url=ws%3A%2F%2F%5B%3A%3A1%5D%3A0%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
        'kiteon://pair?v=1&url=ws%3A%2F%2F192.168.1.50%3A8765%2Fws&dpk=$dpk&tok=$tok&relay=https%3A%2F%2Fbad.example',
      ),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
        'kiteon://pair?v=1&url=ws%3A%2F%2F192.168.1.50%3A8765%2Fws&dpk=$dpk&tok=$tok&relay=wss%3A%2F%2Frelay.example%3A0%2Fc%2F$channelId',
      ),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
        'kiteon://pair?v=1&url=ws%3A%2F%2F192.168.1.50%3A8765%2Fws&dpk=$dpk&tok=$tok&relay=wss%3A%2F%2Fa.example%2Fc%2F1&relay=wss%3A%2F%2Fb.example%2Fc%2F2',
      ),
      throwsA(isA<KiteonCryptoException>()),
    );
    // P3-9 parity regressions: trailing '#', empty ':', and bare '@' authority rejected identically to TS
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws%23&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri(
          'kiteon://pair?v=1&url=ws%3A%2F%2F%40%5B%3A%3A1%5D%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
  });

  test(
      'Round 1 audit: disconnect mid-send produces zero unhandled zone errors, disposed client rejects connect(), and pairing URI bounds enforced',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      final est = await _establishLoopbackClient();
      // Start ping() and listThreads() back-to-back, then disconnect immediately while _sendEncrypted is queued.
      final pingFuture = est.client.ping();
      final listFuture = est.client.listThreads();
      await est.client.disconnect();
      await expectLater(
        pingFuture,
        throwsA(isA<KiteonClientException>().having(
            (e) => e.code, 'code', anyOf('DISCONNECTED', 'NOT_CONNECTED'))),
      );
      await expectLater(
        listFuture,
        throwsA(isA<KiteonClientException>().having(
            (e) => e.code, 'code', anyOf('DISCONNECTED', 'NOT_CONNECTED'))),
      );

      await est.client.dispose();
      await expectLater(
        est.client.connect(),
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'DISPOSED')),
      );
      await est.server.close(force: true);
    }, (err, _) {
      uncaught.add(err);
    });
    expect(uncaught, isEmpty);

    // Pairing URI > 4096 chars rejected; daemonName sanitized and capped to <= 80 chars
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    expect(
      () => parsePairingUri(
        'kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok&name=${'x' * 4200}',
      ),
      throwsA(isA<KiteonCryptoException>()),
    );
    final sanitized = parsePairingUri(
      'kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok&name=${Uri.encodeQueryComponent('Host\n\x07${'A' * 120}')}',
    );
    expect(sanitized.daemonName, isNotNull);
    expect(sanitized.daemonName!.length,
        lessThanOrEqualTo(kiteonMaxDaemonNameLength));
    expect(RegExp(r'[\x00-\x1F\x7F]').hasMatch(sanitized.daemonName!), isFalse);
  });

  test(
      'Live E2E Bug #2 regression: thought -> tool_call -> message_chunk stays strictly chronological',
      () {
    final timeline = ThreadTimelineState(threadId: 'thr_order');
    EventRecord ev(int seq, String kind, Map<String, Object?> payload) =>
        EventRecord(
          seq: seq,
          ts: seq * 1000,
          threadId: 'thr_order',
          segmentId: 'seg_1',
          kind: kind,
          payload: payload,
        );

    timeline
        .applyEvent(ev(1, 'user_message', {'text': 'Add multiply to math.js'}));
    timeline
        .applyEvent(ev(2, 'thought_chunk', {'text': 'Locating math.js...'}));
    timeline.applyEvent(ev(3, 'tool_call', {
      'toolCallId': 'tc_1',
      'title': 'Read math.js',
      'status': 'in_progress'
    }));
    timeline.applyEvent(ev(
        4, 'tool_call_update', {'toolCallId': 'tc_1', 'status': 'completed'}));
    timeline.applyEvent(ev(5, 'tool_call', {
      'toolCallId': 'tc_2',
      'title': 'Edit math.js',
      'status': 'completed'
    }));
    timeline.applyEvent(ev(6, 'message_chunk', {'text': 'Added '}));
    // Updating an already-existing tool in-place MUST NOT split the trailing assistant reply!
    timeline.applyEvent(ev(7, 'tool_call_update',
        {'toolCallId': 'tc_2', 'title': 'Edited math.js'}));
    timeline.applyEvent(ev(8, 'message_chunk', {'text': 'multiply(a, b).'}));
    timeline.applyEvent(ev(9, 'turn_completed', {'stopReason': 'end_turn'}));

    final entries = timeline.entries;
    expect(
      entries.map((e) => e.kind).toList(),
      equals([
        TimelineEntryKind.userMessage,
        TimelineEntryKind.assistantTurn, // pre-tool reasoning
        TimelineEntryKind.toolCall, // tc_1
        TimelineEntryKind.toolCall, // tc_2
        TimelineEntryKind.assistantTurn, // post-tool final reply
      ]),
    );
    expect(entries[1].thought, equals('Locating math.js...'));
    expect(entries[1].text, isEmpty);
    expect(entries[1].stopReason, equals('end_turn'));
    expect(entries[3].title, equals('Edited math.js'));
    expect(entries[4].text, equals('Added multiply(a, b).'));
    expect(entries[4].stopReason, equals('end_turn'));
  });

  test('UsageReportSnapshot parsing, bounds, and getUsage E2EE RPC round-trip',
      () async {
    final parsed = UsageReportSnapshot.fromJson({
      'fetchedAt': 1730000000000,
      'source': 'paseo',
      'providers': [
        {
          'id': 'claude_main',
          'providerId': 'claude',
          'displayName': 'Claude Code',
          'planLabel': 'Max',
          'status': 'available',
          'windows': [
            {
              'id': '5h',
              'label': '5h Window',
              'usedPercent': 35.0,
              'resetsAt': '2026-11-28T18:00:00Z',
              'tone': 'ok',
              'durationSeconds': 18000,
            },
            {
              'id': 'wk',
              'label': 'Weekly',
              'remainingPercent': 120.0,
              'tone': 'warning',
              'durationSeconds': -5,
            },
            {'id': 'bad', 'label': 'NaN metric', 'usedPercent': 'not-a-num', 'durationSeconds': '7d'},
          ],
          'notes': ['Extra: \$5.00'],
        },
        'skip-non-map',
      ],
      'localSummary': {
        'activeThreads': 2,
        'totalThreads': 5,
        'byEngine': {'claude': 3, 'codex': 2},
      },
    });
    expect(parsed.source, equals('paseo'));
    expect(parsed.providers.length, equals(1));
    final p = parsed.providers.first;
    expect(p.id, equals('claude_main'));
    expect(p.planLabel, equals('Max'));
    expect(p.windows.length, equals(3));
    expect(p.windows[0].usedPercent, equals(35.0));
    expect(p.windows[0].remainingPercent, equals(65.0));
    expect(p.windows[1].remainingPercent, equals(100.0));
    expect(p.windows[1].usedPercent, equals(0.0));
    // Optional window length: forwarded when a positive integer, dropped otherwise.
    expect(p.windows[0].durationSeconds, equals(18000));
    expect(p.windows[1].durationSeconds, isNull);
    expect(p.windows[2].durationSeconds, isNull);
    expect(p.windows[2].usedPercent, isNull);
    expect(p.windows[2].remainingPercent, isNull);
    expect(p.notes, equals(['Extra: \$5.00']));
    expect(parsed.localSummary.activeThreads, equals(2));
    expect(parsed.localSummary.totalThreads, equals(5));
    expect(parsed.localSummary.byEngine, equals({'claude': 3, 'codex': 2}));

    // P2-2 regression: caps oversized lists/maps and clamps negative thread counts to 0
    final bounded = UsageReportSnapshot.fromJson({
      'fetchedAt': -5,
      'source': 'paseo',
      'providers': [
        for (var i = 0; i < 40; i++)
          {
            'id': 'p_$i',
            'providerId': 'p_$i',
            'displayName': 'P $i',
            'status': 'available',
            'windows': [
              for (var w = 0; w < 20; w++)
                {'id': 'w_$w', 'label': 'W $w', 'remainingPercent': 50},
            ],
            'notes': [for (var n = 0; n < 15; n++) 'note_$n'],
          },
      ],
      'localSummary': {
        'activeThreads': -3,
        'totalThreads': -1,
        'byEngine': {for (var e = 0; e < 40; e++) 'eng_$e': e == 0 ? -9 : e},
      },
    });
    expect(bounded.fetchedAt, equals(0));
    expect(bounded.providers.length, equals(UsageReportSnapshot.maxProviders));
    expect(bounded.providers.first.windows.length,
        equals(UsageProviderReport.maxWindowsPerProvider));
    expect(bounded.providers.first.notes.length,
        equals(UsageProviderReport.maxNotesPerProvider));
    expect(bounded.localSummary.activeThreads, equals(0));
    expect(bounded.localSummary.totalThreads, equals(0));
    expect(bounded.localSummary.byEngine.length,
        equals(UsageLocalSummary.maxEngines));
    expect(bounded.localSummary.byEngine['eng_0'], equals(0));

    // Loopback E2EE getUsage RPC round-trip
    final srv = await _startWsServer();
    final clientId = await generateIdentityKeyPair();
    final daemonId = await generateIdentityKeyPair();
    final daemonEph = await generateEphemeralKeyPair();
    final daemonNonce = randomBytes(kiteonNonceBytes);
    bool? receivedForceRefresh;

    srv.sockets.listen((ws) {
      EncryptedChannel? daemonEnc;
      ws.listen((raw) async {
        final msg = jsonDecode(raw as String) as Map<String, Object?>;
        if (msg['type'] == 'client_hello') {
          final clientEphPub = fromBase64Url(msg['clientEphPub']! as String,
              expectedBytes: kiteonKeyBytes);
          final clientNonce = fromBase64Url(msg['clientNonce']! as String,
              expectedBytes: kiteonNonceBytes);
          final transcriptHash = await computeHandshakeTranscript(
            clientIdentityPub: clientId.publicKey,
            daemonIdentityPub: daemonId.publicKey,
            clientEphPub: clientEphPub,
            daemonEphPub: daemonEph.publicKey,
            clientNonce: clientNonce,
            daemonNonce: daemonNonce,
            clientId: 'cli_usage',
            clientLabel: 'Usage',
          );
          final shared =
              await computeSharedSecret(daemonEph.privateKey, clientEphPub);
          final keys = await deriveTransportKeys(shared, transcriptHash);
          daemonEnc = EncryptedChannel(isClient: false, keys: keys);
          final serverSig = await signHandshake(
              'server', transcriptHash, daemonId.privateKey);
          ws.add(jsonEncode({
            'type': 'server_hello',
            'v': 1,
            'daemonIdentityPub': daemonId.publicKeyBase64Url,
            'daemonEphPub': daemonEph.publicKeyBase64Url,
            'daemonNonce': toBase64Url(daemonNonce),
            'serverSig': toBase64Url(serverSig),
          }));
        } else if (msg['type'] == 'client_auth') {
          ws.add(jsonEncode({
            'type': 'server_ready',
            'v': 1,
            'daemonId': 'daemon_usage',
            'daemonName': 'Usage Host',
            'paired': true,
          }));
        } else if (msg['type'] == 'enc' && daemonEnc != null) {
          final req =
              await daemonEnc!.decryptJson(EncryptedEnvelope.fromJson(msg));
          if (req['type'] == 'get_usage') {
            receivedForceRefresh = req['forceRefresh'] as bool?;
            final respEnv = await daemonEnc!.encryptJson({
              'type': 'response',
              'reqId': req['reqId'],
              'ok': true,
              'result': {
                'usage': {
                  'fetchedAt': 1730000001000,
                  'source': 'paseo',
                  'providers': [
                    {
                      'id': 'codex',
                      'providerId': 'codex',
                      'displayName': 'Codex',
                      'status': 'available',
                      'windows': [
                        {'id': '5h', 'label': '5h', 'remainingPercent': 80},
                      ],
                    },
                  ],
                  'localSummary': {
                    'activeThreads': 1,
                    'totalThreads': 2,
                    'byEngine': {'codex': 2}
                  },
                },
              },
            });
            ws.add(jsonEncode(respEnv.toJson()));
          }
        }
      });
    });

    final client = KiteonClient(KiteonClientOptions(
      url: srv.wsUri.toString(),
      clientId: 'cli_usage',
      clientLabel: 'Usage',
      clientIdentity: clientId,
      pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
    ));
    await client.connect();
    final snap = await client.getUsage(forceRefresh: true);
    expect(receivedForceRefresh, isTrue);
    expect(snap.source, equals('paseo'));
    expect(snap.providers.single.displayName, equals('Codex'));
    expect(snap.providers.single.windows.single.remainingPercent, equals(80.0));
    expect(snap.localSummary.activeThreads, equals(1));
    await client.dispose();
    await srv.server.close(force: true);
  });

  test(
      'ThreadTimelineState preserves toolName, rawInput, rawOutput, subagent steps/merge, richer title & cache round-trip',
      () {
    final state = ThreadTimelineState(threadId: 'thr_sub');
    // 1. Initial launch marker with rawInput prompt -> synthesizes SubagentInfo
    state.applyEvent(const EventRecord(
      seq: 1,
      ts: 1000,
      threadId: 'thr_sub',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'tc_agent_1',
        'name': 'Agent',
        'kind': 'subagent',
        'title': 'Explore: Audit streaming UI',
        'status': 'in_progress',
        'rawInput': {
          'subagent_type': 'Explore',
          'description': 'Audit streaming UI',
          'prompt': 'Inspect conversation_turn_widgets.dart and report issues.',
        },
      },
    ));
    expect(state.entries.length, equals(1));
    final first = state.entries.single;
    expect(first.toolName, equals('Agent'));
    expect(first.toolKind, equals('subagent'));
    expect(first.subagent?.agentType, equals('Explore'));
    expect(first.subagent?.prompt, contains('conversation_turn_widgets.dart'));

    // 2. Provider subagent update enriches with steps & live activity; bare title must NOT overwrite richer title!
    state.applyEvent(const EventRecord(
      seq: 2,
      ts: 2000,
      threadId: 'thr_sub',
      segmentId: 'seg_1',
      kind: 'tool_call_update',
      payload: {
        'toolCallId': 'tc_agent_1',
        'title': 'Agent',
        'status': 'completed',
        'rawOutput': 'Found 2 issues in mobile stream.',
        'subagent': {
          'id': 'sub_1',
          'status': 'completed',
          'currentActivity': 'Read conversation_turn_widgets.dart',
          'stepCount': 2,
          'steps': [
            {
              'id': 's1',
              'kind': 'tool',
              'title': 'Read conversation_turn_widgets.dart',
              'toolKind': 'read',
              'status': 'completed'
            },
            {
              'id': 's2',
              'kind': 'message',
              'text': 'Found 2 issues in mobile stream.'
            },
          ],
          'result': 'Found 2 issues in mobile stream.',
        },
      },
    ));

    final merged = state.entries.single;
    expect(merged.title, equals('Explore: Audit streaming UI'));
    expect(merged.status, equals('completed'));
    expect(merged.rawOutput, equals('Found 2 issues in mobile stream.'));
    expect(merged.subagent?.id, equals('sub_1'));
    expect(merged.subagent?.agentType, equals('Explore'));
    expect(merged.subagent?.prompt, contains('conversation_turn_widgets.dart'));
    expect(merged.subagent?.effectiveStepCount, equals(2));
    expect(merged.subagent?.steps.length, equals(2));
    expect(merged.subagent?.result, equals('Found 2 issues in mobile stream.'));

    // 3. Cache JSON round-trip preserves subagent & tool IO cleanly
    final roundTripped = TimelineEntry.tryFromJson(merged.toJson());
    expect(roundTripped, isNotNull);
    expect(roundTripped!.toolName, equals('Agent'));
    expect(roundTripped.rawOutput, equals('Found 2 issues in mobile stream.'));
    expect(roundTripped.subagent?.id, equals('sub_1'));
    expect(roundTripped.subagent?.steps.length, equals(2));

    // 4. Audit P1-1 & P2-8 regressions:
    //    (a) Early fallback subagent_<id> row coalesces into real toolCallId without duplicate rows.
    //    (b) Terminal status resists late in_progress regression, and truncated snapshot preserves fuller steps.
    final coalesceState = ThreadTimelineState(threadId: 'thr_coalesce');
    coalesceState.applyEvent(const EventRecord(
      seq: 1,
      ts: 1000,
      threadId: 'thr_coalesce',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'subagent_sub_late',
        'name': 'Agent',
        'kind': 'subagent',
        'status': 'in_progress',
        'subagent': {
          'id': 'sub_late',
          'status': 'in_progress',
          'stepCount': 2,
          'steps': [
            {
              'id': 'st1',
              'kind': 'tool',
              'title': 'Read a.dart',
              'status': 'completed'
            },
            {
              'id': 'st2',
              'kind': 'tool',
              'title': 'Read b.dart',
              'status': 'completed'
            },
          ],
        },
      },
    ));
    coalesceState.applyEvent(const EventRecord(
      seq: 2,
      ts: 2000,
      threadId: 'thr_coalesce',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'tc_real_99',
        'name': 'Agent',
        'kind': 'subagent',
        'title': 'Plan: Late linked',
        'status': 'completed',
        'subagent': {
          'id': 'sub_late',
          'agentType': 'Plan',
          'status': 'completed',
          'stepCount': 3,
          'steps': [
            {
              'id': 'st1',
              'kind': 'tool',
              'title': 'Read a.dart',
              'status': 'completed'
            },
            {
              'id': 'st2',
              'kind': 'tool',
              'title': 'Read b.dart',
              'status': 'completed'
            },
            {'id': 'st3', 'kind': 'message', 'text': 'Done'},
          ],
        },
      },
    ));
    // Must coalesce into 1 single entry upgraded to real toolCallId!
    expect(coalesceState.entries.length, equals(1));
    expect(coalesceState.entries.single.id, equals('tc_real_99'));
    expect(coalesceState.entries.single.status, equals('completed'));
    expect(coalesceState.entries.single.subagent?.steps.length, equals(3));

    // Late out-of-order truncated in_progress snapshot must NOT regress status or discard earlier steps!
    coalesceState.applyEvent(const EventRecord(
      seq: 3,
      ts: 2500,
      threadId: 'thr_coalesce',
      segmentId: 'seg_1',
      kind: 'tool_call_update',
      payload: {
        'toolCallId': 'tc_real_99',
        'status': 'in_progress',
        'subagent': {
          'id': 'sub_late',
          'status': 'in_progress',
          'truncated': true,
          'steps': [
            {'id': 'st3', 'kind': 'message', 'text': 'Done'},
          ],
        },
      },
    ));
    expect(coalesceState.entries.single.status, equals('completed'));
    expect(coalesceState.entries.single.subagent?.status, equals('completed'));
    expect(coalesceState.entries.single.subagent?.steps.length, equals(3));

    // 5. Case-insensitive PascalCase rawInput/rawOutput synthesis for ACP invoke_subagent & swarm add
    final agyState = ThreadTimelineState(threadId: 'thr_agy_sub');
    agyState.applyEvent(const EventRecord(
      seq: 1,
      ts: 3000,
      threadId: 'thr_agy_sub',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'call_inv_1',
        'name': 'invoke_subagent',
        'title': 'invoke_subagent',
        'kind': 'other',
        'status': 'in_progress',
        'rawInput': {
          'TypeName': 'research',
          'Role': 'Codebase Researcher',
          'Prompt': 'Inspect all subagent call sites.',
        },
      },
    ));
    agyState.applyEvent(const EventRecord(
      seq: 2,
      ts: 3500,
      threadId: 'thr_agy_sub',
      segmentId: 'seg_1',
      kind: 'tool_call_update',
      payload: {
        'toolCallId': 'call_inv_1',
        'status': 'completed',
        'rawOutput': {'Output': 'Launched research subagent.'},
      },
    ));
    final invEntry = agyState.entries.single;
    expect(invEntry.subagent?.agentType, equals('research'));
    expect(invEntry.subagent?.description, equals('Codebase Researcher'));
    expect(invEntry.subagent?.prompt, equals('Inspect all subagent call sites.'));
    expect(invEntry.subagent?.result, equals('Launched research subagent.'));
    expect(invEntry.subagent?.status, equals('completed'));

    // swarm(action: add) synthesizes subagent and preserves identity across rawInput-free updates;
    // swarm(action: status) stays a normal non-subagent tool call.
    agyState.applyEvent(const EventRecord(
      seq: 3,
      ts: 4000,
      threadId: 'thr_agy_sub',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'call_swarm_add',
        'name': 'swarm',
        'kind': 'other',
        'status': 'in_progress',
        'rawInput': {
          'action': 'add',
          'name': 'reviewer',
          'brief': 'Audit authentication module.',
        },
      },
    ));
    agyState.applyEvent(const EventRecord(
      seq: 4,
      ts: 4200,
      threadId: 'thr_agy_sub',
      segmentId: 'seg_1',
      kind: 'tool_call_update',
      payload: {
        'toolCallId': 'call_swarm_add',
        'status': 'completed',
        'rawOutput': 'Worker reviewer started.',
      },
    ));
    agyState.applyEvent(const EventRecord(
      seq: 5,
      ts: 4300,
      threadId: 'thr_agy_sub',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'call_swarm_status',
        'name': 'swarm',
        'kind': 'other',
        'status': 'completed',
        'rawInput': {'action': 'status'},
      },
    ));
    final swarmAdd = agyState.entries[1];
    expect(swarmAdd.subagent?.agentType, equals('reviewer'));
    expect(swarmAdd.subagent?.prompt, equals('Audit authentication module.'));
    expect(swarmAdd.subagent?.result, equals('Worker reviewer started.'));
    expect(swarmAdd.subagent?.status, equals('completed'));
    expect(agyState.entries[2].subagent, isNull);
  });

  test(
      'PendingPermission parses interactive question/plan metadata and ThreadTimelineState retains ask_question options',
      () {
    final qPerm = PendingPermission.fromJson({
      'requestId': 'perm_q_1',
      'threadId': 'thr_1',
      'segmentId': 'seg_1',
      'title': 'Pick a color',
      'kind': 'question',
      'interactionType': 'question',
      'description': 'Choose your preferred theme accent.',
      'questions': [
        {
          'header': 'Color',
          'question': 'Pick a color',
          'multiSelect': false,
          'allowOther': false,
          'options': [
            {
              'label': 'Red',
              'description': 'Warm red',
              'optionId': 'repaseo:q:0:0'
            },
            {
              'label': 'Blue',
              'description': 'Cool blue',
              'optionId': 'repaseo:q:0:1'
            },
          ],
        },
      ],
      'options': [
        {'optionId': 'repaseo:q:0:0', 'name': 'Red', 'kind': 'allow_once'},
        {'optionId': 'repaseo:q:0:1', 'name': 'Blue', 'kind': 'allow_once'},
        {
          'optionId': 'repaseo:q:0:decline',
          'name': 'Decline',
          'kind': 'reject_once'
        },
      ],
      'createdAt': 1700000000000,
    });
    expect(qPerm.isQuestion, isTrue);
    expect(qPerm.isPlan, isFalse);
    expect(qPerm.description, equals('Choose your preferred theme accent.'));
    expect(qPerm.questions.length, equals(1));
    expect(qPerm.questions.first.header, equals('Color'));
    expect(qPerm.questions.first.allowOther, isFalse);
    expect(qPerm.questions.first.options.length, equals(2));
    expect(qPerm.questions.first.options[1].optionId, equals('repaseo:q:0:1'));

    final planPerm = PendingPermission.fromJson({
      'requestId': 'perm_plan_1',
      'threadId': 'thr_1',
      'segmentId': 'seg_1',
      'title': 'Refactor auth module',
      'interactionType': 'plan',
      'description': '## Plan\n1. Split parser\n2. Add tests',
      'options': [
        {'optionId': 'allow', 'name': 'Approve plan', 'kind': 'allow_once'},
        {'optionId': 'deny', 'name': 'Reject', 'kind': 'reject_once'},
      ],
      'createdAt': 1700000000001,
    });
    expect(planPerm.isPlan, isTrue);
    expect(planPerm.description, contains('Split parser'));

    // ThreadTimelineState preserves nested options inside ask_question rawInput.questions
    final timeline = ThreadTimelineState(threadId: 'thr_ask');
    timeline.applyEvent(const EventRecord(
      seq: 1,
      ts: 1000,
      threadId: 'thr_ask',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'tc_ask_1',
        'name': 'ask_question',
        'title': 'ask_question',
        'status': 'completed',
        'rawInput': {
          'questions': [
            {
              'question': 'Which database should we use?',
              'is_multi_select': false,
              'options': ['SQLite', 'PostgreSQL'],
            },
          ],
        },
      },
    ));
    final entry = timeline.entries.single;
    final rawQs = entry.rawInput?['questions'];
    expect(rawQs, isA<List<Object?>>());
    final firstQ = (rawQs! as List<Object?>).single as Map<String, Object?>;
    expect(firstQ['question'], equals('Which database should we use?'));
    expect(firstQ['options'], equals(['SQLite', 'PostgreSQL']));

    // Audit P2-10 regression: malformed diff/option entries do not crash PendingPermission.fromJson,
    // and up to 24 options are preserved per question.
    final resilient = PendingPermission.fromJson({
      'requestId': 'perm_resilient',
      'threadId': 'thr_1',
      'segmentId': 'seg_1',
      'title': 'Resilient card',
      'diffs': [
        {'bad': 'missing path and newText'},
        {'path': 'lib/a.dart', 'newText': 'ok'},
      ],
      'options': [
        {'missingId': true},
        {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
      ],
      'questions': [
        {
          'question': 'Many options',
          'options': [for (var i = 0; i < 24; i++) 'Option $i'],
        },
      ],
      'createdAt': 1,
    });
    expect(resilient.diffs.length, equals(1));
    expect(resilient.options.length, equals(1));
    expect(resilient.questions.single.options.length, equals(24));
  });

  test(
      'ADR 0006: workspace/project protocol models, ThreadSummary optional fields, and workspace RPCs round-trip',
      () async {
    // 1. Model serialization & backwards compatibility
    final legacyThread = ThreadSummary.fromJson({
      'threadId': 'thr_legacy',
      'title': 'Legacy ACP',
      'cwd': '/workspace/acp',
      'activeSegmentId': 'seg_1',
      'activeEngineId': 'agy',
      'status': 'idle',
      'latestSeq': 1,
      'createdAt': 10,
      'updatedAt': 20,
    });
    expect(legacyThread.workspaceId, isNull);
    expect(legacyThread.projectId, isNull);
    expect(legacyThread.toJson().containsKey('workspaceId'), isFalse);

    final enriched = ThreadSummary.fromJson({
      'threadId': 'thr_ws',
      'title': 'Worktree Tab',
      'cwd': '/worktrees/feat-tabs',
      'activeSegmentId': 'seg_2',
      'activeEngineId': 'claude',
      'status': 'running',
      'latestSeq': 5,
      'createdAt': 10,
      'updatedAt': 30,
      'projectId': 'proj_1',
      'projectName': 'Demo Repo',
      'workspaceId': 'ws_wt_1',
      'workspaceTitle': 'Tabs Feature',
      'workspaceKind': 'worktree',
      'branch': 'feat/tabs',
    });
    expect(enriched.workspaceId, equals('ws_wt_1'));
    expect(enriched.workspaceKind, equals('worktree'));
    expect(enriched.branch, equals('feat/tabs'));
    final copyIdle = enriched.copyWith(status: 'idle');
    expect(copyIdle.status, equals('idle'));
    expect(copyIdle.workspaceId, equals('ws_wt_1'));
    expect(copyIdle.projectName, equals('Demo Repo'));

    final dir = WorkspaceDirectorySnapshot.fromJson({
      'supported': true,
      'projects': [
        {
          'projectId': 'proj_1',
          'name': 'Demo Repo',
          'rootPath': '/workspace/demo',
          'kind': 'git'
        },
        {'bad': 'missingId'},
      ],
      'workspaces': [
        {
          'workspaceId': 'ws_wt_1',
          'title': 'Tabs Feature',
          'cwd': '/worktrees/feat-tabs',
          'projectId': 'proj_1',
          'projectName': 'Demo Repo',
          'kind': 'worktree',
          'branch': 'feat/tabs',
          'pinned': true,
          'updatedAt': 500,
        },
      ],
    });
    expect(dir.supported, isTrue);
    expect(dir.projects.length, equals(1));
    expect(dir.workspaces.single.isWorktree, isTrue);
    expect(dir.workspaces.single.pinned, isTrue);

    // 2. Encrypted wire round-trip for list_workspaces, create_workspace, rename_workspace, archive_workspace,
    //    create_thread(workspaceId), and live workspaces_updated push.
    final seenClientTypes = <String>[];
    final seenCreateThreadBodies = <Map<String, Object?>>[];
    final est = await _establishLoopbackClient(
      onDecryptedMessage: (msg, send) async {
        final type = msg['type'] as String? ?? '';
        final reqId = msg['reqId'] as String? ?? '';
        seenClientTypes.add(type);
        if (type == 'list_workspaces') {
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'supported': true,
              'projects': [
                {
                  'projectId': 'proj_1',
                  'name': 'Demo Repo',
                  'rootPath': '/workspace/demo',
                  'kind': 'git'
                },
              ],
              'workspaces': [
                {
                  'workspaceId': 'ws_1',
                  'title': 'main',
                  'cwd': '/workspace/demo',
                  'projectId': 'proj_1',
                  'projectName': 'Demo Repo',
                  'kind': 'directory',
                  'branch': 'main',
                },
              ],
            },
          });
        } else if (type == 'create_workspace') {
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'workspace': {
                'workspaceId': 'ws_2',
                'title': msg['title'] ?? 'feat/new',
                'cwd': '/worktrees/feat-new',
                'projectId': msg['projectId'],
                'projectName': 'Demo Repo',
                'kind': msg['kind'],
                'branch': msg['branchName'],
              },
            },
          });
          await send({
            'type': 'workspaces_updated',
            'projects': [
              {
                'projectId': 'proj_1',
                'name': 'Demo Repo',
                'rootPath': '/workspace/demo',
                'kind': 'git'
              },
            ],
            'workspaces': [
              {
                'workspaceId': 'ws_2',
                'title': msg['title'] ?? 'feat/new',
                'cwd': '/worktrees/feat-new',
                'projectId': msg['projectId'],
                'projectName': 'Demo Repo',
                'kind': msg['kind'],
                'branch': msg['branchName'],
              },
            ],
          });
        } else if (type == 'rename_workspace') {
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'workspace': {
                'workspaceId': msg['workspaceId'],
                'title': msg['title'],
                'cwd': '/worktrees/feat-new',
                'projectId': 'proj_1',
                'projectName': 'Demo Repo',
                'kind': 'worktree',
              },
            },
          });
        } else if (type == 'archive_workspace') {
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'archived': true, 'workspaceId': msg['workspaceId']},
          });
        } else if (type == 'create_thread') {
          seenCreateThreadBodies.add(msg);
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'thread': {
                'threadId': 'thr_new_1',
                'title': msg['title'] ?? 'New Tab',
                'cwd': msg['cwd'],
                'activeSegmentId': 'seg_1',
                'activeEngineId': 'claude',
                'status': 'idle',
                'latestSeq': 0,
                'createdAt': 100,
                'updatedAt': 100,
                if (msg['workspaceId'] != null)
                  'workspaceId': msg['workspaceId'],
              },
            },
          });
        }
      },
    );

    try {
      final liveUpdates = <WorkspaceDirectorySnapshot>[];
      final sub = est.client.workspaceUpdates.listen(liveUpdates.add);

      final listed = await est.client.listWorkspaces();
      expect(listed.supported, isTrue);
      expect(listed.workspaces.single.workspaceId, equals('ws_1'));

      final createdWs = await est.client.createWorkspace(
        kind: 'worktree',
        projectId: 'proj_1',
        mode: 'branch-off',
        branchName: 'feat/new',
        baseBranch: 'origin/main',
        title: 'New Worktree',
      );
      expect(createdWs.workspaceId, equals('ws_2'));
      expect(createdWs.title, equals('New Worktree'));

      final renamedWs = await est.client
          .renameWorkspace(workspaceId: 'ws_2', title: 'Renamed WT');
      expect(renamedWs.title, equals('Renamed WT'));

      final createdTab = await est.client.createThread(
        cwd: '/worktrees/feat-new',
        workspaceId: 'ws_2',
        title: 'Tab A',
      );
      expect(createdTab.workspaceId, equals('ws_2'));
      expect(seenCreateThreadBodies.single['workspaceId'], equals('ws_2'));

      await est.client.archiveWorkspace('ws_2');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveUpdates.length, equals(1));
      expect(liveUpdates.single.supported, isTrue);
      expect(
          seenClientTypes,
          equals([
            'list_workspaces',
            'create_workspace',
            'rename_workspace',
            'create_thread',
            'archive_workspace'
          ]));

      await sub.cancel();
    } finally {
      await est.client.dispose();
      await est.server.close(force: true);
    }
  });

  test(
      'KiteonClient keepalive pings, terminates silent dead peer, and transmits syncEpoch / fullReset',
      () async {
    var pingCount = 0;
    var dropPongs = false;
    final seenSubscribeBodies = <Map<String, Object?>>[];

    final est = await _establishLoopbackClient(
      onDecryptedMessage: (msg, send) async {
        final type = msg['type'];
        if (type == 'ping') {
          pingCount += 1;
          if (!dropPongs) {
            await send({
              'type': 'pong',
              if (msg['reqId'] != null) 'reqId': msg['reqId'],
              'ts': msg['ts'],
              'serverTs': DateTime.now().millisecondsSinceEpoch,
            });
          }
        } else if (type == 'subscribe_thread') {
          seenSubscribeBodies.add(msg);
          final reqId = msg['reqId'] as String;
          await send({
            'type': 'sync_batch',
            'threadId': msg['threadId'],
            'thread': {
              'threadId': msg['threadId'],
              'title': 'Epoch Thread',
              'cwd': '/ws',
              'activeSegmentId': 'seg_1',
              'activeEngineId': 'agy',
              'status': 'idle',
              'latestSeq': 5,
              'createdAt': 10,
              'updatedAt': 20,
            },
            'segments': const <Object?>[],
            'events': const <Object?>[],
            'latestSeq': 5,
            'pendingPermissions': const <Object?>[],
            'config': const <String, Object?>{},
            'syncEpoch': 'paseo:inst1:ep1:0',
            'fullReset': msg['syncEpoch'] != 'paseo:inst1:ep1:0',
          });
          await send({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'subscribed': true},
          });
        }
      },
      keepaliveInterval: const Duration(milliseconds: 60),
      keepaliveTimeout: const Duration(milliseconds: 90),
    );

    try {
      // 1. subscribeThread sends syncEpoch and parses syncEpoch + fullReset
      final b1 = await est.client.subscribeThread('thr_ep',
          afterSeq: 3, syncEpoch: 'paseo:inst1:ep1:0');
      expect(
          seenSubscribeBodies.last['syncEpoch'], equals('paseo:inst1:ep1:0'));
      expect(b1.syncEpoch, equals('paseo:inst1:ep1:0'));
      expect(b1.fullReset, isFalse);

      final b2 = await est.client.subscribeThread('thr_ep',
          afterSeq: 3, syncEpoch: 'paseo:stale:ep0:0');
      expect(b2.fullReset, isTrue);

      // 2. Keepalive sends periodic encrypted ping while peer answers pong -> stays connected
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(pingCount, greaterThanOrEqualTo(1));
      expect(est.client.isConnected, isTrue);

      // 3. When peer drops pongs silently -> keepalive terminates socket into error state
      dropPongs = true;
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (est.client.isConnected && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(est.client.isConnected, isFalse);
      expect(est.client.connectionState, equals(KiteonConnectionState.error));
    } finally {
      await est.client.dispose();
      await est.server.close(force: true);
    }
  });

  test(
      'History pages apply atomically, preserve live events, and fail without advancing partial state',
      () async {
    Map<String, Object?> eventJson(String threadId, int seq) => {
          'seq': seq,
          'ts': 1000 + seq,
          'threadId': threadId,
          'segmentId': 'seg_1',
          'kind': 'user_message',
          'payload': {'text': 'message $seq'},
        };
    Map<String, Object?> threadJson(String threadId, int latestSeq) => {
          'threadId': threadId,
          'title': threadId,
          'cwd': '/workspace/app',
          'activeSegmentId': 'seg_1',
          'activeEngineId': 'fake',
          'status': 'idle',
          'latestSeq': latestSeq,
          'createdAt': 100,
          'updatedAt': 1000 + latestSeq,
        };

    final historyRequests = <String>[];
    final est =
        await _establishLoopbackClient(onDecryptedMessage: (msg, send) async {
      final type = msg['type'];
      final threadId = msg['threadId'] as String? ?? '';
      if (type == 'subscribe_thread') {
        await send({
          'type': 'sync_batch',
          'threadId': threadId,
          'thread': threadJson(threadId, 4),
          'segments': const [],
          'events': [eventJson(threadId, 3), eventJson(threadId, 4)],
          'latestSeq': 4,
          'pendingPermissions': const [],
          'config': const {},
          'syncEpoch': 'acp:daemon:1',
          'hasOlder': true,
          'historyCursor': '3',
        });
        await send({
          'type': 'response',
          'reqId': msg['reqId'],
          'ok': true,
          'result': {'subscribed': true},
        });
        return;
      }
      if (type == 'get_thread_history') {
        historyRequests.add('${msg['threadId']}:${msg['cursor']}');
        if (threadId == 'thr_broken') {
          await send({
            'type': 'response',
            'reqId': msg['reqId'],
            'ok': false,
            'error': {
              'code': 'HISTORY_UNAVAILABLE',
              'message': 'simulated history failure'
            },
          });
          return;
        }
        await send({'type': 'event', 'event': eventJson(threadId, 5)});
        if (threadId == 'thr_history') {
          await send({
            'type': 'thread_updated',
            'thread': {
              ...threadJson(threadId, 5),
              'title': 'Latest live title',
            },
          });
        }
        if (threadId == 'thr_deleted') {
          await send({'type': 'thread_deleted', 'threadId': threadId});
        }
        await send({
          'type': 'response',
          'reqId': msg['reqId'],
          'ok': true,
          'result': {
            'threadId': threadId,
            'events': [eventJson(threadId, 1), eventJson(threadId, 2)],
            'hasOlder': false,
            'syncEpoch': 'acp:daemon:1',
          },
        });
      }
    });
    final observedBatches = <SyncBatch>[];
    final sub = est.client.syncBatches.listen(observedBatches.add);
    final liveFive = est.client.events.firstWhere(
        (event) => event.threadId == 'thr_history' && event.seq == 5);
    try {
      final recovered = await est.client.subscribeThread('thr_history');
      expect(recovered.hasOlder, isFalse);
      expect(recovered.fullReset, isTrue);
      expect(recovered.thread.title, equals('Latest live title'));
      expect(recovered.thread.latestSeq, equals(5));
      expect(recovered.latestSeq, equals(4));
      final staleSummary = ThreadSummary.fromJson({
        ...threadJson('thr_history', 3),
        'title': 'Stale captured title',
      });
      expect(recovered.withThreadSummary(staleSummary).thread.title,
          equals('Latest live title'));
      expect(recovered.events.map((event) => event.seq),
          orderedEquals([1, 2, 3, 4]));
      final timeline = ThreadTimelineState(threadId: 'thr_history')
        ..applySyncBatch(recovered);
      final live = await liveFive.timeout(const Duration(seconds: 2));
      expect(timeline.applyEvent(live), isTrue);
      expect(timeline.lastSeq, equals(5));
      expect(
        timeline.entries.map((entry) => entry.text),
        orderedEquals(
            ['message 1', 'message 2', 'message 3', 'message 4', 'message 5']),
      );

      final broken = await est.client.subscribeThread('thr_broken');
      expect(broken.hasOlder, isTrue);
      expect(broken.historyError, contains('HISTORY_UNAVAILABLE'));
      final preserved = ThreadTimelineState(threadId: 'thr_broken')
        ..applySyncBatch(SyncBatch(
          threadId: 'thr_broken',
          thread: ThreadSummary.fromJson(threadJson('thr_broken', 1)),
          segments: const [],
          events: const [
            EventRecord(
              seq: 1,
              ts: 1001,
              threadId: 'thr_broken',
              segmentId: 'seg_1',
              kind: 'user_message',
              payload: {'text': 'preserved'},
            ),
          ],
          latestSeq: 1,
          pendingPermissions: const [],
          config: const SessionConfigSnapshot(),
          syncEpoch: 'acp:daemon:1',
        ));
      preserved.applySyncBatch(broken);
      expect(preserved.lastSeq, equals(1));
      expect(preserved.entries.single.text, equals('preserved'));

      final deleted = await est.client.subscribeThread('thr_deleted');
      expect(deleted.hasOlder, isTrue);
      expect(deleted.historyError, contains('THREAD_NOT_FOUND'));
      expect(observedBatches, hasLength(3));
      expect(
          observedBatches
              .where((batch) => batch.hasOlder && batch.historyError == null),
          isEmpty);
      expect(historyRequests,
          orderedEquals(['thr_history:3', 'thr_broken:3', 'thr_deleted:3']));
    } finally {
      await sub.cancel();
      await est.client.dispose();
      await est.server.close(force: true);
    }
  });

  test(
      'Cancelling history recovery releases the per-thread subscribe queue immediately',
      () async {
    final historyStarted = Completer<void>();
    final releaseHistory = Completer<void>();
    var subscribeCount = 0;
    Map<String, Object?> summaryJson() => {
          'threadId': 'thr_cancel',
          'title': 'Cancel recovery',
          'cwd': '/workspace/app',
          'activeSegmentId': 'seg_1',
          'activeEngineId': 'fake',
          'status': 'idle',
          'latestSeq': 0,
          'createdAt': 100,
          'updatedAt': 100,
        };
    final est =
        await _establishLoopbackClient(onDecryptedMessage: (msg, send) async {
      final type = msg['type'];
      if (type == 'unsubscribe_thread') {
        await send({
          'type': 'response',
          'reqId': msg['reqId'],
          'ok': true,
          'result': {'unsubscribed': true},
        });
        return;
      }
      if (type == 'subscribe_thread') {
        subscribeCount += 1;
        final truncated = subscribeCount == 1;
        await send({
          'type': 'sync_batch',
          'threadId': 'thr_cancel',
          'thread': summaryJson(),
          'segments': const [],
          'events': const [],
          'latestSeq': 0,
          'pendingPermissions': const [],
          'config': const {},
          'syncEpoch': 'acp:daemon:1',
          if (truncated) 'hasOlder': true,
          if (truncated) 'historyCursor': '1',
        });
        await send({
          'type': 'response',
          'reqId': msg['reqId'],
          'ok': true,
          'result': {'subscribed': true},
        });
        return;
      }
      if (type == 'get_thread_history') {
        historyStarted.complete();
        unawaited(() async {
          await releaseHistory.future;
          await send({
            'type': 'response',
            'reqId': msg['reqId'],
            'ok': false,
            'error': {
              'code': 'HISTORY_CANCELLED',
              'message': 'released after cancellation'
            },
          });
        }());
      }
    });
    try {
      final first = est.client.subscribeThread('thr_cancel');
      final firstExpect = expectLater(
        first,
        throwsA(isA<KiteonClientException>()
            .having((e) => e.code, 'code', 'HISTORY_CANCELLED')),
      );
      await historyStarted.future.timeout(const Duration(seconds: 1));
      await est.client.unsubscribeThread('thr_cancel');
      await firstExpect;
      await est.client
          .subscribeThread('thr_cancel')
          .timeout(const Duration(seconds: 1));
      expect(subscribeCount, equals(2));
    } finally {
      if (!releaseHistory.isCompleted) releaseHistory.complete();
      await est.client.dispose();
      await est.server.close(force: true);
    }
  });

  test(
      'ThreadTimelineState incremental cache hydration preserves entries on matching syncEpoch and resets on fullReset',
      () {
    // 1. Hydrate incremental-safe cached timeline with an existing tool_call
    final tl = ThreadTimelineState(threadId: 'thr_inc');
    tl.hydrateCachedPreview(
      title: 'Cached Title',
      config: const SessionConfigSnapshot(),
      lastSeq: 10,
      syncEpoch: 'paseo:i1:ep1:0',
      activeSegmentId: 'seg_1',
      canResumeIncremental: true,
      entries: const [
        TimelineEntry(
            id: 'usr_1',
            seq: 1,
            kind: TimelineEntryKind.userMessage,
            text: 'Old prompt'),
        TimelineEntry(
          id: 'tc_1',
          seq: 10,
          kind: TimelineEntryKind.toolCall,
          title: 'Edit a.dart',
          status: 'completed',
        ),
      ],
    );
    expect(tl.isCachedPreview, isTrue);
    expect(tl.canResumeIncremental, isTrue);
    expect(tl.lastSeq, equals(10));
    expect(tl.syncEpoch, equals('paseo:i1:ep1:0'));

    const threadSummary = ThreadSummary(
      threadId: 'thr_inc',
      title: 'Live Title',
      cwd: '/ws',
      activeSegmentId: 'seg_1',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 11,
      createdAt: 1,
      updatedAt: 2,
    );

    // 2. Apply matching syncEpoch incremental delta (updates existing tool + appends new message)
    tl.applySyncBatch(const SyncBatch(
      threadId: 'thr_inc',
      thread: threadSummary,
      segments: [],
      latestSeq: 11,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'paseo:i1:ep1:0',
      fullReset: false,
      events: [
        EventRecord(
          seq: 11,
          ts: 200,
          threadId: 'thr_inc',
          segmentId: 'seg_1',
          kind: 'message_chunk',
          payload: {'text': 'Delta reply'},
        ),
      ],
    ));
    expect(tl.isCachedPreview, isFalse);
    expect(tl.lastSeq, equals(11));
    expect(tl.entries.length, equals(3));
    expect(tl.entries[0].text, equals('Old prompt'));
    expect(tl.entries[2].text, equals('Delta reply'));

    // 3. Apply fullReset=true (or epoch change) -> wipes old entries cleanly
    tl.applySyncBatch(const SyncBatch(
      threadId: 'thr_inc',
      thread: threadSummary,
      segments: [],
      latestSeq: 2,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'paseo:i2:ep1:0',
      fullReset: true,
      events: [
        EventRecord(
          seq: 2,
          ts: 300,
          threadId: 'thr_inc',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Fresh after restart'},
        ),
      ],
    ));
    expect(tl.syncEpoch, equals('paseo:i2:ep1:0'));
    expect(tl.lastSeq, equals(2));
    expect(tl.entries.length, equals(1));
    expect(tl.entries.single.text, equals('Fresh after restart'));
  });

  test(
      'KiteonClientOptions(autoRecoverHistory: false) delivers tail SyncBatch immediately without calling get_thread_history',
      () async {
    var historyCalls = 0;
    final est = await _establishLoopbackClient(
      autoRecoverHistory: false,
      onDecryptedMessage: (msg, send) async {
        if (msg['type'] == 'subscribe_thread') {
          await send({
            'type': 'sync_batch',
            'threadId': 'thr_tail',
            'thread': {
              'threadId': 'thr_tail',
              'title': 'Long tail',
              'cwd': '/workspace/app',
              'activeSegmentId': 'seg_1',
              'activeEngineId': 'fake',
              'status': 'idle',
              'latestSeq': 5,
              'createdAt': 100,
              'updatedAt': 500,
            },
            'segments': const [],
            'events': const [
              {
                'seq': 4,
                'ts': 1004,
                'threadId': 'thr_tail',
                'segmentId': 'seg_1',
                'kind': 'user_message',
                'payload': {'text': 'tail question'},
              },
              {
                'seq': 5,
                'ts': 1005,
                'threadId': 'thr_tail',
                'segmentId': 'seg_1',
                'kind': 'message_chunk',
                'payload': {'text': 'tail answer'},
              },
            ],
            'latestSeq': 5,
            'pendingPermissions': const [],
            'config': const {},
            'syncEpoch': 'paseo:1:ep:0',
            'hasOlder': true,
            'historyCursor': '3',
          });
          await send({
            'type': 'response',
            'reqId': msg['reqId'],
            'ok': true,
            'result': {'subscribed': true},
          });
          return;
        }
        if (msg['type'] == 'get_thread_history') {
          historyCalls += 1;
          await send({
            'type': 'response',
            'reqId': msg['reqId'],
            'ok': true,
            'result': {
              'threadId': 'thr_tail',
              'events': const <Object>[],
              'hasOlder': false,
              'syncEpoch': 'paseo:1:ep:0',
            },
          });
        }
      },
    );
    final observed = <SyncBatch>[];
    final sub = est.client.syncBatches.listen(observed.add);
    try {
      final batch = await est.client.subscribeThread('thr_tail');
      expect(historyCalls, equals(0));
      expect(batch.hasOlder, isTrue);
      expect(batch.historyCursor, equals('3'));
      expect(batch.historyError, isNull);
      expect(batch.events.map((e) => e.seq), orderedEquals([4, 5]));
      await Future<void>.delayed(Duration.zero);
      expect(observed, hasLength(1));
      expect(observed.single.hasOlder, isTrue);
    } finally {
      await sub.cancel();
      await est.client.dispose();
      await est.server.close(force: true);
    }
  });

  test(
      'ThreadTimelineState.prependOlderHistoryPage merges split turns/tools, shifts live indices, and guards syncEpoch',
      () {
    const summary = ThreadSummary(
      threadId: 'thr_page',
      title: 'Paged',
      cwd: '/ws',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'running',
      latestSeq: 13,
      createdAt: 100,
      updatedAt: 200,
    );
    final tl = ThreadTimelineState(threadId: 'thr_page');
    tl.applySyncBatch(const SyncBatch(
      threadId: 'thr_page',
      thread: summary,
      segments: [],
      latestSeq: 13,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:1',
      hasOlder: true,
      historyCursor: '8',
      events: [
        EventRecord(
          seq: 9,
          ts: 1009,
          threadId: 'thr_page',
          segmentId: 'seg_1',
          kind: 'message_chunk',
          payload: {'text': ' world'},
        ),
        EventRecord(
          seq: 10,
          ts: 1010,
          threadId: 'thr_page',
          segmentId: 'seg_1',
          kind: 'tool_call_update',
          payload: {
            'toolCallId': 'tc_split',
            'status': 'completed',
            'rawOutput': 'done',
          },
        ),
        EventRecord(
          seq: 13,
          ts: 1013,
          threadId: 'thr_page',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_live',
            'title': 'Running live',
            'status': 'in_progress',
          },
        ),
      ],
    ));
    expect(tl.hasOlderHistory, isTrue);
    expect(tl.olderHistoryCursor, equals('8'));
    expect(tl.toCacheJson()['historyComplete'], isFalse);
    final revAfterTail = tl.revision;

    // Epoch mismatch is rejected without mutating state.
    expect(
      tl.prependOlderHistoryPage(const ThreadHistoryPage(
        threadId: 'thr_page',
        events: [],
        hasOlder: false,
        syncEpoch: 'ep:stale',
      )),
      isFalse,
    );
    expect(tl.revision, equals(revAfterTail));
    expect(tl.hasOlderHistory, isTrue);

    // Prepend page 1 containing the earlier half of both the assistant turn and tc_split.
    expect(
      tl.prependOlderHistoryPage(const ThreadHistoryPage(
        threadId: 'thr_page',
        syncEpoch: 'ep:1',
        hasOlder: true,
        nextCursor: '4',
        events: [
          EventRecord(
            seq: 5,
            ts: 1005,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'user_message',
            payload: {'text': 'Mid prompt'},
          ),
          EventRecord(
            seq: 6,
            ts: 1006,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'tc_split',
              'title': 'Read config',
              'name': 'read_file',
              'rawInput': {'path': 'a.dart'},
              'status': 'in_progress',
            },
          ),
          EventRecord(
            seq: 7,
            ts: 1007,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'thought_chunk',
            payload: {'text': 'Checking...'},
          ),
          EventRecord(
            seq: 8,
            ts: 1008,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'message_chunk',
            payload: {'text': 'Hello'},
          ),
        ],
      )),
      isTrue,
    );
    expect(tl.revision, greaterThan(revAfterTail));
    expect(tl.hasOlderHistory, isTrue);
    expect(tl.olderHistoryCursor, equals('4'));
    // Expected entries: user(5), merged assistantTurn(Hello world), deduplicated tc_split, tc_live
    expect(tl.entries.length, equals(4));
    expect(tl.entries[0].text, equals('Mid prompt'));
    expect(tl.entries[1].kind, equals(TimelineEntryKind.assistantTurn));
    expect(tl.entries[1].thought, equals('Checking...'));
    expect(tl.entries[1].text, equals('Hello world'));
    expect(tl.entries[2].id, equals('tc_split'));
    expect(tl.entries[2].title, equals('Read config'));
    expect(tl.entries[2].toolName, equals('read_file'));
    expect(tl.entries[2].status, equals('completed'));
    expect(tl.entries[2].rawOutput, equals('done'));
    expect(tl.entries[3].id, equals('tc_live'));

    // Subsequent live tool_call_update must update shifted tc_live in place!
    expect(
      tl.applyEvent(const EventRecord(
        seq: 14,
        ts: 1014,
        threadId: 'thr_page',
        segmentId: 'seg_1',
        kind: 'tool_call_update',
        payload: {
          'toolCallId': 'tc_live',
          'status': 'completed',
          'rawOutput': 'live_ok',
        },
      )),
      isTrue,
    );
    expect(tl.entries.length, equals(4));
    expect(tl.entries[3].status, equals('completed'));
    expect(tl.entries[3].rawOutput, equals('live_ok'));

    // Prepend final page 2 reaching origin: closed older assistant turn stays separate,
    // and historyComplete flips true.
    expect(
      tl.prependOlderHistoryPage(const ThreadHistoryPage(
        threadId: 'thr_page',
        syncEpoch: 'ep:1',
        hasOlder: false,
        events: [
          EventRecord(
            seq: 1,
            ts: 1001,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'user_message',
            payload: {'text': 'First prompt'},
          ),
          EventRecord(
            seq: 2,
            ts: 1002,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'message_chunk',
            payload: {'text': 'First reply'},
          ),
          EventRecord(
            seq: 3,
            ts: 1003,
            threadId: 'thr_page',
            segmentId: 'seg_1',
            kind: 'turn_completed',
            payload: {'stopReason': 'end_turn'},
          ),
        ],
      )),
      isTrue,
    );
    expect(tl.hasOlderHistory, isFalse);
    expect(tl.olderHistoryCursor, isNull);
    expect(tl.entries.length, equals(6));
    expect(tl.entries[0].text, equals('First prompt'));
    expect(tl.entries[1].text, equals('First reply'));
    expect(tl.toCacheJson()['historyComplete'], isTrue);
  });

  test(
      'P1 audit regressions (#1, #6, #7): resetGeneration increments on reset, split thought->message sets thoughtEndedAt, and completed older tool status survives null-status tail update',
      () {
    const summary = ThreadSummary(
      threadId: 'thr_f',
      title: 'Edge Merge',
      cwd: '/ws',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 22,
      createdAt: 100,
      updatedAt: 200,
    );
    final tl = ThreadTimelineState(threadId: 'thr_f');
    final initialResetGen = tl.resetGeneration;
    tl.hydrateCachedPreview(
      title: 'Cached',
      config: const SessionConfigSnapshot(),
      entries: const [],
    );
    expect(tl.resetGeneration, equals(initialResetGen + 1));

    tl.applySyncBatch(const SyncBatch(
      threadId: 'thr_f',
      thread: summary,
      segments: [],
      latestSeq: 22,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:same',
      fullReset: true,
      hasOlder: true,
      historyCursor: '19',
      events: [
        EventRecord(
          seq: 20,
          ts: 2005,
          threadId: 'thr_f',
          segmentId: 'seg_1',
          kind: 'message_chunk',
          payload: {'text': 'Answer text'},
        ),
        EventRecord(
          seq: 21,
          ts: 2006,
          threadId: 'thr_f',
          segmentId: 'seg_1',
          kind: 'tool_call_update',
          payload: {
            'toolCallId': 'tc_term',
            'rawOutput': 'trailing metadata',
          },
        ),
      ],
    ));
    expect(tl.resetGeneration, equals(initialResetGen + 2));
    // Before prepending, tail-only tool_call_update without status defaulted to in_progress.
    expect(tl.entries[1].status, equals('in_progress'));

    expect(
      tl.prependOlderHistoryPage(const ThreadHistoryPage(
        threadId: 'thr_f',
        syncEpoch: 'ep:same',
        hasOlder: false,
        events: [
          EventRecord(
            seq: 18,
            ts: 2000,
            threadId: 'thr_f',
            segmentId: 'seg_1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'tc_term',
              'title': 'Run tests',
              'status': 'completed',
            },
          ),
          EventRecord(
            seq: 19,
            ts: 2001,
            threadId: 'thr_f',
            segmentId: 'seg_1',
            kind: 'thought_chunk',
            payload: {'text': 'Deep thought'},
          ),
        ],
      )),
      isTrue,
    );
    expect(tl.entries.length, equals(2));
    // Finding #6: thoughtEndedAt is filled from tail's message_chunk timestamp!
    expect(tl.entries[0].thought, equals('Deep thought'));
    expect(tl.entries[0].text, equals('Answer text'));
    expect(tl.entries[0].thoughtEndedAt, equals(2005));
    // Finding #7: completed older tool status is preserved instead of stuck in_progress!
    expect(tl.entries[1].id, equals('tc_term'));
    expect(tl.entries[1].status, equals('completed'));
    expect(tl.entries[1].rawOutput, equals('trailing metadata'));
  });

  test(
      'P2 pipelined bootstrap sends encrypted RPCs before server_ready, buffers push events in order until released, and cleans up on auth error',
      () async {
    final srv = await _startWsServer();
    final clientId = await generateIdentityKeyPair();
    final daemonId = await generateIdentityKeyPair();
    final preReadyTypes = <String>[];
    var rejectNextAuth = false;

    srv.sockets.listen((ws) {
      EncryptedChannel? enc;
      var sentReady = false;
      final bufferedPipelined = <Map<String, Object?>>[];
      Future<void> recvQ = Future<void>.value();
      Future<void> sendQ = Future<void>.value();

      Future<void> sendEnc(Map<String, Object?> payload) {
        final c = Completer<void>();
        sendQ = sendQ.then((_) async {
          try {
            if (ws.readyState != WebSocket.open) {
              c.complete();
              return;
            }
            final env = await enc!.encryptJson(payload);
            if (ws.readyState == WebSocket.open) {
              ws.add(jsonEncode(env.toJson()));
            }
            c.complete();
          } catch (err, st) {
            c.completeError(err, st);
          }
        });
        return c.future;
      }

      Future<void> handleDecrypted(Map<String, Object?> m) async {
        final type = m['type'];
        final reqId = m['reqId'];
        if (type == 'list_threads') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'threads': <Map<String, Object?>>[
                {
                  'threadId': 'thr_pipe',
                  'title': 'Pipelined',
                  'cwd': '/ws',
                  'activeSegmentId': 'seg_1',
                  'activeEngineId': 'agy',
                  'status': 'idle',
                  'latestSeq': 1,
                  'createdAt': 100,
                  'updatedAt': 200,
                },
              ],
            },
          });
        } else if (type == 'list_engines') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'engines': <Map<String, Object?>>[
                {'id': 'agy', 'name': 'AGY'},
              ],
              'defaultEngineId': 'agy',
            },
          });
        } else if (type == 'list_workspaces') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'supported': true,
              'projects': <Object>[],
              'workspaces': <Object>[],
            },
          });
        } else if (type == 'subscribe_thread') {
          await sendEnc({
            'type': 'sync_batch',
            'threadId': 'thr_pipe',
            'thread': {
              'threadId': 'thr_pipe',
              'title': 'Pipelined',
              'cwd': '/ws',
              'activeSegmentId': 'seg_1',
              'activeEngineId': 'agy',
              'status': 'idle',
              'latestSeq': 1,
              'createdAt': 100,
              'updatedAt': 200,
            },
            'segments': <Object>[],
            'events': <Map<String, Object?>>[
              {
                'seq': 1,
                'ts': 1001,
                'threadId': 'thr_pipe',
                'segmentId': 'seg_1',
                'kind': 'user_message',
                'payload': {'text': 'initial'},
              },
            ],
            'latestSeq': 1,
            'pendingPermissions': <Object>[],
            'config': <String, Object?>{},
            'syncEpoch': 'ep:pipe',
          });
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'subscribed': true},
          });
          // Immediately emit a live event right behind sync_batch before client releases push buffer!
          await sendEnc({
            'type': 'event',
            'event': {
              'seq': 2,
              'ts': 1002,
              'threadId': 'thr_pipe',
              'segmentId': 'seg_1',
              'kind': 'message_chunk',
              'payload': {'text': 'live after sync'},
            },
          });
        } else if (type == 'ping') {
          await sendEnc({
            'type': 'pong',
            'reqId': reqId,
            'serverTs': 9999,
          });
        }
      }

      ws.listen((raw) {
        recvQ = recvQ.then((_) async {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['type'] == 'client_hello') {
            final daemonEph = await generateEphemeralKeyPair();
            final daemonNonce = randomBytes(kiteonNonceBytes);
            final clientEphPub = fromBase64Url(msg['clientEphPub'] as String,
                expectedBytes: kiteonKeyBytes);
            final clientNonce = fromBase64Url(msg['clientNonce'] as String,
                expectedBytes: kiteonNonceBytes);
            final transcriptHash = await computeHandshakeTranscript(
              clientIdentityPub: clientId.publicKey,
              daemonIdentityPub: daemonId.publicKey,
              clientEphPub: clientEphPub,
              daemonEphPub: daemonEph.publicKey,
              clientNonce: clientNonce,
              daemonNonce: daemonNonce,
              clientId: 'cli_pipe',
              clientLabel: 'Pipe',
            );
            final shared =
                await computeSharedSecret(daemonEph.privateKey, clientEphPub);
            final keys = await deriveTransportKeys(shared, transcriptHash);
            enc = EncryptedChannel(isClient: false, keys: keys);
            final serverSig = await signHandshake(
                'server', transcriptHash, daemonId.privateKey);
            ws.add(jsonEncode({
              'type': 'server_hello',
              'v': 1,
              'daemonIdentityPub': daemonId.publicKeyBase64Url,
              'daemonEphPub': daemonEph.publicKeyBase64Url,
              'daemonNonce': toBase64Url(daemonNonce),
              'serverSig': toBase64Url(serverSig),
            }));
          } else if (msg['type'] == 'client_auth') {
            if (rejectNextAuth) {
              enc = null;
              ws.add(jsonEncode({
                'type': 'handshake_error',
                'v': 1,
                'code': 'INVALID_SIGNATURE',
                'message': 'Simulated bad auth',
              }));
              await ws.close(1008);
              return;
            }
            // Hold server_ready briefly until all 4 pipelined enc frames arrive on the wire!
          } else if (msg['type'] == 'enc' && enc != null) {
            final env =
                EncryptedEnvelope.fromJson(msg.map((k, v) => MapEntry(k, v)));
            final dec = await enc!.decryptJson(env);
            if (!sentReady) {
              preReadyTypes.add(dec['type'] as String);
              bufferedPipelined.add(dec);
              if (bufferedPipelined.length == 4) {
                sentReady = true;
                ws.add(jsonEncode({
                  'type': 'server_ready',
                  'v': 1,
                  'daemonId': 'daemon_pipe',
                  'daemonName': 'Pipe Host',
                  'paired': true,
                }));
                for (final req in bufferedPipelined) {
                  await handleDecrypted(req);
                }
                bufferedPipelined.clear();
              }
            } else {
              await handleDecrypted(dec);
            }
          }
        });
      });
    });

    final client = KiteonClient(KiteonClientOptions(
      url: srv.wsUri.toString(),
      clientId: 'cli_pipe',
      clientLabel: 'Pipe',
      clientIdentity: clientId,
      pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
      autoRecoverHistory: false,
      bootstrap: const KiteonBootstrapOptions(
        fetchThreads: true,
        fetchEngines: true,
        fetchWorkspaces: true,
        subscribeThreadId: 'thr_pipe',
        subscribeAfterSeq: 0,
        holdPushEventsUntilReleased: true,
      ),
    ));

    try {
      final ready = await client.connect().timeout(const Duration(seconds: 3));
      expect(ready.daemonId, equals('daemon_pipe'));
      // Server held server_ready until all 4 pipelined enc requests arrived BEFORE server_ready!
      expect(
        preReadyTypes,
        orderedEquals([
          'list_threads',
          'list_engines',
          'list_workspaces',
          'subscribe_thread',
        ]),
      );

      final boot = client.bootstrapHandles!;
      final threads = await boot.threads!.timeout(const Duration(seconds: 2));
      final engines = await boot.engines!.timeout(const Duration(seconds: 2));
      final workspaces =
          await boot.workspaces!.timeout(const Duration(seconds: 2));
      final batch =
          await boot.subscribeBatch!.timeout(const Duration(seconds: 2));
      expect(threads.single.threadId, equals('thr_pipe'));
      expect(engines.defaultEngineId, equals('agy'));
      expect(workspaces.supported, isTrue);
      expect(batch.latestSeq, equals(1));

      // Wait briefly so the live seq=2 event has arrived and been buffered while held.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final replayedOrder = <String>[];
      final s1 = client.syncBatches.listen((b) => replayedOrder.add('sync:${b.latestSeq}'));
      final s2 = client.events.listen((e) => replayedOrder.add('ev:${e.seq}'));
      client.releaseBootstrapPushEvents();
      await Future<void>.delayed(Duration.zero);
      expect(replayedOrder, orderedEquals(['sync:1', 'ev:2']));
      await s1.cancel();
      await s2.cancel();

      // Post-bootstrap RPC continues monotonic c2d counter seamlessly (n=5).
      expect(await client.ping().timeout(const Duration(seconds: 2)),
          equals(9999));

      // Auth rejection with pipelined bootstrap cleans up handles cleanly with zero unhandled errors.
      rejectNextAuth = true;
      final badClient = KiteonClient(KiteonClientOptions(
        url: srv.wsUri.toString(),
        clientId: 'cli_pipe',
        clientLabel: 'Pipe',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
        bootstrap: const KiteonBootstrapOptions(
          subscribeThreadId: 'thr_pipe',
          holdPushEventsUntilReleased: true,
        ),
      ));
      try {
        await expectLater(
          badClient.connect(),
          throwsA(isA<KiteonClientException>()
              .having((e) => e.code, 'code', 'INVALID_SIGNATURE')),
        );
        expect(badClient.bootstrapHandles, isNull);
      } finally {
        await badClient.dispose();
      }
    } finally {
      await client.dispose();
      await srv.server.close(force: true);
    }
  });

  test(
      'P2 audit #2 regression: held push buffer coalesces directory noise, honors dropThreadIds, and fails closed on monotonic event overflow',
      () async {
    final srv = await _startWsServer();
    final clientId = await generateIdentityKeyPair();
    final daemonId = await generateIdentityKeyPair();
    var mode = 'coalesce';

    srv.sockets.listen((ws) {
      EncryptedChannel? enc;
      Future<void> recvQ = Future<void>.value();
      Future<void> sendQ = Future<void>.value();

      Future<void> sendEnc(Map<String, Object?> payload) {
        final c = Completer<void>();
        sendQ = sendQ.then((_) async {
          try {
            if (ws.readyState != WebSocket.open) {
              c.complete();
              return;
            }
            final env = await enc!.encryptJson(payload);
            if (ws.readyState == WebSocket.open) {
              ws.add(jsonEncode(env.toJson()));
            }
            c.complete();
          } catch (err, st) {
            c.completeError(err, st);
          }
        });
        return c.future;
      }

      ws.listen((raw) {
        recvQ = recvQ.then((_) async {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['type'] == 'client_hello') {
            final daemonEph = await generateEphemeralKeyPair();
            final daemonNonce = randomBytes(kiteonNonceBytes);
            final clientEphPub = fromBase64Url(msg['clientEphPub'] as String,
                expectedBytes: kiteonKeyBytes);
            final clientNonce = fromBase64Url(msg['clientNonce'] as String,
                expectedBytes: kiteonNonceBytes);
            final th = await computeHandshakeTranscript(
              clientIdentityPub: clientId.publicKey,
              daemonIdentityPub: daemonId.publicKey,
              clientEphPub: clientEphPub,
              daemonEphPub: daemonEph.publicKey,
              clientNonce: clientNonce,
              daemonNonce: daemonNonce,
              clientId: 'cli_buf',
              clientLabel: 'Buf',
            );
            final shared =
                await computeSharedSecret(daemonEph.privateKey, clientEphPub);
            final keys = await deriveTransportKeys(shared, th);
            enc = EncryptedChannel(isClient: false, keys: keys);
            final serverSig =
                await signHandshake('server', th, daemonId.privateKey);
            ws.add(jsonEncode({
              'type': 'server_hello',
              'v': 1,
              'daemonIdentityPub': daemonId.publicKeyBase64Url,
              'daemonEphPub': daemonEph.publicKeyBase64Url,
              'daemonNonce': toBase64Url(daemonNonce),
              'serverSig': toBase64Url(serverSig),
            }));
          } else if (msg['type'] == 'client_auth') {
            ws.add(jsonEncode({
              'type': 'server_ready',
              'v': 1,
              'daemonId': 'd_buf',
              'daemonName': 'Buf Host',
              'paired': true,
            }));
            if (mode == 'coalesce') {
              // Flood 600 thread_updated snapshots for thr_noisy -> must coalesce
              // to 1 latest summary and NEVER crowd out monotonic events!
              for (var i = 1; i <= 600; i++) {
                unawaited(sendEnc({
                  'type': 'thread_updated',
                  'thread': {
                    'threadId': 'thr_noisy',
                    'title': 'Title $i',
                    'cwd': '/ws',
                    'activeSegmentId': 'seg_1',
                    'activeEngineId': 'agy',
                    'status': 'idle',
                    'latestSeq': i,
                    'createdAt': 100,
                    'updatedAt': 100 + i,
                  },
                }));
              }
              unawaited(sendEnc({
                'type': 'event',
                'event': {
                  'seq': 1,
                  'ts': 1001,
                  'threadId': 'thr_drop',
                  'segmentId': 'seg_1',
                  'kind': 'message_chunk',
                  'payload': {'text': 'stale'},
                },
              }));
              unawaited(sendEnc({
                'type': 'event',
                'event': {
                  'seq': 1,
                  'ts': 1002,
                  'threadId': 'thr_keep',
                  'segmentId': 'seg_1',
                  'kind': 'message_chunk',
                  'payload': {'text': 'kept'},
                },
              }));
            } else if (mode == 'overflow') {
              // Emit >4096 monotonic events while held -> client MUST fail closed!
              for (var i = 1; i <= 4105; i++) {
                unawaited(sendEnc({
                  'type': 'event',
                  'event': {
                    'seq': i,
                    'ts': 1000 + i,
                    'threadId': 'thr_flood',
                    'segmentId': 'seg_1',
                    'kind': 'message_chunk',
                    'payload': {'text': 'x'},
                  },
                }));
              }
            }
          }
        });
      });
    });

    try {
      // 1. Coalescing + dropThreadIds
      final c1 = KiteonClient(KiteonClientOptions(
        url: srv.wsUri.toString(),
        clientId: 'cli_buf',
        clientLabel: 'Buf',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
        bootstrap: const KiteonBootstrapOptions(
          fetchThreads: false,
          fetchEngines: false,
          fetchWorkspaces: false,
          holdPushEventsUntilReleased: true,
        ),
      ));
      try {
        await c1.connect().timeout(const Duration(seconds: 3));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final updates = <ThreadSummary>[];
        final evs = <EventRecord>[];
        final s1 = c1.threadUpdates.listen(updates.add);
        final s2 = c1.events.listen(evs.add);
        c1.releaseBootstrapPushEvents(dropThreadIds: const {'thr_drop'});
        await Future<void>.delayed(Duration.zero);
        expect(updates.length, equals(1));
        expect(updates.single.title, equals('Title 600'));
        expect(evs.map((e) => e.threadId), orderedEquals(['thr_keep']));
        await s1.cancel();
        await s2.cancel();
      } finally {
        await c1.dispose();
      }

      // 2. Hard monotonic overflow fails closed (never silently skips seq!)
      mode = 'overflow';
      final c2 = KiteonClient(KiteonClientOptions(
        url: srv.wsUri.toString(),
        clientId: 'cli_buf',
        clientLabel: 'Buf',
        clientIdentity: clientId,
        pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
        bootstrap: const KiteonBootstrapOptions(
          fetchThreads: false,
          fetchEngines: false,
          fetchWorkspaces: false,
          holdPushEventsUntilReleased: true,
        ),
      ));
      try {
        final errored = c2.connectionStates
            .firstWhere((s) => s == KiteonConnectionState.error);
        await c2.connect().timeout(const Duration(seconds: 3));
        await errored.timeout(const Duration(seconds: 10));
        expect(c2.isConnected, isFalse);
      } finally {
        await c2.dispose();
      }
    } finally {
      await srv.server.close(force: true);
    }
  });

  test('Audit #14/#15a/#17/#23/#31 regressions: ThreadTimelineState pagination, earliestLoadedSeq, truncated incremental reset, subagent boundary merge, and pre-tool thought finalization', () {
    // 1. Audit #14 + #15a: empty tail with hasOlder=true keeps cursor on incremental
    //    sync_batch AND updates _earliestLoadedSeq on live applyEvent so prepend never duplicates.
    final tl1 = ThreadTimelineState(threadId: 'thr_empty_tail');
    const summary1 = ThreadSummary(
      threadId: 'thr_empty_tail',
      title: 'Empty Tail',
      cwd: '/repo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'running',
      latestSeq: 50,
      createdAt: 100,
      updatedAt: 500,
    );
    tl1.applySyncBatch(const SyncBatch(
      threadId: 'thr_empty_tail',
      thread: summary1,
      segments: [],
      events: [],
      latestSeq: 50,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:1',
      hasOlder: true,
      historyCursor: 'cur_50',
    ));
    expect(tl1.hasOlderHistory, isTrue);
    expect(tl1.olderHistoryCursor, equals('cur_50'));

    // Incremental resume with hasOlder=false MUST preserve hasOlderHistory & cursor
    tl1.applySyncBatch(const SyncBatch(
      threadId: 'thr_empty_tail',
      thread: summary1,
      segments: [],
      events: [],
      latestSeq: 50,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:1',
      hasOlder: false,
      fullReset: false,
    ));
    expect(tl1.hasOlderHistory, isTrue);
    expect(tl1.olderHistoryCursor, equals('cur_50'));

    // Live applyEvent at seq 51 sets _earliestLoadedSeq = 51
    expect(
      tl1.applyEvent(const EventRecord(
        seq: 51,
        ts: 510,
        threadId: 'thr_empty_tail',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'live 51'},
      )),
      isTrue,
    );
    expect(tl1.earliestLoadedSeq, equals(51));
    // Prepending overlapping page containing seq 49 and seq 51 drops seq 51 (no duplicate!)
    tl1.prependOlderHistoryPage(const ThreadHistoryPage(
      threadId: 'thr_empty_tail',
      syncEpoch: 'ep:1',
      hasOlder: false,
      events: [
        EventRecord(
          seq: 49,
          ts: 490,
          threadId: 'thr_empty_tail',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'old 49'},
        ),
        EventRecord(
          seq: 51,
          ts: 510,
          threadId: 'thr_empty_tail',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'dup 51'},
        ),
      ],
    ));
    expect(tl1.entries.map((e) => e.seq), orderedEquals([49, 51]));

    // 2. Audit #23: truncated incremental batch (hasOlder=true, fullReset=false) resets cleanly
    final prevResetGen = tl1.resetGeneration;
    tl1.applySyncBatch(const SyncBatch(
      threadId: 'thr_empty_tail',
      thread: summary1,
      segments: [],
      events: [
        EventRecord(
          seq: 301,
          ts: 3010,
          threadId: 'thr_empty_tail',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'tail 301'},
        ),
      ],
      latestSeq: 301,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:1',
      hasOlder: true,
      historyCursor: 'cur_301',
      fullReset: false,
    ));
    expect(tl1.resetGeneration, equals(prevResetGen + 1));
    expect(tl1.entries.map((e) => e.seq), orderedEquals([301]));
    expect(tl1.earliestLoadedSeq, equals(301));

    // 3. Audit #17 + #31: boundary-split subagent & pre-tool thought_chunk
    final tl2 = ThreadTimelineState(threadId: 'thr_sub');
    const summary2 = ThreadSummary(
      threadId: 'thr_sub',
      title: 'Sub',
      cwd: '/repo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 22,
      createdAt: 100,
      updatedAt: 900,
    );
    tl2.applySyncBatch(const SyncBatch(
      threadId: 'thr_sub',
      thread: summary2,
      segments: [],
      events: [
        EventRecord(
          seq: 20,
          ts: 2000,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'tool_call_update',
          payload: {
            'toolCallId': 'toolu_real_1',
            'name': 'Agent',
            'title': 'Agent',
            'status': 'completed',
            'rawOutput': 'Subagent finished output',
            'subagent': {'id': 'sub_xyz', 'status': 'completed'},
          },
        ),
        EventRecord(
          seq: 21,
          ts: 2100,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'tool_call_update',
          payload: {
            'toolCallId': 'tc_synth_sub',
            'status': 'completed',
            'rawOutput': 'Synthesized done',
          },
        ),
        EventRecord(
          seq: 22,
          ts: 2200,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'turn_completed',
          payload: {'stopReason': 'end_turn'},
        ),
      ],
      latestSeq: 22,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:2',
      hasOlder: true,
      historyCursor: 'cur_20',
    ));
    tl2.prependOlderHistoryPage(const ThreadHistoryPage(
      threadId: 'thr_sub',
      syncEpoch: 'ep:2',
      hasOlder: false,
      events: [
        EventRecord(
          seq: 17,
          ts: 1700,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'subagent_sub_xyz',
            'name': 'Agent',
            'title': 'Deep Security Audit',
            'kind': 'subagent',
            'status': 'in_progress',
            'subagent': {'id': 'sub_xyz', 'status': 'running', 'title': 'Deep Security Audit'},
          },
        ),
        EventRecord(
          seq: 18,
          ts: 1800,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_synth_sub',
            'name': 'Agent',
            'title': 'Synthesized Worker',
            'kind': 'subagent',
            'status': 'in_progress',
            'rawInput': {'prompt': 'Check files'},
          },
        ),
        EventRecord(
          seq: 19,
          ts: 1900,
          threadId: 'thr_sub',
          segmentId: 'seg_1',
          kind: 'thought_chunk',
          payload: {'text': 'Thinking before tool'},
        ),
      ],
    ));
    final tools = tl2.entries.where((e) => e.kind == TimelineEntryKind.toolCall).toList();
    expect(tools.length, equals(2), reason: 'Both boundary-split subagents must coalesce without duplicates');
    final upgraded = tools.firstWhere((t) => t.id == 'toolu_real_1');
    expect(upgraded.title, equals('Deep Security Audit'));
    expect(upgraded.subagent?.status, equals('completed'));
    final synth = tools.firstWhere((t) => t.id == 'tc_synth_sub');
    expect(synth.status, equals('completed'));
    expect(synth.subagent?.status, equals('completed'));
    expect(synth.subagent?.result, equals('Synthesized done'));
    final thoughtEntry = tl2.entries.firstWhere((e) => e.kind == TimelineEntryKind.assistantTurn);
    expect(thoughtEntry.thoughtEndedAt, equals(2000));
    expect(thoughtEntry.stopReason, equals('end_turn'));
  });

  test('P2 client & timeline hardening: bounded streaming text/thought and send-queue generation isolation across reconnect', () async {
    // 1. ThreadTimelineState caps runaway streaming assistant text and thought chunks
    final tl = ThreadTimelineState(threadId: 'thr_cap');
    final bigChunk = 'A' * 65536;
    for (var i = 1; i <= 12; i++) {
      tl.applyEvent(EventRecord(
        seq: i,
        ts: 1000 + i,
        threadId: 'thr_cap',
        segmentId: 'seg_1',
        kind: 'thought_chunk',
        payload: {'text': bigChunk},
      ));
    }
    for (var i = 13; i <= 26; i++) {
      tl.applyEvent(EventRecord(
        seq: i,
        ts: 1000 + i,
        threadId: 'thr_cap',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': bigChunk},
      ));
    }
    expect(tl.entries.length, equals(1));
    final turn = tl.entries.single;
    expect(turn.thought.length, lessThanOrEqualTo(256 * 1024 + 8));
    expect(turn.thought, endsWith('\n…'));
    expect(turn.text.length, lessThanOrEqualTo(512 * 1024 + 8));
    expect(turn.text, endsWith('\n…'));

    // 2. Sending an RPC queued while disconnecting must fail on stale generation
    //    rather than leaking onto a newly reconnected socket.
    final srv = await _startWsServer();
    final clientId = await generateIdentityKeyPair();
    final daemonId = await generateIdentityKeyPair();
    var connectionCount = 0;
    final secondConnReceivedTypes = <String>[];

    srv.sockets.listen((ws) {
      final connNum = ++connectionCount;
      EncryptedChannel? enc;
      ws.listen((raw) async {
        final msg = jsonDecode(raw as String) as Map<String, Object?>;
        if (msg['type'] == 'client_hello') {
          final daemonEph = await generateEphemeralKeyPair();
          final daemonNonce = randomBytes(kiteonNonceBytes);
          final th = await computeHandshakeTranscript(
            clientIdentityPub: fromBase64Url(msg['clientIdentityPub']! as String),
            daemonIdentityPub: daemonId.publicKey,
            clientEphPub: fromBase64Url(msg['clientEphPub']! as String),
            daemonEphPub: daemonEph.publicKey,
            clientNonce: fromBase64Url(msg['clientNonce']! as String),
            daemonNonce: daemonNonce,
            clientId: msg['clientId']! as String,
            clientLabel: msg['clientLabel'] as String? ?? '',
          );
          final shared = await computeSharedSecret(
            daemonEph.privateKey,
            fromBase64Url(msg['clientEphPub']! as String),
          );
          final keys = await deriveTransportKeys(shared, th);
          enc = EncryptedChannel(isClient: false, keys: keys);
          final sig = await signHandshake('server', th, daemonId.privateKey);
          ws.add(jsonEncode({
            'type': 'server_hello',
            'v': 1,
            'daemonIdentityPub': daemonId.publicKeyBase64Url,
            'daemonEphPub': daemonEph.publicKeyBase64Url,
            'daemonNonce': toBase64Url(daemonNonce),
            'serverSig': toBase64Url(sig),
          }));
        } else if (msg['type'] == 'client_auth') {
          ws.add(jsonEncode({
            'type': 'server_ready',
            'v': 1,
            'daemonId': 'd_gen',
            'daemonName': 'Gen Host',
            'paired': true,
          }));
        } else if (msg['type'] == 'enc' && enc != null) {
          final dec = await enc!.decryptJson(EncryptedEnvelope.fromJson(msg));
          final type = dec['type'] as String? ?? '';
          if (connNum == 2) {
            secondConnReceivedTypes.add(type);
          }
          if (type == 'ping') {
            final reply = await enc!.encryptJson({
              'type': 'pong',
              'reqId': dec['reqId'],
              'ts': dec['ts'],
              'serverTs': DateTime.now().millisecondsSinceEpoch,
            });
            ws.add(jsonEncode(reply.toJson()));
          } else if (type == 'list_threads') {
            final reply = await enc!.encryptJson({
              'type': 'threads_list',
              'reqId': dec['reqId'],
              'threads': <Object?>[],
            });
            ws.add(jsonEncode(reply.toJson()));
          }
        }
      });
    });

    final client = KiteonClient(KiteonClientOptions(
      url: srv.wsUri.toString(),
      clientId: 'cli_gen',
      clientLabel: 'Gen',
      clientIdentity: clientId,
      pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
      bootstrap: const KiteonBootstrapOptions(
        fetchThreads: false,
        fetchEngines: false,
        fetchWorkspaces: false,
      ),
    ));
    try {
      await client.connect().timeout(const Duration(seconds: 3));
      // Queue a listThreads RPC right before disconnect + reconnect
      final staleFuture = client.listThreads();
      await client.disconnect();
      await expectLater(staleFuture, throwsA(isA<KiteonClientException>()));

      // Reconnect cleanly on generation 2 and verify no stale list_threads leaked
      await client.connect().timeout(const Duration(seconds: 3));
      await client.ping().timeout(const Duration(seconds: 3));
      expect(secondConnReceivedTypes, orderedEquals(['ping']));
    } finally {
      await client.dispose();
      await srv.server.close(force: true);
    }
  });
}
