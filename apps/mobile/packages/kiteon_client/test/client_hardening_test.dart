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
}
