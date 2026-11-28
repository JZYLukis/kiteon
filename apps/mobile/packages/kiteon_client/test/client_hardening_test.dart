import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

Future<({HttpServer server, Uri wsUri, Stream<WebSocket> sockets})> _startWsServer() async {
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
  return (server: server, wsUri: Uri.parse('ws://127.0.0.1:${server.port}/ws'), sockets: controller.stream);
}

Future<({HttpServer server, WebSocket serverWs, KiteonClient client, EncryptedChannel daemonEnc})>
    _establishLoopbackClient() async {
  final srv = await _startWsServer();
  final clientId = await generateIdentityKeyPair();
  final daemonId = await generateIdentityKeyPair();
  final daemonEph = await generateEphemeralKeyPair();
  final daemonNonce = randomBytes(kiteonNonceBytes);

  final encCompleter = Completer<EncryptedChannel>();
  final wsCompleter = Completer<WebSocket>();

  srv.sockets.listen((ws) {
    if (!wsCompleter.isCompleted) wsCompleter.complete(ws);
    ws.listen((raw) async {
      final msg = jsonDecode(raw as String) as Map<String, dynamic>;
      if (msg['type'] == 'client_hello') {
        final clientEphPub = fromBase64Url(msg['clientEphPub'] as String, expectedBytes: kiteonKeyBytes);
        final clientNonce = fromBase64Url(msg['clientNonce'] as String, expectedBytes: kiteonNonceBytes);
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
        final shared = await computeSharedSecret(daemonEph.privateKey, clientEphPub);
        final keys = await deriveTransportKeys(shared, transcriptHash);
        if (!encCompleter.isCompleted) {
          encCompleter.complete(EncryptedChannel(isClient: false, keys: keys));
        }
        final serverSig = await signHandshake('server', transcriptHash, daemonId.privateKey);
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
      }
    });
  });

  final client = KiteonClient(KiteonClientOptions(
    url: srv.wsUri.toString(),
    clientId: 'cli_mock',
    clientLabel: 'Mock',
    clientIdentity: clientId,
    pinnedDaemonIdentityPub: daemonId.publicKeyBase64Url,
  ));

  await client.connect();
  final serverWs = await wsCompleter.future;
  final daemonEnc = await encCompleter.future;
  return (server: srv.server, serverWs: serverWs, client: client, daemonEnc: daemonEnc);
}

void main() {
  test('P1-1: Invalid UTF-8 binary frame during handshake & after established fails cleanly without unhandled errors',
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
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'INVALID_FRAME')),
      );
      expect(client.connectionState, equals(KiteonConnectionState.error));
      await client.dispose();
      await srv.server.close(force: true);

      // Also test invalid UTF-8 after established
      final est = await _establishLoopbackClient();
      final errState = est.client.connectionStates.firstWhere((s) => s == KiteonConnectionState.error);
      est.serverWs.add(Uint8List.fromList([0xFF, 0xFE]));
      expect(await errState.timeout(const Duration(seconds: 2)), equals(KiteonConnectionState.error));
      await est.client.dispose();
      await est.server.close(force: true);
    }, (err, _) {
      uncaught.add(err);
    });

    expect(uncaught, isEmpty);
  });

  test('P1-1: Concurrent connect() rejected & disconnect() during stalled ws.ready cleanly aborts and cancels timer',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      // Raw TCP server that accepts connections but never answers HTTP Upgrade -> stalls ws.ready
      final stalledTcp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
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
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'DISCONNECTED')),
      );
      // Second concurrent connect() before first finishes must reject immediately
      await expectLater(
        client.connect(),
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'ALREADY_CONNECTING')),
      );

      // Disconnect while ws.ready is still hanging
      await client.disconnect();
      await f1Expect;
      expect(client.connectionState, equals(KiteonConnectionState.disconnected));

      // Wait past original connectTimeout to ensure timer was cancelled and does not flip state to error
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(client.connectionState, equals(KiteonConnectionState.disconnected));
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

  test('P1-2: subscribeThread + immediate dispose/disconnect rejects fast with zero unhandled errors', () async {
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
            final clientEphPub = fromBase64Url(msg['clientEphPub']! as String, expectedBytes: kiteonKeyBytes);
            final clientNonce = fromBase64Url(msg['clientNonce']! as String, expectedBytes: kiteonNonceBytes);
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
            final shared = await computeSharedSecret(daemonEph.privateKey, clientEphPub);
            final keys = await deriveTransportKeys(shared, transcriptHash);
            daemonEnc = EncryptedChannel(isClient: false, keys: keys);
            final serverSig = await signHandshake('server', transcriptHash, daemonId.privateKey);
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
            final req = await daemonEnc!.decryptJson(EncryptedEnvelope.fromJson(msg));
            if (req['type'] == 'subscribe_thread') {
              final respEnv = await daemonEnc!.encryptJson({
                'type': 'response',
                'reqId': req['reqId'],
                'ok': true,
                'result': {'subscribed': true},
              });
              ws.add(jsonEncode(respEnv.toJson()));
              // Deliberately do NOT send sync_batch; disconnect shortly after
              Future<void>.delayed(const Duration(milliseconds: 30), () => unawaited(client.disconnect()));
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
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'DISCONNECTED')),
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

  test('P2-8: Plaintext handshake_error frame is rejected once session is established', () async {
    final est = await _establishLoopbackClient();
    final errState = est.client.connectionStates.firstWhere((s) => s == KiteonConnectionState.error);
    est.serverWs.add(jsonEncode({
      'type': 'handshake_error',
      'v': 1,
      'code': 'SPOOFED',
      'message': 'Plaintext injection after established',
    }));
    expect(await errState.timeout(const Duration(seconds: 2)), equals(KiteonConnectionState.error));
    expect(est.client.isConnected, isFalse);
    await est.client.dispose();
    await est.server.close(force: true);
  });

  test('P1-6: ThreadTimelineState preserves tool title, avoids empty toolCallId collision, and guards malformed events',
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
        payload: {'toolCallId': 'tc_1', 'title': 'Read main.dart', 'status': 'in_progress'},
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

  test('P3: Strict protocol parsing, handshake role validation, non-aliased HKDF keys, duplicate URI params',
      () async {
    expect(() => SyncBatch.fromJson(const {'threadId': 't1', 'latestSeq': 1}), throwsA(isA<FormatException>()));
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
    await expectLater(signHandshake('admin', h, id.privateKey), throwsA(isA<KiteonCryptoException>()));
    await expectLater(
      verifyHandshake('admin', h, Uint8List(64), id.publicKey),
      throwsA(isA<KiteonCryptoException>()),
    );

    final keys = await deriveTransportKeys(randomBytes(32), h);
    expect(identical(keys.c2dKey.buffer, keys.d2cKey.buffer), isFalse);

    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    expect(
      () => parsePairingUri('kiteon://pair?v=1&v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
  });

  test('Cross-phase audit: applySyncBatch keeps authoritative status/permissions, ignores events on cached preview, isolates toolCallIds across segments, and applies live commands/usage',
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
        EngineSegment(segmentId: 'seg_1', engineId: 'agy', engineSessionId: 's1', cwd: '/workspace/app', startedAt: 1),
        EngineSegment(segmentId: 'seg_2', engineId: 'agy', engineSessionId: 's2', cwd: '/workspace/app', startedAt: 2),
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
          payload: {'toolCallId': 'shared_id', 'title': 'Segment 1 Tool', 'status': 'completed'},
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
          payload: {'toolCallId': 'shared_id', 'title': 'Segment 2 Tool', 'status': 'in_progress'},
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
      payload: {'currentModeId': 'architect', 'contextUsed': 5000, 'contextSize': 32000},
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

  test('Phase 4 Batch 1: computeRelayChannelId cross-language parity & strict relayUrl pairing URI validation',
      () async {
    // Same daemonIdentityPub from packages/protocol/test-vectors/e2ee-v1.json
    final daemonPubHex = 'e7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0';
    final daemonPub = Uint8List.fromList([
      for (var i = 0; i < daemonPubHex.length; i += 2) int.parse(daemonPubHex.substring(i, i + 2), radix: 16),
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
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A0%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F%5B%3A%3A1%5D%3A0%2Fws&dpk=$dpk&tok=$tok'),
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
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws%23&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F%40%5B%3A%3A1%5D%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
  });

  test('Round 1 audit: disconnect mid-send produces zero unhandled zone errors, disposed client rejects connect(), and pairing URI bounds enforced',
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
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', anyOf('DISCONNECTED', 'NOT_CONNECTED'))),
      );
      await expectLater(
        listFuture,
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', anyOf('DISCONNECTED', 'NOT_CONNECTED'))),
      );

      await est.client.dispose();
      await expectLater(
        est.client.connect(),
        throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'DISPOSED')),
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
    expect(sanitized.daemonName!.length, lessThanOrEqualTo(kiteonMaxDaemonNameLength));
    expect(RegExp(r'[\x00-\x1F\x7F]').hasMatch(sanitized.daemonName!), isFalse);
  });

  test('Live E2E Bug #2 regression: thought -> tool_call -> message_chunk stays strictly chronological', () {
    final timeline = ThreadTimelineState(threadId: 'thr_order');
    EventRecord ev(int seq, String kind, Map<String, Object?> payload) => EventRecord(
          seq: seq,
          ts: seq * 1000,
          threadId: 'thr_order',
          segmentId: 'seg_1',
          kind: kind,
          payload: payload,
        );

    timeline.applyEvent(ev(1, 'user_message', {'text': 'Add multiply to math.js'}));
    timeline.applyEvent(ev(2, 'thought_chunk', {'text': 'Locating math.js...'}));
    timeline.applyEvent(ev(3, 'tool_call', {'toolCallId': 'tc_1', 'title': 'Read math.js', 'status': 'in_progress'}));
    timeline.applyEvent(ev(4, 'tool_call_update', {'toolCallId': 'tc_1', 'status': 'completed'}));
    timeline.applyEvent(ev(5, 'tool_call', {'toolCallId': 'tc_2', 'title': 'Edit math.js', 'status': 'completed'}));
    timeline.applyEvent(ev(6, 'message_chunk', {'text': 'Added '}));
    // Updating an already-existing tool in-place MUST NOT split the trailing assistant reply!
    timeline.applyEvent(ev(7, 'tool_call_update', {'toolCallId': 'tc_2', 'title': 'Edited math.js'}));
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

  test('UsageReportSnapshot parsing, bounds, and getUsage E2EE RPC round-trip', () async {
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
            {'id': '5h', 'label': '5h Window', 'usedPercent': 35.0, 'resetsAt': '2026-11-28T18:00:00Z', 'tone': 'ok'},
            {'id': 'wk', 'label': 'Weekly', 'remainingPercent': 120.0, 'tone': 'warning'},
            {'id': 'bad', 'label': 'NaN metric', 'usedPercent': 'not-a-num'},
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
              for (var w = 0; w < 20; w++) {'id': 'w_$w', 'label': 'W $w', 'remainingPercent': 50},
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
    expect(bounded.providers.first.windows.length, equals(UsageProviderReport.maxWindowsPerProvider));
    expect(bounded.providers.first.notes.length, equals(UsageProviderReport.maxNotesPerProvider));
    expect(bounded.localSummary.activeThreads, equals(0));
    expect(bounded.localSummary.totalThreads, equals(0));
    expect(bounded.localSummary.byEngine.length, equals(UsageLocalSummary.maxEngines));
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
          final clientEphPub = fromBase64Url(msg['clientEphPub']! as String, expectedBytes: kiteonKeyBytes);
          final clientNonce = fromBase64Url(msg['clientNonce']! as String, expectedBytes: kiteonNonceBytes);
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
          final shared = await computeSharedSecret(daemonEph.privateKey, clientEphPub);
          final keys = await deriveTransportKeys(shared, transcriptHash);
          daemonEnc = EncryptedChannel(isClient: false, keys: keys);
          final serverSig = await signHandshake('server', transcriptHash, daemonId.privateKey);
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
          final req = await daemonEnc!.decryptJson(EncryptedEnvelope.fromJson(msg));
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
                  'localSummary': {'activeThreads': 1, 'totalThreads': 2, 'byEngine': {'codex': 2}},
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
}
