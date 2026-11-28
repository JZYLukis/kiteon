import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'e2ee.dart';
import 'protocol_types.dart';

typedef WebSocketChannelFactory = WebSocketChannel Function(Uri uri);

class KiteonClientException implements Exception {
  KiteonClientException(this.message, {this.code});

  final String message;
  final String? code;

  @override
  String toString() => code != null ? 'KiteonClientException($code: $message)' : 'KiteonClientException: $message';
}

class KiteonClientOptions {
  const KiteonClientOptions({
    required this.url,
    required this.clientId,
    required this.clientIdentity,
    required this.pinnedDaemonIdentityPub,
    this.clientLabel,
    this.pairingToken,
    this.connectTimeout = const Duration(seconds: 10),
    this.requestTimeout = const Duration(seconds: 60),
    this.channelFactory,
  });

  final String url;
  final String clientId;
  final String? clientLabel;
  final RawKeyPair clientIdentity;
  final String pinnedDaemonIdentityPub;
  final String? pairingToken;
  final Duration connectTimeout;
  final Duration requestTimeout;
  final WebSocketChannelFactory? channelFactory;
}

enum _HandshakePhase {
  idle,
  connecting,
  awaitServerHello,
  awaitServerReady,
  established,
  closed,
}

/// UI-agnostic Dart client implementing `kiteon-e2ee-v1` over WebSocket.
class KiteonClient {
  KiteonClient(this.options);

  final KiteonClientOptions options;

  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  EncryptedChannel? _encChannel;
  _HandshakePhase _phase = _HandshakePhase.idle;
  KiteonConnectionState _connectionState = KiteonConnectionState.disconnected;

  int _connectGen = 0;
  Timer? _connectTimer;
  Completer<ServerReadyInfo>? _connectCompleter;

  int _nextReqId = 1;
  Future<void> _sendQueue = Future<void>.value();
  Future<void> _recvQueue = Future<void>.value();

  final Map<String, Completer<DaemonResponse>> _pendingReqs = {};
  final Map<String, Completer<int>> _pendingPings = {};
  final Map<String, Future<void>> _subscribeQueues = {};
  final Set<Completer<SyncBatch>> _pendingSyncWaiters = {};

  final StreamController<EventRecord> _eventsController = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _syncController = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _threadUpdatedController = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _threadDeletedController = StreamController<String>.broadcast();
  final StreamController<EngineCatalog> _enginesUpdatedController = StreamController<EngineCatalog>.broadcast();
  final StreamController<KiteonConnectionState> _stateController =
      StreamController<KiteonConnectionState>.broadcast();

  Stream<EventRecord> get events => _eventsController.stream;
  Stream<SyncBatch> get syncBatches => _syncController.stream;
  Stream<ThreadSummary> get threadUpdates => _threadUpdatedController.stream;
  Stream<String> get threadDeletes => _threadDeletedController.stream;
  Stream<EngineCatalog> get engineUpdates => _enginesUpdatedController.stream;
  Stream<KiteonConnectionState> get connectionStates => _stateController.stream;
  KiteonConnectionState get connectionState => _connectionState;
  bool get isConnected => _phase == _HandshakePhase.established;
  bool _disposed = false;

  void _setState(KiteonConnectionState state) {
    if (_connectionState == state) return;
    _connectionState = state;
    if (!_stateController.isClosed) {
      _stateController.add(state);
    }
  }

  Future<ServerReadyInfo> connect() {
    if (_disposed) {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('Client has been disposed', code: 'DISPOSED'),
      );
    }
    if (_phase != _HandshakePhase.idle && _phase != _HandshakePhase.closed) {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('Client is already connecting or connected', code: 'ALREADY_CONNECTING'),
      );
    }

    final Uri wsUri;
    try {
      wsUri = Uri.parse(options.url);
    } on FormatException {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('Invalid WebSocket URL: ${options.url}', code: 'INVALID_URL'),
      );
    }
    if ((wsUri.scheme != 'ws' && wsUri.scheme != 'wss') || wsUri.host.isEmpty) {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('WebSocket URL must use ws:// or wss://', code: 'INVALID_URL'),
      );
    }

    final Uint8List pinnedDaemonPubBytes;
    final Uint8List? pairingTokenBytes;
    try {
      pinnedDaemonPubBytes = fromBase64Url(options.pinnedDaemonIdentityPub, expectedBytes: kiteonKeyBytes);
      pairingTokenBytes =
          options.pairingToken != null ? fromBase64Url(options.pairingToken!, expectedBytes: kiteonKeyBytes) : null;
    } catch (err) {
      return Future<ServerReadyInfo>.error(err);
    }

    // Transition synchronously BEFORE any await to prevent concurrent connect() races.
    final gen = ++_connectGen;
    _phase = _HandshakePhase.connecting;
    _setState(KiteonConnectionState.connecting);
    _sendQueue = Future<void>.value();
    _recvQueue = Future<void>.value();

    final connectCompleter = Completer<ServerReadyInfo>();
    _connectCompleter = connectCompleter;

    void failConnect(Object err) {
      if (gen != _connectGen) return;
      if (!connectCompleter.isCompleted) {
        connectCompleter.completeError(err);
      }
      _terminateSocket(errorState: true, reason: err.toString());
    }

    _connectTimer?.cancel();
    _connectTimer = Timer(options.connectTimeout, () {
      failConnect(KiteonClientException('Handshake connect timed out', code: 'CONNECT_TIMEOUT'));
    });

    unawaited(
      _runConnectHandshake(
        gen: gen,
        wsUri: wsUri,
        pinnedDaemonPubBytes: pinnedDaemonPubBytes,
        pairingTokenBytes: pairingTokenBytes,
        connectCompleter: connectCompleter,
        failConnect: failConnect,
      ),
    );

    return connectCompleter.future;
  }

  Future<void> _runConnectHandshake({
    required int gen,
    required Uri wsUri,
    required Uint8List pinnedDaemonPubBytes,
    required Uint8List? pairingTokenBytes,
    required Completer<ServerReadyInfo> connectCompleter,
    required void Function(Object err) failConnect,
  }) async {
    try {
      final String? pairingTokenId =
          pairingTokenBytes != null ? toBase64Url(await computePairingTokenId(pairingTokenBytes)) : null;
      if (gen != _connectGen || _phase != _HandshakePhase.connecting) return;

      final clientEph = await generateEphemeralKeyPair();
      if (gen != _connectGen || _phase != _HandshakePhase.connecting) return;

      final clientNonce = randomBytes(kiteonNonceBytes);

      final factory = options.channelFactory ?? WebSocketChannel.connect;
      final ws = factory(wsUri);
      _ws = ws;
      _phase = _HandshakePhase.awaitServerHello;

      try {
        await ws.ready.timeout(options.connectTimeout);
      } catch (err) {
        if (gen != _connectGen) {
          unawaited(ws.sink.close(1000).catchError((Object _) {}));
          return;
        }
        failConnect(KiteonClientException('Failed to open WebSocket: $err', code: 'CONNECT_FAILED'));
        return;
      }

      if (gen != _connectGen || _phase != _HandshakePhase.awaitServerHello || !identical(_ws, ws)) {
        unawaited(ws.sink.close(1000).catchError((Object _) {}));
        return;
      }

      EncryptedChannel? pendingEncChannel;

      _wsSub = ws.stream.listen(
        (dynamic raw) {
          // Serialize incoming messages to preserve strict frame counter ordering across async crypto
          _recvQueue = _recvQueue.then((_) async {
            if (gen != _connectGen || _phase == _HandshakePhase.closed || !identical(_ws, ws)) {
              return;
            }
            try {
              final String text;
              if (raw is String) {
                text = raw;
              } else if (raw is List<int>) {
                try {
                  text = utf8.decode(raw);
                } on FormatException {
                  throw KiteonClientException('Invalid UTF-8 binary frame from daemon', code: 'INVALID_FRAME');
                }
              } else {
                throw KiteonClientException('Unexpected binary/non-string WebSocket frame', code: 'INVALID_FRAME');
              }

              final Object? decoded;
              try {
                decoded = jsonDecode(text);
              } catch (_) {
                throw KiteonClientException('Invalid JSON from daemon', code: 'INVALID_FRAME');
              }
              if (decoded is! Map<Object?, Object?>) {
                throw KiteonClientException('Expected JSON object frame', code: 'INVALID_FRAME');
              }
              final map = decoded.map((k, v) => MapEntry(k.toString(), v));

              // Only accept plaintext handshake_error BEFORE the encrypted session is established
              if ((_phase == _HandshakePhase.awaitServerHello || _phase == _HandshakePhase.awaitServerReady) &&
                  map['type'] == 'handshake_error') {
                final code = map['code'] is String ? map['code']! as String : 'HANDSHAKE_ERROR';
                final message = map['message'] is String ? map['message']! as String : 'Handshake rejected';
                failConnect(KiteonClientException(message, code: code));
                return;
              }

              if (_phase == _HandshakePhase.awaitServerHello) {
                if (map['type'] != 'server_hello' || map['v'] != kiteonProtocolVersion) {
                  throw KiteonClientException('Expected valid server_hello frame', code: 'INVALID_FRAME');
                }
                final daemonPubStr = map['daemonIdentityPub'] as String? ?? '';
                final daemonEphStr = map['daemonEphPub'] as String? ?? '';
                final daemonNonceStr = map['daemonNonce'] as String? ?? '';
                final serverSigStr = map['serverSig'] as String? ?? '';

                final daemonPubBytes = fromBase64Url(daemonPubStr, expectedBytes: kiteonKeyBytes);
                if (!timingSafeEqualBytes(daemonPubBytes, pinnedDaemonPubBytes)) {
                  throw KiteonClientException(
                    'Daemon identity public key mismatch (possible MITM)',
                    code: 'MITM_KEY_MISMATCH',
                  );
                }
                final daemonEphPub = fromBase64Url(daemonEphStr, expectedBytes: kiteonKeyBytes);
                final daemonNonce = fromBase64Url(daemonNonceStr, expectedBytes: kiteonNonceBytes);
                final serverSig = fromBase64Url(serverSigStr, expectedBytes: kiteonSignatureBytes);

                final transcriptHash = await computeHandshakeTranscript(
                  clientIdentityPub: options.clientIdentity.publicKey,
                  daemonIdentityPub: daemonPubBytes,
                  clientEphPub: clientEph.publicKey,
                  daemonEphPub: daemonEphPub,
                  clientNonce: clientNonce,
                  daemonNonce: daemonNonce,
                  clientId: options.clientId,
                  clientLabel: options.clientLabel ?? '',
                );

                final sigOk = await verifyHandshake('server', transcriptHash, serverSig, daemonPubBytes);
                if (!sigOk) {
                  throw KiteonClientException('Invalid daemon handshake signature', code: 'INVALID_SIGNATURE');
                }

                final sharedSecret = await computeSharedSecret(clientEph.privateKey, daemonEphPub);
                final keys = await deriveTransportKeys(sharedSecret, transcriptHash);
                final enc = EncryptedChannel(isClient: true, keys: keys);

                final clientSig = await signHandshake('client', transcriptHash, options.clientIdentity.privateKey);
                final String? pairingProof = pairingTokenBytes != null
                    ? toBase64Url(await computePairingProof(pairingTokenBytes, transcriptHash))
                    : null;

                // Re-verify generation and phase after async crypto awaits so closed connections never resurrect
                if (gen != _connectGen || _phase != _HandshakePhase.awaitServerHello || !identical(_ws, ws)) {
                  return;
                }

                pendingEncChannel = enc;
                final authFrame = <String, Object?>{
                  'type': 'client_auth',
                  'v': kiteonProtocolVersion,
                  'clientSig': toBase64Url(clientSig),
                  if (pairingProof != null) 'pairingProof': pairingProof,
                };
                _phase = _HandshakePhase.awaitServerReady;
                ws.sink.add(jsonEncode(authFrame));
                return;
              }

              if (_phase == _HandshakePhase.awaitServerReady && pendingEncChannel != null) {
                if (map['type'] != 'server_ready' || map['v'] != kiteonProtocolVersion) {
                  throw KiteonClientException('Expected valid server_ready frame', code: 'INVALID_FRAME');
                }
                final ready = ServerReadyInfo.fromJson(map);
                if (gen != _connectGen || _phase != _HandshakePhase.awaitServerReady || !identical(_ws, ws)) {
                  return;
                }
                _connectTimer?.cancel();
                _connectTimer = null;
                _encChannel = pendingEncChannel;
                pendingEncChannel = null;
                _phase = _HandshakePhase.established;
                _setState(KiteonConnectionState.connected);
                if (!connectCompleter.isCompleted) {
                  connectCompleter.complete(ready);
                }
                return;
              }

              if (_phase == _HandshakePhase.established && _encChannel != null) {
                final env = EncryptedEnvelope.fromJson(map);
                final decrypted = await _encChannel!.decryptJson(env);
                if (gen != _connectGen || _phase != _HandshakePhase.established || !identical(_ws, ws)) {
                  return;
                }
                _dispatchDaemonMessage(decrypted);
              }
            } catch (err) {
              if (gen != _connectGen || _phase == _HandshakePhase.closed) return;
              if (_phase == _HandshakePhase.established) {
                _terminateSocket(errorState: true, reason: 'Decryption or frame validation failed: $err');
              } else {
                failConnect(err);
              }
            }
          });
        },
        onError: (Object err) {
          if (gen != _connectGen) return;
          failConnect(KiteonClientException('WebSocket stream error: $err', code: 'STREAM_ERROR'));
        },
        onDone: () {
          // Wait for already-received encrypted frames queued in `_recvQueue` to finish
          // async decryption before closing state, avoiding dropped trailing frames.
          unawaited(
            _recvQueue.whenComplete(() {
              if (gen != _connectGen || _phase == _HandshakePhase.closed) return;
              if (!connectCompleter.isCompleted) {
                connectCompleter.completeError(
                  KiteonClientException('Connection closed before handshake completed', code: 'CLOSED_EARLY'),
                );
              }
              _cleanupClosedState(errorState: false, reason: 'Connection closed');
            }),
          );
        },
        cancelOnError: true,
      );

      // Send Step 1 client_hello (NEVER includes raw pairingToken — only pairingTokenId)
      final clientHello = <String, Object?>{
        'type': 'client_hello',
        'v': kiteonProtocolVersion,
        'clientId': options.clientId,
        'clientIdentityPub': options.clientIdentity.publicKeyBase64Url,
        'clientEphPub': clientEph.publicKeyBase64Url,
        'clientNonce': toBase64Url(clientNonce),
        if (options.clientLabel != null && options.clientLabel!.isNotEmpty) 'clientLabel': options.clientLabel,
        if (pairingTokenId != null) 'pairingTokenId': pairingTokenId,
      };
      ws.sink.add(jsonEncode(clientHello));
    } catch (err) {
      failConnect(err);
    }
  }

  void _dispatchDaemonMessage(Map<String, Object?> msg) {
    final type = msg['type'];
    if (type == 'pong') {
      final reqId = msg['reqId'];
      final serverTs = msg['serverTs'];
      if (reqId is String && serverTs is int) {
        final c = _pendingPings.remove(reqId);
        if (c != null && !c.isCompleted) c.complete(serverTs);
      }
      return;
    }
    if (type == 'response') {
      final resp = DaemonResponse.fromJson(msg);
      final c = _pendingReqs.remove(resp.reqId);
      if (c != null && !c.isCompleted) c.complete(resp);
      return;
    }
    if (type == 'event') {
      final rawEv = msg['event'];
      if (rawEv is Map<Object?, Object?>) {
        final event = EventRecord.fromJson(rawEv.map((k, v) => MapEntry(k.toString(), v)));
        if (!_eventsController.isClosed) _eventsController.add(event);
      }
      return;
    }
    if (type == 'sync_batch') {
      final batch = SyncBatch.fromJson(msg);
      if (!_syncController.isClosed) _syncController.add(batch);
      return;
    }
    if (type == 'thread_updated') {
      final rawThread = msg['thread'];
      if (rawThread is Map<Object?, Object?>) {
        final thread = ThreadSummary.fromJson(rawThread.map((k, v) => MapEntry(k.toString(), v)));
        if (!_threadUpdatedController.isClosed) _threadUpdatedController.add(thread);
      }
      return;
    }
    if (type == 'thread_deleted') {
      final tid = msg['threadId'];
      if (tid is String && tid.isNotEmpty && !_threadDeletedController.isClosed) {
        _threadDeletedController.add(tid);
      }
      return;
    }
    if (type == 'engines_updated') {
      final catalog = EngineCatalog.fromJson(msg);
      if (!_enginesUpdatedController.isClosed) {
        _enginesUpdatedController.add(catalog);
      }
    }
  }

  /// Sends an encrypted frame strictly serialized so wire counter order matches encryption order.
  Future<void> _sendEncrypted(Map<String, Object?> payload) {
    final completer = Completer<void>();
    _sendQueue = _sendQueue.then((_) async {
      try {
        final ws = _ws;
        final enc = _encChannel;
        if (_phase != _HandshakePhase.established || ws == null || enc == null) {
          throw KiteonClientException('Client is not connected', code: 'NOT_CONNECTED');
        }
        final envelope = await enc.encryptJson(payload);
        if (_phase != _HandshakePhase.established || !identical(_ws, ws)) {
          throw KiteonClientException('Connection closed while encrypting', code: 'NOT_CONNECTED');
        }
        ws.sink.add(jsonEncode(envelope.toJson()));
        completer.complete();
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    return completer.future;
  }

  Future<int> ping() async {
    final reqId = 'ping_${_nextReqId++}';
    final completer = Completer<int>();
    // Pre-attach an error absorber so disconnect errors arriving while
    // `_sendEncrypted` is awaiting `_sendQueue` never leak as unhandled async errors.
    unawaited(completer.future.then<void>((_) {}, onError: (Object _) {}));
    _pendingPings[reqId] = completer;
    try {
      await _sendEncrypted({
        'type': 'ping',
        'reqId': reqId,
        'ts': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (err) {
      _pendingPings.remove(reqId);
      rethrow;
    }
    return completer.future.timeout(
      options.requestTimeout,
      onTimeout: () {
        _pendingPings.remove(reqId);
        throw KiteonClientException('Ping timed out', code: 'TIMEOUT');
      },
    );
  }

  Future<DaemonResponse> _request(Map<String, Object?> body) async {
    final reqId = 'req_${_nextReqId++}';
    final completer = Completer<DaemonResponse>();
    // Pre-attach an error absorber so disconnect errors arriving while
    // `_sendEncrypted` is awaiting `_sendQueue` never leak as unhandled async errors.
    unawaited(completer.future.then<void>((_) {}, onError: (Object _) {}));
    _pendingReqs[reqId] = completer;
    try {
      await _sendEncrypted({...body, 'reqId': reqId});
    } catch (err) {
      _pendingReqs.remove(reqId);
      rethrow;
    }
    final resp = await completer.future.timeout(
      options.requestTimeout,
      onTimeout: () {
        _pendingReqs.remove(reqId);
        throw KiteonClientException('Request ${body['type']} timed out', code: 'TIMEOUT');
      },
    );
    if (!resp.ok) {
      throw KiteonClientException(
        resp.error?.message ?? 'Request failed',
        code: resp.error?.code ?? 'REQUEST_FAILED',
      );
    }
    return resp;
  }

  Future<EngineCatalog> listEngines() async {
    final resp = await _request({'type': 'list_engines'});
    return EngineCatalog.fromJson(resp.result ?? const <String, Object?>{});
  }

  Future<EngineCatalog> probeEngineModels({String? engineId, bool force = false}) async {
    final resp = await _request({
      'type': 'probe_engine',
      if (engineId != null && engineId.trim().isNotEmpty) 'engineId': engineId.trim(),
      if (force) 'force': true,
    });
    return EngineCatalog.fromJson(resp.result ?? const <String, Object?>{});
  }

  Future<List<ThreadSummary>> listThreads() async {
    final resp = await _request({'type': 'list_threads'});
    final raw = resp.result?['threads'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => ThreadSummary.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
        .toList(growable: false);
  }

  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
  }) async {
    final trimmedModel = modelId?.trim();
    final resp = await _request({
      'type': 'create_thread',
      'cwd': cwd,
      if (engineId != null) 'engineId': engineId,
      if (trimmedModel != null && trimmedModel.isNotEmpty) 'modelId': trimmedModel,
      if (title != null) 'title': title,
    });
    final rawThread = resp.result?['thread'];
    if (rawThread is! Map<Object?, Object?>) {
      throw KiteonClientException('Daemon response missing thread');
    }
    return ThreadSummary.fromJson(rawThread.map((k, v) => MapEntry(k.toString(), v)));
  }

  Future<ThreadSummary> renameThread({
    required String threadId,
    required String title,
  }) async {
    final resp = await _request({
      'type': 'rename_thread',
      'threadId': threadId,
      'title': title.trim(),
    });
    final rawThread = resp.result?['thread'];
    if (rawThread is! Map<Object?, Object?>) {
      throw KiteonClientException('Daemon response missing renamed thread');
    }
    return ThreadSummary.fromJson(rawThread.map((k, v) => MapEntry(k.toString(), v)));
  }

  Future<void> deleteThread(String threadId) async {
    await _request({
      'type': 'delete_thread',
      'threadId': threadId,
    });
  }

  Future<EngineSwitchResult> switchEngine({
    required String threadId,
    required String engineId,
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) async {
    final trimmedNote = handoffNote?.trim();
    final trimmedModel = modelId?.trim();
    final resp = await _request({
      'type': 'switch_engine',
      'threadId': threadId,
      'engineId': engineId,
      if (trimmedModel != null && trimmedModel.isNotEmpty) 'modelId': trimmedModel,
      'includeHandoffContext': includeHandoffContext,
      if (trimmedNote != null && trimmedNote.isNotEmpty) 'handoffNote': trimmedNote,
    });
    final result = resp.result;
    if (result == null) {
      throw KiteonClientException('Daemon response missing switch_engine result');
    }
    return EngineSwitchResult.fromJson(result);
  }

  /// Subscribes to [threadId] serialized per thread so concurrent calls cannot steal each other's
  /// `sync_batch`, and fails immediately on `disconnect()`/`dispose()` with zero unhandled errors.
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0}) {
    final prev = _subscribeQueues[threadId] ?? Future<void>.value();
    final resultCompleter = Completer<SyncBatch>();
    final next = prev.then((_) async {
      try {
        final batch = await _subscribeThreadOnce(threadId, afterSeq: afterSeq);
        resultCompleter.complete(batch);
      } catch (err, st) {
        resultCompleter.completeError(err, st);
      }
    });
    late final Future<void> tail;
    tail = next.whenComplete(() {
      if (identical(_subscribeQueues[threadId], tail)) {
        _subscribeQueues.remove(threadId);
      }
    });
    _subscribeQueues[threadId] = tail;
    return resultCompleter.future;
  }

  Future<SyncBatch> _subscribeThreadOnce(String threadId, {required int afterSeq}) async {
    final batchCompleter = Completer<SyncBatch>();
    // Pre-attach an error absorber so failing before `await batchCompleter.future` never leaks unhandled errors
    unawaited(batchCompleter.future.then<void>((_) {}, onError: (Object _) {}));
    _pendingSyncWaiters.add(batchCompleter);

    late final StreamSubscription<SyncBatch> sub;
    sub = syncBatches.listen(
      (b) {
        if (b.threadId == threadId && !batchCompleter.isCompleted) {
          batchCompleter.complete(b);
        }
      },
      onDone: () {
        if (!batchCompleter.isCompleted) {
          batchCompleter.completeError(
            KiteonClientException('Disconnected while waiting for sync_batch', code: 'DISCONNECTED'),
          );
        }
      },
    );
    try {
      await _request({
        'type': 'subscribe_thread',
        'threadId': threadId,
        'afterSeq': afterSeq,
      });
      return await batchCompleter.future.timeout(
        options.requestTimeout,
        onTimeout: () => throw KiteonClientException('Timed out waiting for sync_batch', code: 'TIMEOUT'),
      );
    } finally {
      _pendingSyncWaiters.remove(batchCompleter);
      unawaited(sub.cancel().catchError((Object _) {}));
    }
  }

  Future<void> unsubscribeThread(String threadId) async {
    await _request({'type': 'unsubscribe_thread', 'threadId': threadId});
  }

  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
  }) async {
    await _request({
      'type': 'send_prompt',
      'threadId': threadId,
      'text': text,
      if (attachments.isNotEmpty)
        'attachments': attachments.map((a) => a.toJson()).toList(growable: false),
      if (clientMessageId != null) 'clientMessageId': clientMessageId,
    });
  }

  Future<bool> cancelTurn(String threadId) async {
    final resp = await _request({'type': 'cancel_turn', 'threadId': threadId});
    return resp.result?['cancelled'] == true;
  }

  Future<void> replyPermission({
    required String threadId,
    required String requestId,
    required String outcome, // 'selected' | 'cancelled'
    String? optionId,
  }) async {
    await _request({
      'type': 'reply_permission',
      'threadId': threadId,
      'requestId': requestId,
      'outcome': outcome,
      if (optionId != null) 'optionId': optionId,
    });
  }

  Future<SessionConfigSnapshot> setMode(String threadId, String modeId) async {
    final resp = await _request({'type': 'set_mode', 'threadId': threadId, 'modeId': modeId});
    final raw = resp.result?['config'];
    if (raw is Map<Object?, Object?>) {
      return SessionConfigSnapshot.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    return const SessionConfigSnapshot();
  }

  Future<SessionConfigSnapshot> setConfigOption(String threadId, String configId, String value) async {
    final resp = await _request({
      'type': 'set_config_option',
      'threadId': threadId,
      'configId': configId,
      'value': value,
    });
    final raw = resp.result?['config'];
    if (raw is Map<Object?, Object?>) {
      return SessionConfigSnapshot.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    return const SessionConfigSnapshot();
  }

  Future<UsageReportSnapshot> getUsage({bool forceRefresh = false}) async {
    final resp = await _request({
      'type': 'get_usage',
      if (forceRefresh) 'forceRefresh': true,
    });
    final raw = resp.result?['usage'];
    if (raw is Map<Object?, Object?>) {
      return UsageReportSnapshot.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    return UsageReportSnapshot(
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
      source: 'acp',
    );
  }

  void _terminateSocket({required bool errorState, String reason = 'Closed'}) {
    final ws = _ws;
    _cleanupClosedState(errorState: errorState, reason: reason);
    if (ws == null) return;
    // WHATWG / Dart web_socket requires client close codes to be 1000 or 3000..4999
    final code = errorState ? 4008 : 1000;
    try {
      unawaited(ws.sink.close(code).catchError((Object _) {}));
    } catch (_) {
      // ignore
    }
  }

  void _cleanupClosedState({required bool errorState, required String reason}) {
    _connectGen += 1;
    _connectTimer?.cancel();
    _connectTimer = null;
    final pendingConnect = _connectCompleter;
    _connectCompleter = null;

    _phase = _HandshakePhase.closed;
    _encChannel = null;
    _ws = null;
    final sub = _wsSub;
    _wsSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }

    final err = KiteonClientException(reason, code: 'DISCONNECTED');
    if (pendingConnect != null && !pendingConnect.isCompleted) {
      pendingConnect.completeError(err);
    }
    for (final c in _pendingReqs.values) {
      if (!c.isCompleted) c.completeError(err);
    }
    _pendingReqs.clear();
    for (final c in _pendingPings.values) {
      if (!c.isCompleted) c.completeError(err);
    }
    _pendingPings.clear();
    for (final c in _pendingSyncWaiters) {
      if (!c.isCompleted) c.completeError(err);
    }
    _pendingSyncWaiters.clear();

    _setState(errorState ? KiteonConnectionState.error : KiteonConnectionState.disconnected);
  }

  Future<void> disconnect() async {
    final ws = _ws;
    _cleanupClosedState(errorState: false, reason: 'Client disconnected');
    if (ws == null) return;
    try {
      await ws.sink.close(1000).timeout(const Duration(seconds: 2));
    } catch (_) {
      // ignore
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await disconnect();
    _subscribeQueues.clear();
    await _eventsController.close();
    await _syncController.close();
    await _threadUpdatedController.close();
    await _threadDeletedController.close();
    await _enginesUpdatedController.close();
    await _stateController.close();
  }
}
