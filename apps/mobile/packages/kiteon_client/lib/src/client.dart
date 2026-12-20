import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io' show HttpClient;
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'e2ee.dart';
import 'protocol_types.dart';
import 'queue_and_async_types.dart';
import 'work_item_types.dart';
import 'workspace_diff_types.dart';

part 'client_work_items.dart';

typedef WebSocketChannelFactory = WebSocketChannel Function(Uri uri);

class KiteonClientException implements Exception {
  KiteonClientException(this.message, {this.code});

  final String message;
  final String? code;

  @override
  String toString() => code != null
      ? 'KiteonClientException($code: $message)'
      : 'KiteonClientException: $message';
}

/// Optional encrypted RPCs pipelined immediately behind `client_auth` once
/// `server_hello` (pinned Ed25519 identity + signature) has been verified and
/// ephemeral forward-secret keys have been derived. Eliminates an entire RTT
/// on connect/reconnect without weakening `kiteon-e2ee-v1` security.
class KiteonBootstrapOptions {
  const KiteonBootstrapOptions({
    this.fetchThreads = true,
    this.fetchEngines = true,
    this.fetchWorkspaces = true,
    this.subscribeThreadId,
    this.subscribeAfterSeq = 0,
    this.subscribeSyncEpoch,
    this.holdPushEventsUntilReleased = false,
  });

  final bool fetchThreads;
  final bool fetchEngines;
  final bool fetchWorkspaces;
  final String? subscribeThreadId;
  final int subscribeAfterSeq;
  final String? subscribeSyncEpoch;

  /// When `true`, inbound push frames (`sync_batch`, `event`, `thread_updated`,
  /// `thread_deleted`, `engines_updated`, `workspaces_updated`) arriving after
  /// `server_ready` are buffered in arrival order until
  /// [KiteonClient.releaseBootstrapPushEvents] is called.
  final bool holdPushEventsUntilReleased;
}

class KiteonBootstrapHandles {
  const KiteonBootstrapHandles({
    this.threads,
    this.engines,
    this.workspaces,
    this.subscribedThreadId,
    this.subscribeBatch,
  });

  final Future<List<ThreadSummary>>? threads;
  final Future<EngineCatalog>? engines;
  final Future<WorkspaceDirectorySnapshot>? workspaces;
  final String? subscribedThreadId;
  final Future<SyncBatch>? subscribeBatch;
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
    this.keepaliveInterval = const Duration(seconds: 25),
    this.keepaliveTimeout = const Duration(seconds: 10),
    this.autoRecoverHistory = true,
    this.bootstrap,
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
  final Duration keepaliveInterval;
  final Duration keepaliveTimeout;

  /// When `true` (default), `subscribeThread` automatically walks `get_thread_history`
  /// pages before emitting `sync_batch`. Set `false` for progressive UIs that paint
  /// the latest tail immediately and fetch older pages on demand.
  final bool autoRecoverHistory;

  /// Optional pipelined encrypted RPCs sent immediately after `client_auth`
  /// within the same RTT window once server authentication succeeds.
  final KiteonBootstrapOptions? bootstrap;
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
class KiteonClient with KiteonClientWorkItems {
  KiteonClient(this.options);

  // Process-wide HttpClient preserves BoringSSL TLS session resumption tickets
  // across wss:// relay reconnects while bounding OS TCP/TLS stalls cleanly.
  static HttpClient? _sharedHttpClient;

  static HttpClient _getSharedHttpClient() {
    return _sharedHttpClient ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 15);
  }

  /// Drops any pooled idle sockets on OS network transitions (e.g. Wi-Fi <-> cellular)
  /// so subsequent reconnects never stall on sockets bound to a stale interface.
  static void resetSharedHttpClient() {
    final existing = _sharedHttpClient;
    _sharedHttpClient = null;
    existing?.close(force: true);
  }

  final KiteonClientOptions options;

  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  EncryptedChannel? _encChannel;
  _HandshakePhase _phase = _HandshakePhase.idle;
  KiteonConnectionState _connectionState = KiteonConnectionState.disconnected;

  int _connectGen = 0;
  Timer? _connectTimer;
  Timer? _keepaliveTimer;
  bool _keepaliveInFlight = false;
  DateTime? _lastInboundAt;
  Completer<ServerReadyInfo>? _connectCompleter;

  int _nextReqId = 1;
  Future<void> _sendQueue = Future<void>.value();
  Future<void> _recvQueue = Future<void>.value();

  final Map<String, Completer<DaemonResponse>> _pendingReqs = {};
  final Map<String, Completer<int>> _pendingPings = {};
  final Map<String, Future<void>> _subscribeQueues = {};
  final Map<String, Future<void>> _syncRecoveryPipelines = {};
  final Set<String> _syncRecoveryInProgress = {};
  final Map<String, List<EventRecord>> _deferredEventsDuringRecovery = {};
  final Map<String, ThreadSummary> _latestThreadsDuringRecovery = {};
  final Set<String> _deletedThreadsDuringRecovery = {};
  final Map<String, int> _syncRecoveryTokens = {};
  final Map<Completer<SyncBatch>, String> _pendingSyncWaiters = {};
  final Set<String> _unsubscribingThreads = {};
  final Map<String, int> _unsubscribeTokens = {};
  KiteonBootstrapHandles? _bootstrapHandles;
  bool _holdingBootstrapPushEvents = false;
  final List<({String kind, Object value})> _bufferedBootstrapPushEvents = [];
  static const int _maxBufferedBootstrapPushEvents = 4096;

  final StreamController<EventRecord> _eventsController =
      StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _syncController =
      StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _threadUpdatedController =
      StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _threadDeletedController =
      StreamController<String>.broadcast();
  final StreamController<EngineCatalog> _enginesUpdatedController =
      StreamController<EngineCatalog>.broadcast();
  final StreamController<WorkspaceDirectorySnapshot>
      _workspacesUpdatedController =
      StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final StreamController<WorkItemsUpdatedEvent> _workItemsUpdatedController =
      StreamController<WorkItemsUpdatedEvent>.broadcast();
  final StreamController<KiteonConnectionState> _stateController =
      StreamController<KiteonConnectionState>.broadcast();

  Stream<EventRecord> get events => _eventsController.stream;
  Stream<SyncBatch> get syncBatches => _syncController.stream;
  Stream<ThreadSummary> get threadUpdates => _threadUpdatedController.stream;
  Stream<String> get threadDeletes => _threadDeletedController.stream;
  Stream<EngineCatalog> get engineUpdates => _enginesUpdatedController.stream;
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates =>
      _workspacesUpdatedController.stream;
  Stream<WorkItemsUpdatedEvent> get workItemsUpdates =>
      _workItemsUpdatedController.stream;
  Stream<KiteonConnectionState> get connectionStates => _stateController.stream;
  KiteonConnectionState get connectionState => _connectionState;
  bool get isConnected => _phase == _HandshakePhase.established;
  DateTime? get lastInboundAt => _lastInboundAt;
  KiteonBootstrapHandles? get bootstrapHandles => _bootstrapHandles;
  bool _disposed = false;

  /// Replays any inbound push events (`sync_batch`, `event`, directory updates)
  /// buffered while [KiteonBootstrapOptions.holdPushEventsUntilReleased] was
  /// active, preserving exact wire arrival order.
  ///
  /// Any buffered `sync_batch` or `event` frames belonging to [dropThreadIds]
  /// are discarded (used when the active selection changed mid-handshake and
  /// the speculative bootstrap subscription is being unsubscribed).
  void releaseBootstrapPushEvents({
    Set<String> dropThreadIds = const <String>{},
  }) {
    if (!_holdingBootstrapPushEvents) return;
    _holdingBootstrapPushEvents = false;
    if (_bufferedBootstrapPushEvents.isEmpty) return;
    final pending = List<({String kind, Object value})>.of(
        _bufferedBootstrapPushEvents);
    _bufferedBootstrapPushEvents.clear();
    final gen = _connectGen;
    for (final item in pending) {
      if (_disposed ||
          gen != _connectGen ||
          _phase != _HandshakePhase.established) {
        return;
      }
      if (dropThreadIds.isNotEmpty) {
        if (item.kind == 'event' &&
            dropThreadIds.contains((item.value as EventRecord).threadId)) {
          continue;
        }
        if (item.kind == 'sync_batch' &&
            dropThreadIds.contains((item.value as SyncBatch).threadId)) {
          continue;
        }
      }
      _deliverPushEvent(item.kind, item.value);
    }
  }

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
        KiteonClientException('Client is already connecting or connected',
            code: 'ALREADY_CONNECTING'),
      );
    }

    final Uri wsUri;
    try {
      wsUri = Uri.parse(options.url);
    } on FormatException {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('Invalid WebSocket URL: ${options.url}',
            code: 'INVALID_URL'),
      );
    }
    if ((wsUri.scheme != 'ws' && wsUri.scheme != 'wss') || wsUri.host.isEmpty) {
      return Future<ServerReadyInfo>.error(
        KiteonClientException('WebSocket URL must use ws:// or wss://',
            code: 'INVALID_URL'),
      );
    }

    final Uint8List pinnedDaemonPubBytes;
    final Uint8List? pairingTokenBytes;
    try {
      pinnedDaemonPubBytes = fromBase64Url(options.pinnedDaemonIdentityPub,
          expectedBytes: kiteonKeyBytes);
      pairingTokenBytes = options.pairingToken != null
          ? fromBase64Url(options.pairingToken!, expectedBytes: kiteonKeyBytes)
          : null;
    } catch (err) {
      return Future<ServerReadyInfo>.error(err);
    }

    // Transition synchronously BEFORE any await to prevent concurrent connect() races.
    final gen = ++_connectGen;
    _phase = _HandshakePhase.connecting;
    _setState(KiteonConnectionState.connecting);
    _sendQueue = Future<void>.value();
    _recvQueue = Future<void>.value();
    _bootstrapHandles = null;
    _holdingBootstrapPushEvents = false;
    _bufferedBootstrapPushEvents.clear();
    _unsubscribingThreads.clear();
    _unsubscribeTokens.clear();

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
      failConnect(KiteonClientException('Handshake connect timed out',
          code: 'CONNECT_TIMEOUT'));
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

  static const int _maxInboundFrameChars =
      kiteonMaxEncryptedCiphertextChars + 4096;
  static const int _maxDeferredEventsPerThread = 4096;

  Future<void> _runConnectHandshake({
    required int gen,
    required Uri wsUri,
    required Uint8List pinnedDaemonPubBytes,
    required Uint8List? pairingTokenBytes,
    required Completer<ServerReadyInfo> connectCompleter,
    required void Function(Object err) failConnect,
  }) async {
    try {
      // Kick off ephemeral X25519 keygen and pairingTokenId hashing in parallel
      // with TCP/TLS/WebSocket upgrade instead of stalling socket open on crypto.
      final Future<String?> pairingTokenIdFuture = pairingTokenBytes != null
          ? computePairingTokenId(pairingTokenBytes).then(toBase64Url)
          : Future<String?>.value(null);
      final Future<RawKeyPair> clientEphFuture = generateEphemeralKeyPair();
      // Pre-attach error absorbers so a fast socket failure never leaks an
      // unhandled async error from in-flight crypto futures.
      unawaited(pairingTokenIdFuture.then<void>((_) {}, onError: (Object _) {}));
      unawaited(clientEphFuture.then<void>((_) {}, onError: (Object _) {}));
      final clientNonce = randomBytes(kiteonNonceBytes);

      final WebSocketChannel ws;
      final customFactory = options.channelFactory;
      if (customFactory != null) {
        ws = customFactory(wsUri);
      } else {
        ws = IOWebSocketChannel.connect(
          wsUri,
          connectTimeout: options.connectTimeout,
          customClient: _getSharedHttpClient(),
        );
      }
      _ws = ws;
      _phase = _HandshakePhase.awaitServerHello;

      try {
        await ws.ready.timeout(options.connectTimeout);
      } catch (err) {
        if (gen != _connectGen) {
          unawaited(ws.sink.close(1000).catchError((Object _) {}));
          return;
        }
        failConnect(KiteonClientException('Failed to open WebSocket: $err',
            code: 'CONNECT_FAILED'));
        return;
      }

      final clientEph = await clientEphFuture;
      final pairingTokenId = await pairingTokenIdFuture;

      void wipeHandshakeSecrets({Uint8List? sharedSecret}) {
        clientEph.privateKey.fillRange(0, clientEph.privateKey.length, 0);
        if (pairingTokenBytes != null) {
          pairingTokenBytes.fillRange(0, pairingTokenBytes.length, 0);
        }
        if (sharedSecret != null) {
          sharedSecret.fillRange(0, sharedSecret.length, 0);
        }
      }

      if (gen != _connectGen ||
          _phase != _HandshakePhase.awaitServerHello ||
          !identical(_ws, ws)) {
        wipeHandshakeSecrets();
        unawaited(ws.sink.close(1000).catchError((Object _) {}));
        return;
      }

      EncryptedChannel? pendingEncChannel;

      _wsSub = ws.stream.listen(
        (dynamic raw) {
          if (gen == _connectGen &&
              _phase != _HandshakePhase.closed &&
              identical(_ws, ws)) {
            // Stamp inbound activity BEFORE async AES-GCM decryption so keepalive
            // and network probes know bytes are actively arriving on this socket.
            _lastInboundAt = DateTime.now();
          }
          // Serialize incoming messages to preserve strict frame counter ordering across async crypto
          _recvQueue = _recvQueue.then((_) async {
            if (gen != _connectGen ||
                _phase == _HandshakePhase.closed ||
                !identical(_ws, ws)) {
              return;
            }
            try {
              final String text;
              if (raw is String) {
                if (raw.length > _maxInboundFrameChars) {
                  throw KiteonClientException(
                      'Inbound WebSocket frame exceeds maximum size limit',
                      code: 'FRAME_TOO_LARGE');
                }
                text = raw;
              } else if (raw is List<int>) {
                if (raw.length > _maxInboundFrameChars) {
                  throw KiteonClientException(
                      'Inbound WebSocket frame exceeds maximum size limit',
                      code: 'FRAME_TOO_LARGE');
                }
                try {
                  text = utf8.decode(raw);
                } on FormatException {
                  throw KiteonClientException(
                      'Invalid UTF-8 binary frame from daemon',
                      code: 'INVALID_FRAME');
                }
              } else {
                throw KiteonClientException(
                    'Unexpected binary/non-string WebSocket frame',
                    code: 'INVALID_FRAME');
              }

              final Object? decoded;
              try {
                decoded = jsonDecode(text);
              } catch (_) {
                throw KiteonClientException('Invalid JSON from daemon',
                    code: 'INVALID_FRAME');
              }
              if (decoded is! Map<Object?, Object?>) {
                throw KiteonClientException('Expected JSON object frame',
                    code: 'INVALID_FRAME');
              }
              final map = decoded.map((k, v) => MapEntry(k.toString(), v));

              // Only accept plaintext handshake_error BEFORE the encrypted session is established
              if ((_phase == _HandshakePhase.awaitServerHello ||
                      _phase == _HandshakePhase.awaitServerReady) &&
                  map['type'] == 'handshake_error') {
                wipeHandshakeSecrets();
                pendingEncChannel?.dispose();
                pendingEncChannel = null;
                final code = map['code'] is String
                    ? map['code']! as String
                    : 'HANDSHAKE_ERROR';
                final message = map['message'] is String
                    ? map['message']! as String
                    : 'Handshake rejected';
                failConnect(KiteonClientException(message, code: code));
                return;
              }

              if (_phase == _HandshakePhase.awaitServerHello) {
                if (map['type'] != 'server_hello' ||
                    map['v'] is! int ||
                    map['v'] != kiteonProtocolVersion) {
                  throw KiteonClientException(
                      'Expected valid server_hello frame',
                      code: 'INVALID_FRAME');
                }
                final daemonPubStr = map['daemonIdentityPub'] as String? ?? '';
                final daemonEphStr = map['daemonEphPub'] as String? ?? '';
                final daemonNonceStr = map['daemonNonce'] as String? ?? '';
                final serverSigStr = map['serverSig'] as String? ?? '';

                final daemonPubBytes =
                    fromBase64Url(daemonPubStr, expectedBytes: kiteonKeyBytes);
                if (!timingSafeEqualBytes(
                    daemonPubBytes, pinnedDaemonPubBytes)) {
                  throw KiteonClientException(
                    'Daemon identity public key mismatch (possible MITM)',
                    code: 'MITM_KEY_MISMATCH',
                  );
                }
                final daemonEphPub =
                    fromBase64Url(daemonEphStr, expectedBytes: kiteonKeyBytes);
                final daemonNonce = fromBase64Url(daemonNonceStr,
                    expectedBytes: kiteonNonceBytes);
                final serverSig = fromBase64Url(serverSigStr,
                    expectedBytes: kiteonSignatureBytes);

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

                final sigOkFuture = verifyHandshake(
                    'server', transcriptHash, serverSig, daemonPubBytes);
                final sharedSecretFuture = computeSharedSecret(
                  clientEph.privateKey,
                  daemonEphPub,
                  myEphPub: clientEph.publicKey,
                );
                final clientSigFuture = signHandshake(
                  'client',
                  transcriptHash,
                  options.clientIdentity.privateKey,
                  identityPub: options.clientIdentity.publicKey,
                );
                final pairingProofFuture = pairingTokenBytes != null
                    ? computePairingProof(pairingTokenBytes, transcriptHash)
                        .then(toBase64Url)
                    : Future<String?>.value(null);
                // Absorb errors on sibling parallel crypto futures in case
                // server signature verification rejects first.
                unawaited(sharedSecretFuture.then<void>((_) {},
                    onError: (Object _) {}));
                unawaited(clientSigFuture.then<void>((_) {},
                    onError: (Object _) {}));
                unawaited(pairingProofFuture.then<void>((_) {},
                    onError: (Object _) {}));

                final sigOk = await sigOkFuture;
                if (!sigOk) {
                  throw KiteonClientException(
                      'Invalid daemon handshake signature',
                      code: 'INVALID_SIGNATURE');
                }

                final sharedSecret = await sharedSecretFuture;
                final TransportKeys keys;
                final String? pairingProof;
                try {
                  keys =
                      await deriveTransportKeys(sharedSecret, transcriptHash);
                  pairingProof = await pairingProofFuture;
                } finally {
                  wipeHandshakeSecrets(sharedSecret: sharedSecret);
                }
                final enc = EncryptedChannel(isClient: true, keys: keys);

                final clientSig = await clientSigFuture;

                // Re-verify generation and phase after async crypto awaits so closed connections never resurrect
                if (gen != _connectGen ||
                    _phase != _HandshakePhase.awaitServerHello ||
                    !identical(_ws, ws)) {
                  enc.dispose();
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
                final boot = options.bootstrap;
                if (boot != null) {
                  _holdingBootstrapPushEvents =
                      boot.holdPushEventsUntilReleased;
                  _bootstrapHandles = _enqueuePipelinedBootstrap(
                    gen: gen,
                    ws: ws,
                    enc: enc,
                    boot: boot,
                  );
                }
                return;
              }

              if (_phase == _HandshakePhase.awaitServerReady &&
                  pendingEncChannel != null) {
                if (map['type'] != 'server_ready' ||
                    map['v'] is! int ||
                    map['v'] != kiteonProtocolVersion) {
                  throw KiteonClientException(
                      'Expected valid server_ready frame',
                      code: 'INVALID_FRAME');
                }
                final ready = ServerReadyInfo.fromJson(map);
                if (gen != _connectGen ||
                    _phase != _HandshakePhase.awaitServerReady ||
                    !identical(_ws, ws)) {
                  return;
                }
                _connectTimer?.cancel();
                _connectTimer = null;
                _encChannel = pendingEncChannel;
                pendingEncChannel = null;
                _phase = _HandshakePhase.established;
                _lastInboundAt = DateTime.now();
                _startKeepalive(gen, ws);
                _setState(KiteonConnectionState.connected);
                if (!connectCompleter.isCompleted) {
                  connectCompleter.complete(ready);
                }
                return;
              }

              if (_phase == _HandshakePhase.established &&
                  _encChannel != null) {
                final env = EncryptedEnvelope.fromJson(map);
                final decrypted = await _encChannel!.decryptJson(env);
                if (gen != _connectGen ||
                    _phase != _HandshakePhase.established ||
                    !identical(_ws, ws)) {
                  return;
                }
                _dispatchDaemonMessage(decrypted);
              }
            } catch (err) {
              if (gen != _connectGen || _phase == _HandshakePhase.closed) {
                return;
              }
              if (_phase == _HandshakePhase.established) {
                developer.log(
                  '[KiteonClient] closing on frame error: ${err.runtimeType}: $err',
                  name: 'kiteon_client',
                );
                _terminateSocket(
                    errorState: true,
                    reason: 'Decryption or frame validation failed: $err');
              } else {
                wipeHandshakeSecrets();
                pendingEncChannel?.dispose();
                pendingEncChannel = null;
                failConnect(err);
              }
            }
          });
        },
        onError: (Object err) {
          if (gen != _connectGen) return;
          failConnect(KiteonClientException('WebSocket stream error: $err',
              code: 'STREAM_ERROR'));
        },
        onDone: () {
          // Wait for already-received encrypted frames queued in `_recvQueue` to finish
          // async decryption before closing state, avoiding dropped trailing frames.
          unawaited(
            _recvQueue.whenComplete(() {
              if (gen != _connectGen || _phase == _HandshakePhase.closed) {
                return;
              }
              if (!connectCompleter.isCompleted) {
                connectCompleter.completeError(
                  KiteonClientException(
                      'Connection closed before handshake completed',
                      code: 'CLOSED_EARLY'),
                );
              }
              _cleanupClosedState(
                  errorState: false, reason: 'Connection closed');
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
        if (options.clientLabel != null && options.clientLabel!.isNotEmpty)
          'clientLabel': options.clientLabel,
        if (pairingTokenId != null) 'pairingTokenId': pairingTokenId,
      };
      ws.sink.add(jsonEncode(clientHello));
    } catch (err) {
      failConnect(err);
    }
  }

  void _startKeepalive(int gen, WebSocketChannel ws) {
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    _keepaliveInFlight = false;
    if (options.keepaliveInterval <= Duration.zero) return;

    _keepaliveTimer = Timer.periodic(options.keepaliveInterval, (_) {
      if (gen != _connectGen ||
          _phase != _HandshakePhase.established ||
          !identical(_ws, ws)) {
        _keepaliveTimer?.cancel();
        _keepaliveTimer = null;
        return;
      }
      if (_keepaliveInFlight) return;
      _keepaliveInFlight = true;
      unawaited(_runKeepalivePing(gen, ws));
    });
  }

  Future<void> _runKeepalivePing(int gen, WebSocketChannel ws) async {
    final startedAt = DateTime.now();
    try {
      await ping().timeout(options.keepaliveTimeout);
    } catch (_) {
      if (gen != _connectGen ||
          _phase != _HandshakePhase.established ||
          !identical(_ws, ws)) {
        return;
      }
      // If fresh WebSocket bytes arrived after this ping began (e.g. a large
      // sync_batch decrypting ahead of pong in _recvQueue), keep the socket alive.
      final lastIn = _lastInboundAt;
      if (lastIn != null && lastIn.isAfter(startedAt)) {
        return;
      }
      _terminateSocket(errorState: true, reason: 'Keepalive ping timed out');
    } finally {
      if (gen == _connectGen) {
        _keepaliveInFlight = false;
      }
    }
  }

  void _emitOrBufferPush(String kind, Object value) {
    if (_disposed || _phase != _HandshakePhase.established) return;
    if (_holdingBootstrapPushEvents) {
      // Coalesce replaceable snapshot/metadata broadcasts so noisy directory
      // updates can never crowd out monotonic `sync_batch` / `event` frames.
      if (kind == 'engines_updated' ||
          kind == 'workspaces_updated' ||
          kind == 'work_items_updated') {
        _bufferedBootstrapPushEvents.removeWhere((item) => item.kind == kind);
      } else if (kind == 'thread_updated') {
        final tid = (value as ThreadSummary).threadId;
        _bufferedBootstrapPushEvents.removeWhere((item) =>
            item.kind == 'thread_updated' &&
            (item.value as ThreadSummary).threadId == tid);
      } else if (kind == 'thread_deleted') {
        final tid = value as String;
        _bufferedBootstrapPushEvents.removeWhere((item) =>
            (item.kind == 'thread_updated' &&
                (item.value as ThreadSummary).threadId == tid) ||
            (item.kind == 'event' && (item.value as EventRecord).threadId == tid) ||
            (item.kind == 'sync_batch' &&
                (item.value as SyncBatch).threadId == tid));
      }
      if (_bufferedBootstrapPushEvents.length >=
          _maxBufferedBootstrapPushEvents) {
        // Fail closed instead of silently dropping monotonic seq events and
        // creating an undetected gap in client timeline state.
        _terminateSocket(
          errorState: true,
          reason: 'Bootstrap push buffer exceeded safe capacity',
        );
        return;
      }
      _bufferedBootstrapPushEvents.add((kind: kind, value: value));
      return;
    }
    _deliverPushEvent(kind, value);
  }

  void _deliverPushEvent(String kind, Object value) {
    switch (kind) {
      case 'event':
        if (!_eventsController.isClosed) {
          _eventsController.add(value as EventRecord);
        }
      case 'sync_batch':
        if (!_syncController.isClosed) {
          _syncController.add(value as SyncBatch);
        }
      case 'thread_updated':
        if (!_threadUpdatedController.isClosed) {
          _threadUpdatedController.add(value as ThreadSummary);
        }
      case 'thread_deleted':
        if (!_threadDeletedController.isClosed) {
          _threadDeletedController.add(value as String);
        }
      case 'engines_updated':
        if (!_enginesUpdatedController.isClosed) {
          _enginesUpdatedController.add(value as EngineCatalog);
        }
      case 'workspaces_updated':
        if (!_workspacesUpdatedController.isClosed) {
          _workspacesUpdatedController
              .add(value as WorkspaceDirectorySnapshot);
        }
      case 'work_items_updated':
        if (!_workItemsUpdatedController.isClosed) {
          _workItemsUpdatedController.add(value as WorkItemsUpdatedEvent);
        }
    }
  }

  void _emitSyncBatch(SyncBatch batch) {
    for (final entry in _pendingSyncWaiters.entries.toList(growable: false)) {
      if (entry.value == batch.threadId && !entry.key.isCompleted) {
        entry.key.complete(batch);
        break;
      }
    }
    _emitOrBufferPush('sync_batch', batch);
  }

  KiteonBootstrapHandles _enqueuePipelinedBootstrap({
    required int gen,
    required WebSocketChannel ws,
    required EncryptedChannel enc,
    required KiteonBootstrapOptions boot,
  }) {
    Future<List<ThreadSummary>>? threads;
    if (boot.fetchThreads) {
      threads = _listThreadsInternal(
        expectedGen: gen,
        expectedWs: ws,
        pipelinedEnc: enc,
      );
      unawaited(threads.then<void>((_) {}, onError: (Object _) {}));
    }

    Future<EngineCatalog>? engines;
    if (boot.fetchEngines) {
      engines = _listEnginesInternal(
        expectedGen: gen,
        expectedWs: ws,
        pipelinedEnc: enc,
      );
      unawaited(engines.then<void>((_) {}, onError: (Object _) {}));
    }

    Future<WorkspaceDirectorySnapshot>? workspaces;
    if (boot.fetchWorkspaces) {
      workspaces = _listWorkspacesInternal(
        expectedGen: gen,
        expectedWs: ws,
        pipelinedEnc: enc,
      );
      unawaited(workspaces.then<void>((_) {}, onError: (Object _) {}));
    }

    String? subTid;
    Future<SyncBatch>? subBatch;
    final rawSubTid = boot.subscribeThreadId?.trim();
    if (rawSubTid != null && rawSubTid.isNotEmpty) {
      subTid = rawSubTid;
      subBatch = _subscribeThreadQueued(
        rawSubTid,
        afterSeq: boot.subscribeAfterSeq,
        syncEpoch: boot.subscribeSyncEpoch,
        expectedGen: gen,
        expectedWs: ws,
        pipelinedEnc: enc,
      );
      unawaited(subBatch.then<void>((_) {}, onError: (Object _) {}));
    }

    return KiteonBootstrapHandles(
      threads: threads,
      engines: engines,
      workspaces: workspaces,
      subscribedThreadId: subTid,
      subscribeBatch: subBatch,
    );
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
        final event = EventRecord.fromJson(
            rawEv.map((k, v) => MapEntry(k.toString(), v)));
        if (_unsubscribingThreads.contains(event.threadId)) {
          return;
        }
        if (_syncRecoveryInProgress.contains(event.threadId)) {
          final bucket = _deferredEventsDuringRecovery.putIfAbsent(
              event.threadId, () => <EventRecord>[]);
          if (bucket.length >= _maxDeferredEventsPerThread) {
            _cancelSyncRecovery(event.threadId);
            _terminateSocket(
              errorState: true,
              reason:
                  'Deferred live event buffer exceeded $_maxDeferredEventsPerThread during history recovery',
            );
            return;
          }
          bucket.add(event);
        } else {
          _emitOrBufferPush('event', event);
        }
      }
      return;
    }
    if (type == 'sync_batch') {
      final batch = SyncBatch.fromJson(msg);
      if (_unsubscribingThreads.contains(batch.threadId)) {
        return;
      }
      _queueSyncBatch(batch);
      return;
    }
    if (type == 'thread_updated') {
      final rawThread = msg['thread'];
      if (rawThread is Map<Object?, Object?>) {
        final thread = ThreadSummary.fromJson(
            rawThread.map((k, v) => MapEntry(k.toString(), v)));
        if (_syncRecoveryInProgress.contains(thread.threadId)) {
          _latestThreadsDuringRecovery[thread.threadId] = thread;
        }
        _emitOrBufferPush('thread_updated', thread);
      }
      return;
    }
    if (type == 'thread_deleted') {
      final tid = msg['threadId'];
      if (tid is String && tid.isNotEmpty) {
        if (_syncRecoveryInProgress.contains(tid)) {
          _deletedThreadsDuringRecovery.add(tid);
        }
        _emitOrBufferPush('thread_deleted', tid);
      }
      return;
    }
    if (type == 'engines_updated') {
      final catalog = EngineCatalog.fromJson(msg);
      _emitOrBufferPush('engines_updated', catalog);
      return;
    }
    if (type == 'workspaces_updated') {
      final snapshot =
          WorkspaceDirectorySnapshot.fromJson(msg, defaultSupported: true);
      _emitOrBufferPush('workspaces_updated', snapshot);
      return;
    }
    if (type == 'work_items_updated') {
      final event = WorkItemsUpdatedEvent.fromJson(msg);
      _emitOrBufferPush('work_items_updated', event);
    }
  }

  void _queueSyncBatch(SyncBatch batch) {
    final threadId = batch.threadId;
    if ((!options.autoRecoverHistory || !batch.hasOlder) &&
        !_syncRecoveryInProgress.contains(threadId)) {
      _emitSyncBatch(batch);
      return;
    }

    final generation = _connectGen;
    final recoveryToken = _syncRecoveryTokens[threadId] ?? 0;
    _syncRecoveryInProgress.add(threadId);
    final previous = _syncRecoveryPipelines[threadId] ?? Future<void>.value();
    final next = previous.then((_) =>
        _processSyncBatchAfterRecovery(batch, generation, recoveryToken));
    late final Future<void> tail;
    tail = next.whenComplete(() {
      if (!identical(_syncRecoveryPipelines[threadId], tail)) return;
      _syncRecoveryPipelines.remove(threadId);
      _syncRecoveryInProgress.remove(threadId);
      _latestThreadsDuringRecovery.remove(threadId);
      final wasDeleted = _deletedThreadsDuringRecovery.remove(threadId);
      final deferred = _deferredEventsDuringRecovery.remove(threadId);
      if (deferred == null ||
          wasDeleted ||
          generation != _connectGen ||
          _eventsController.isClosed) {
        return;
      }
      deferred.sort((a, b) => a.seq.compareTo(b.seq));
      for (final event in deferred) {
        if (_disposed ||
            generation != _connectGen ||
            _phase != _HandshakePhase.established) {
          break;
        }
        _emitOrBufferPush('event', event);
      }
    });
    _syncRecoveryPipelines[threadId] = tail;
    unawaited(tail.catchError((Object _) {}));
  }

  bool _isSyncRecoveryCurrent(
      String threadId, int generation, int recoveryToken) {
    return generation == _connectGen &&
        recoveryToken == (_syncRecoveryTokens[threadId] ?? 0) &&
        _phase != _HandshakePhase.closed &&
        !_disposed;
  }

  void _cancelSyncRecovery(String threadId) {
    _syncRecoveryTokens[threadId] = (_syncRecoveryTokens[threadId] ?? 0) + 1;
    final err = KiteonClientException('History recovery was cancelled',
        code: 'HISTORY_CANCELLED');
    for (final entry in _pendingSyncWaiters.entries.toList(growable: false)) {
      if (entry.value != threadId) continue;
      if (!entry.key.isCompleted) entry.key.completeError(err);
      _pendingSyncWaiters.remove(entry.key);
    }
    _syncRecoveryPipelines.remove(threadId);
    _syncRecoveryInProgress.remove(threadId);
    _deferredEventsDuringRecovery.remove(threadId);
    _latestThreadsDuringRecovery.remove(threadId);
    _deletedThreadsDuringRecovery.remove(threadId);
  }

  Future<void> _processSyncBatchAfterRecovery(
      SyncBatch batch, int generation, int recoveryToken) async {
    var outgoing = batch;
    if (batch.hasOlder) {
      try {
        outgoing =
            await _recoverCompleteHistory(batch, generation, recoveryToken);
      } catch (err) {
        outgoing = batch.withHistoryError(err.toString());
      }
    }
    if (!_isSyncRecoveryCurrent(batch.threadId, generation, recoveryToken) ||
        _syncController.isClosed) {
      return;
    }
    if (_deletedThreadsDuringRecovery.contains(batch.threadId)) {
      outgoing = outgoing.withHistoryError(KiteonClientException(
              'Thread deleted during history recovery',
              code: 'THREAD_NOT_FOUND')
          .toString());
    } else {
      final latestThread = _latestThreadsDuringRecovery[batch.threadId];
      if (latestThread != null) {
        outgoing = outgoing.withThreadSummary(latestThread);
      }
    }
    _emitSyncBatch(outgoing);
  }

  /// Sends an encrypted frame strictly serialized so wire counter order matches encryption order.
  Future<void> _sendEncrypted(
    Map<String, Object?> payload, {
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) {
    // Bind non-pipelined sends synchronously to the current connection generation
    // and socket so queued RPCs from an older connection can never execute on a
    // newer reconnected session.
    final boundGen = expectedGen ?? _connectGen;
    final boundWs = expectedWs ?? _ws;
    if (boundWs == null ||
        (pipelinedEnc == null &&
            (_phase != _HandshakePhase.established || _encChannel == null))) {
      return Future<void>.error(
        KiteonClientException('Client is not connected', code: 'NOT_CONNECTED'),
      );
    }
    final completer = Completer<void>();
    _sendQueue = _sendQueue.then((_) async {
      try {
        final ws = _ws;
        if (ws == null || boundGen != _connectGen || !identical(boundWs, ws)) {
          throw KiteonClientException('Client is not connected',
              code: 'NOT_CONNECTED');
        }
        final isPipelinedAllowed = pipelinedEnc != null &&
            (_phase == _HandshakePhase.awaitServerReady ||
                _phase == _HandshakePhase.established);
        final enc = isPipelinedAllowed ? pipelinedEnc : _encChannel;
        if (enc == null ||
            (!isPipelinedAllowed && _phase != _HandshakePhase.established)) {
          throw KiteonClientException('Client is not connected',
              code: 'NOT_CONNECTED');
        }
        final envelope = await enc.encryptJson(payload);
        final stillValid = boundGen == _connectGen &&
            identical(boundWs, _ws) &&
            (isPipelinedAllowed
                ? (_phase == _HandshakePhase.awaitServerReady ||
                    _phase == _HandshakePhase.established)
                : _phase == _HandshakePhase.established);
        if (!stillValid) {
          throw KiteonClientException('Connection closed while encrypting',
              code: 'NOT_CONNECTED');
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

  @override
  Future<DaemonResponse> _sendWorkItemRequest(Map<String, Object?> body) =>
      _request(body);

  Future<DaemonResponse> _request(
    Map<String, Object?> body, {
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) async {
    final reqId = 'req_${_nextReqId++}';
    final completer = Completer<DaemonResponse>();
    // Pre-attach an error absorber so disconnect errors arriving while
    // `_sendEncrypted` is awaiting `_sendQueue` never leak as unhandled async errors.
    unawaited(completer.future.then<void>((_) {}, onError: (Object _) {}));
    _pendingReqs[reqId] = completer;
    try {
      await _sendEncrypted(
        {...body, 'reqId': reqId},
        expectedGen: expectedGen,
        expectedWs: expectedWs,
        pipelinedEnc: pipelinedEnc,
      );
    } catch (err) {
      _pendingReqs.remove(reqId);
      rethrow;
    }
    final resp = await completer.future.timeout(
      options.requestTimeout,
      onTimeout: () {
        _pendingReqs.remove(reqId);
        throw KiteonClientException('Request ${body['type']} timed out',
            code: 'TIMEOUT');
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

  Future<EngineCatalog> listEngines() => _listEnginesInternal();

  Future<EngineCatalog> _listEnginesInternal({
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) async {
    final resp = await _request(
      {'type': 'list_engines'},
      expectedGen: expectedGen,
      expectedWs: expectedWs,
      pipelinedEnc: pipelinedEnc,
    );
    return EngineCatalog.fromJson(resp.result ?? const <String, Object?>{});
  }

  Future<EngineCatalog> probeEngineModels(
      {String? engineId, bool force = false}) async {
    final resp = await _request({
      'type': 'probe_engine',
      if (engineId != null && engineId.trim().isNotEmpty)
        'engineId': engineId.trim(),
      if (force) 'force': true,
    });
    return EngineCatalog.fromJson(resp.result ?? const <String, Object?>{});
  }

  Future<List<ThreadSummary>> listThreads() => _listThreadsInternal();

  Future<List<ThreadSummary>> _listThreadsInternal({
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) async {
    final resp = await _request(
      {'type': 'list_threads'},
      expectedGen: expectedGen,
      expectedWs: expectedWs,
      pipelinedEnc: pipelinedEnc,
    );
    final raw = resp.result?['threads'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) =>
            ThreadSummary.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
        .toList(growable: false);
  }

  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final trimmedModel = modelId?.trim();
    final trimmedWsId = workspaceId?.trim();
    final resp = await _request({
      'type': 'create_thread',
      'cwd': cwd,
      if (engineId != null) 'engineId': engineId,
      if (trimmedModel != null && trimmedModel.isNotEmpty)
        'modelId': trimmedModel,
      if (title != null) 'title': title,
      if (trimmedWsId != null && trimmedWsId.isNotEmpty)
        'workspaceId': trimmedWsId,
    });
    final rawThread = resp.result?['thread'];
    if (rawThread is! Map<Object?, Object?>) {
      throw KiteonClientException('Daemon response missing thread');
    }
    return ThreadSummary.fromJson(
        rawThread.map((k, v) => MapEntry(k.toString(), v)));
  }

  Future<WorkspaceDirectorySnapshot> listWorkspaces() =>
      _listWorkspacesInternal();

  Future<WorkspaceDirectorySnapshot> _listWorkspacesInternal({
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) async {
    final resp = await _request(
      {'type': 'list_workspaces'},
      expectedGen: expectedGen,
      expectedWs: expectedWs,
      pipelinedEnc: pipelinedEnc,
    );
    return WorkspaceDirectorySnapshot.fromJson(
        resp.result ?? const <String, Object?>{});
  }

  Future<WorkspaceDescriptor> createWorkspace({
    required String kind, // 'directory' | 'worktree'
    String? path,
    String? projectId,
    String? title,
    String? mode, // 'branch-off' | 'checkout'
    String? branchName,
    String? baseBranch,
  }) async {
    final trimmedPath = path?.trim();
    final trimmedProj = projectId?.trim();
    final trimmedTitle = title?.trim();
    final trimmedBranch = branchName?.trim();
    final trimmedBase = baseBranch?.trim();
    final resp = await _request({
      'type': 'create_workspace',
      'kind': kind,
      if (trimmedPath != null && trimmedPath.isNotEmpty) 'path': trimmedPath,
      if (trimmedProj != null && trimmedProj.isNotEmpty)
        'projectId': trimmedProj,
      if (trimmedTitle != null && trimmedTitle.isNotEmpty)
        'title': trimmedTitle,
      if (mode != null && mode.isNotEmpty) 'mode': mode,
      if (trimmedBranch != null && trimmedBranch.isNotEmpty)
        'branchName': trimmedBranch,
      if (trimmedBase != null && trimmedBase.isNotEmpty)
        'baseBranch': trimmedBase,
    });
    final rawWs = resp.result?['workspace'];
    if (rawWs is! Map<Object?, Object?>) {
      throw KiteonClientException('Daemon response missing workspace');
    }
    return WorkspaceDescriptor.fromJson(
        rawWs.map((k, v) => MapEntry(k.toString(), v)));
  }

  Future<WorkspaceDescriptor> renameWorkspace({
    required String workspaceId,
    required String title,
  }) async {
    final resp = await _request({
      'type': 'rename_workspace',
      'workspaceId': workspaceId.trim(),
      'title': title.trim(),
    });
    final rawWs = resp.result?['workspace'];
    if (rawWs is! Map<Object?, Object?>) {
      throw KiteonClientException('Daemon response missing renamed workspace');
    }
    return WorkspaceDescriptor.fromJson(
        rawWs.map((k, v) => MapEntry(k.toString(), v)));
  }

  Future<void> archiveWorkspace(String workspaceId) async {
    await _request({
      'type': 'archive_workspace',
      'workspaceId': workspaceId.trim(),
    });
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
    return ThreadSummary.fromJson(
        rawThread.map((k, v) => MapEntry(k.toString(), v)));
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
      if (trimmedModel != null && trimmedModel.isNotEmpty)
        'modelId': trimmedModel,
      'includeHandoffContext': includeHandoffContext,
      if (trimmedNote != null && trimmedNote.isNotEmpty)
        'handoffNote': trimmedNote,
    });
    final result = resp.result;
    if (result == null) {
      throw KiteonClientException(
          'Daemon response missing switch_engine result');
    }
    return EngineSwitchResult.fromJson(result);
  }

  /// Subscribes to [threadId] serialized per thread so concurrent calls cannot steal each other's
  /// `sync_batch`, and fails immediately on `disconnect()`/`dispose()` with zero unhandled errors.
  Future<SyncBatch> subscribeThread(String threadId,
          {int afterSeq = 0, String? syncEpoch}) =>
      _subscribeThreadQueued(
        threadId,
        afterSeq: afterSeq,
        syncEpoch: syncEpoch,
      );

  Future<SyncBatch> _subscribeThreadQueued(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) {
    final enqueuedToken = _unsubscribeTokens[threadId] ?? 0;
    final prev = _subscribeQueues[threadId];
    final resultCompleter = Completer<SyncBatch>();
    Future<void> run() async {
      if (_disposed || _phase == _HandshakePhase.closed) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.completeError(
            KiteonClientException('Client is not connected',
                code: 'DISCONNECTED'),
          );
        }
        return;
      }
      if ((_unsubscribeTokens[threadId] ?? 0) != enqueuedToken ||
          (expectedGen != null && expectedGen != _connectGen) ||
          (pipelinedEnc == null && _phase != _HandshakePhase.established)) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.completeError(
            KiteonClientException('Subscription was cancelled',
                code: 'HISTORY_CANCELLED'),
          );
        }
        return;
      }
      _unsubscribingThreads.remove(threadId);
      try {
        final batch = await _subscribeThreadOnce(
          threadId,
          afterSeq: afterSeq,
          syncEpoch: syncEpoch,
          expectedGen: expectedGen,
          expectedWs: expectedWs,
          pipelinedEnc: pipelinedEnc,
        );
        if (!resultCompleter.isCompleted) resultCompleter.complete(batch);
      } catch (err, st) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.completeError(err, st);
        }
      }
    }

    final next = prev == null ? run() : prev.then((_) => run());
    late final Future<void> tail;
    tail = next.whenComplete(() {
      if (identical(_subscribeQueues[threadId], tail)) {
        _subscribeQueues.remove(threadId);
      }
    });
    _subscribeQueues[threadId] = tail;
    return resultCompleter.future;
  }

  Future<SyncBatch> _subscribeThreadOnce(
    String threadId, {
    required int afterSeq,
    String? syncEpoch,
    int? expectedGen,
    WebSocketChannel? expectedWs,
    EncryptedChannel? pipelinedEnc,
  }) async {
    final batchCompleter = Completer<SyncBatch>();
    // Pre-attach an error absorber so failing before `await batchCompleter.future` never leaks unhandled errors
    unawaited(batchCompleter.future.then<void>((_) {}, onError: (Object _) {}));
    _pendingSyncWaiters[batchCompleter] = threadId;

    final trimmedEpoch = syncEpoch?.trim();
    var succeeded = false;
    try {
      await _request(
        {
          'type': 'subscribe_thread',
          'threadId': threadId,
          'afterSeq': afterSeq,
          if (trimmedEpoch != null && trimmedEpoch.isNotEmpty)
            'syncEpoch': trimmedEpoch,
        },
        expectedGen: expectedGen,
        expectedWs: expectedWs,
        pipelinedEnc: pipelinedEnc,
      );
      final batch = await batchCompleter.future.timeout(
        options.requestTimeout,
        onTimeout: () => throw KiteonClientException(
            'Timed out waiting for sync_batch',
            code: 'TIMEOUT'),
      );
      succeeded = true;
      return batch;
    } finally {
      if (!succeeded) _cancelSyncRecovery(threadId);
      _pendingSyncWaiters.remove(batchCompleter);
    }
  }

  Future<ThreadHistoryPage> getThreadHistory(
    String threadId,
    String cursor, {
    String? syncEpoch,
  }) async {
    final trimmedEpoch = syncEpoch?.trim();
    final resp = await _request({
      'type': 'get_thread_history',
      'threadId': threadId,
      'cursor': cursor,
      if (trimmedEpoch != null && trimmedEpoch.isNotEmpty)
        'syncEpoch': trimmedEpoch,
    });
    final result = resp.result;
    if (result == null) {
      throw KiteonClientException('Daemon response missing history page',
          code: 'INVALID_HISTORY_PAGE');
    }
    return ThreadHistoryPage.fromJson(result);
  }

  Future<SyncBatch> _recoverCompleteHistory(
      SyncBatch tail, int generation, int recoveryToken) async {
    var cursor = tail.historyCursor;
    if (cursor == null || cursor.isEmpty) {
      throw KiteonClientException(
        'Daemon omitted the older-history cursor',
        code: 'HISTORY_CURSOR_UNAVAILABLE',
      );
    }
    const maxRecoveredEventBytes = 64 * 1024 * 1024;
    var recoveredEventBytes = 0;
    final eventsBySeq = <int, EventRecord>{};

    int estimatePayloadBytes(Object? value) {
      if (value == null) return 4;
      if (value is String) return value.length * 2 + 2;
      if (value is num || value is bool) return 8;
      if (value is List) {
        var total = 2;
        for (final item in value) {
          total += estimatePayloadBytes(item) + 1;
        }
        return total;
      }
      if (value is Map) {
        var total = 2;
        for (final entry in value.entries) {
          total += entry.key.toString().length + 4 + estimatePayloadBytes(entry.value);
        }
        return total;
      }
      return 16;
    }

    void collect(Iterable<EventRecord> events) {
      for (final event in events) {
        if (event.threadId != tail.threadId || event.seq <= 0) {
          throw KiteonClientException('History page contains an invalid event',
              code: 'INVALID_HISTORY_PAGE');
        }
        final previous = eventsBySeq[event.seq];
        if (previous == null) {
          recoveredEventBytes += estimatePayloadBytes(event.payload) + 2048;
          if (recoveredEventBytes > maxRecoveredEventBytes) {
            throw KiteonClientException(
              'History exceeds the 64 MiB mobile recovery budget',
              code: 'HISTORY_TOO_LARGE',
            );
          }
          eventsBySeq[event.seq] = event;
          continue;
        }
        final duplicateMatches = previous.ts == event.ts &&
            previous.threadId == event.threadId &&
            previous.segmentId == event.segmentId &&
            previous.kind == event.kind &&
            jsonEncode(previous.payload) == jsonEncode(event.payload);
        if (!duplicateMatches) {
          throw KiteonClientException(
            'Conflicting events returned for seq ${event.seq}',
            code: 'INVALID_HISTORY_PAGE',
          );
        }
      }
    }

    collect(tail.events);
    for (var pageCount = 0; pageCount < 10000; pageCount += 1) {
      if (!_isSyncRecoveryCurrent(tail.threadId, generation, recoveryToken)) {
        throw KiteonClientException('History recovery was cancelled',
            code: 'HISTORY_CANCELLED');
      }
      final requestCursor = cursor;
      if (requestCursor == null || requestCursor.isEmpty) {
        throw KiteonClientException('History cursor is empty',
            code: 'HISTORY_CURSOR_STALLED');
      }
      final page = await getThreadHistory(tail.threadId, requestCursor,
          syncEpoch: tail.syncEpoch);
      if (!_isSyncRecoveryCurrent(tail.threadId, generation, recoveryToken)) {
        throw KiteonClientException('History recovery was cancelled',
            code: 'HISTORY_CANCELLED');
      }
      if (page.threadId != tail.threadId ||
          (page.syncEpoch != null &&
              tail.syncEpoch != null &&
              page.syncEpoch != tail.syncEpoch)) {
        throw KiteonClientException('History page epoch changed',
            code: 'SYNC_EPOCH_CHANGED');
      }
      collect(page.events);
      if (!page.hasOlder) {
        final events = eventsBySeq.values.toList(growable: false)
          ..sort((a, b) => a.seq.compareTo(b.seq));
        return tail.withRecoveredHistory(events);
      }
      final nextCursor = page.nextCursor;
      if (nextCursor == null || nextCursor.isEmpty || nextCursor == cursor) {
        throw KiteonClientException('History cursor did not advance',
            code: 'HISTORY_CURSOR_STALLED');
      }
      cursor = nextCursor;
    }
    throw KiteonClientException('History exceeded 10000 pages',
        code: 'HISTORY_PAGE_LIMIT');
  }

  Future<void> unsubscribeThread(String threadId) async {
    final token = (_unsubscribeTokens[threadId] ?? 0) + 1;
    _unsubscribeTokens[threadId] = token;
    _unsubscribingThreads.add(threadId);
    _bufferedBootstrapPushEvents.removeWhere((item) =>
        (item.kind == 'event' &&
            (item.value as EventRecord).threadId == threadId) ||
        (item.kind == 'sync_batch' &&
            (item.value as SyncBatch).threadId == threadId));
    if (_syncRecoveryInProgress.contains(threadId) ||
        _pendingSyncWaiters.values.contains(threadId)) {
      _cancelSyncRecovery(threadId);
    }
    final prev = _subscribeQueues[threadId];
    final rpcFuture =
        _request({'type': 'unsubscribe_thread', 'threadId': threadId});
    final queueStep = Future.wait<void>([
      if (prev != null) prev.catchError((Object _) {}),
      rpcFuture.then<void>((_) {}, onError: (Object _) {}),
    ]);
    late final Future<void> tail;
    tail = queueStep.whenComplete(() {
      if (_unsubscribeTokens[threadId] == token) {
        _unsubscribingThreads.remove(threadId);
      }
      if (identical(_subscribeQueues[threadId], tail)) {
        _subscribeQueues.remove(threadId);
      }
    });
    _subscribeQueues[threadId] = tail;
    await rpcFuture;
  }

  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery, // 'auto' | 'queue' | 'steer'
  }) async {
    await _request({
      'type': 'send_prompt',
      'threadId': threadId,
      'text': text,
      if (attachments.isNotEmpty)
        'attachments':
            attachments.map((a) => a.toJson()).toList(growable: false),
      if (clientMessageId != null) 'clientMessageId': clientMessageId,
      if (delivery != null && delivery.isNotEmpty) 'delivery': delivery,
    });
  }

  Future<ServerQueueSnapshot?> queueAction({
    required String threadId,
    required String action, // 'send_now' | 'delete' | 'edit' | 'move' | 'resume'
    String? messageId,
    String? text,
    bool includeBeforeMessageId = false,
    String? beforeMessageId,
    String? afterMessageId,
  }) async {
    assert(
      includeBeforeMessageId || beforeMessageId == null,
      'Pass includeBeforeMessageId: true when specifying beforeMessageId',
    );
    final resp = await _request({
      'type': 'queue_action',
      'threadId': threadId,
      'action': action,
      if (messageId != null) 'messageId': messageId,
      if (text != null) 'text': text,
      if (includeBeforeMessageId) 'beforeMessageId': beforeMessageId,
      if (afterMessageId != null) 'afterMessageId': afterMessageId,
    });
    return ServerQueueSnapshot.tryFromJson(resp.result?['serverQueue']);
  }

  Future<void> skipAsyncQuestion({
    required String threadId,
    required String itemId,
  }) async {
    await _request({
      'type': 'skip_async_question',
      'threadId': threadId,
      'itemId': itemId,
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
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
  }) async {
    await _request({
      'type': 'reply_permission',
      'threadId': threadId,
      'requestId': requestId,
      'outcome': outcome,
      if (optionId != null && optionId.isNotEmpty) 'optionId': optionId,
      if (answers != null && answers.isNotEmpty) 'answers': answers,
      if (updatedInput != null && updatedInput.isNotEmpty)
        'updatedInput': updatedInput,
      if (message != null && message.trim().isNotEmpty)
        'message': message.trim(),
    });
  }

  Future<SessionConfigSnapshot> setMode(String threadId, String modeId) async {
    final resp = await _request(
        {'type': 'set_mode', 'threadId': threadId, 'modeId': modeId});
    final raw = resp.result?['config'];
    if (raw is Map<Object?, Object?>) {
      return SessionConfigSnapshot.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    return const SessionConfigSnapshot();
  }

  Future<SessionConfigSnapshot> setConfigOption(
      String threadId, String configId, String value) async {
    final resp = await _request({
      'type': 'set_config_option',
      'threadId': threadId,
      'configId': configId,
      'value': value,
    });
    final raw = resp.result?['config'];
    if (raw is Map<Object?, Object?>) {
      return SessionConfigSnapshot.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)));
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
      return UsageReportSnapshot.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    return UsageReportSnapshot(
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
      source: 'acp',
    );
  }

  Future<BackendCapabilitiesSnapshot?> getCapabilities() async {
    try {
      final resp = await _request({'type': 'get_capabilities'});
      final raw = resp.result?['capabilities'];
      if (raw is Map<Object?, Object?>) {
        return BackendCapabilitiesSnapshot.fromJson(
            raw.map((k, v) => MapEntry(k.toString(), v)));
      }
      return null;
    } on KiteonClientException catch (e) {
      // Backward compatibility with older v1 daemons that predate get_capabilities
      if (e.code == 'INVALID_MESSAGE') {
        return null;
      }
      rethrow;
    }
  }

  Future<WorkspaceChangesSnapshot> getWorkspaceChanges({
    String? workspaceId,
    String? threadId,
    bool? includeBranchCompare,
    String? baseRef,
  }) async {
    try {
      final resp = await _request({
        'type': 'get_workspace_changes',
        if (workspaceId != null && workspaceId.isNotEmpty)
          'workspaceId': workspaceId,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
        if (includeBranchCompare != null)
          'includeBranchCompare': includeBranchCompare,
        if (baseRef != null && baseRef.isNotEmpty) 'baseRef': baseRef,
      });
      final raw = resp.result;
      if (raw != null) {
        return WorkspaceChangesSnapshot.fromJson(
            raw.map((k, v) => MapEntry(k.toString(), v)));
      }
      return const WorkspaceChangesSnapshot(supported: false);
    } on KiteonClientException catch (e) {
      if (e.code == 'UNSUPPORTED_BY_BACKEND' ||
          e.code == 'UNSUPPORTED_IN_BRIDGE') {
        return const WorkspaceChangesSnapshot(supported: false);
      }
      rethrow;
    }
  }

  Future<WorkspaceFileDiffResult> getWorkspaceFileDiff({
    required String path,
    String? workspaceId,
    String? threadId,
    String? area,
    bool? staged,
    String? oldPath,
    String? baseRef,
  }) async {
    final resp = await _request({
      'type': 'get_workspace_file_diff',
      if (workspaceId != null && workspaceId.isNotEmpty)
        'workspaceId': workspaceId,
      if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      'path': path,
      if (area != null && area.isNotEmpty) 'area': area,
      if (staged != null) 'staged': staged,
      if (oldPath != null && oldPath.isNotEmpty) 'oldPath': oldPath,
      if (baseRef != null && baseRef.isNotEmpty) 'baseRef': baseRef,
    });
    final raw = resp.result;
    if (raw != null) {
      return WorkspaceFileDiffResult.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)));
    }
    throw const FormatException('Empty get_workspace_file_diff response');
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
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    _keepaliveInFlight = false;
    _lastInboundAt = null;
    final pendingConnect = _connectCompleter;
    _connectCompleter = null;

    _phase = _HandshakePhase.closed;
    final oldEnc = _encChannel;
    _encChannel = null;
    oldEnc?.dispose();
    _ws = null;
    _bootstrapHandles = null;
    _holdingBootstrapPushEvents = false;
    _bufferedBootstrapPushEvents.clear();
    _unsubscribingThreads.clear();
    _unsubscribeTokens.clear();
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
    for (final c in _pendingSyncWaiters.keys) {
      if (!c.isCompleted) c.completeError(err);
    }
    _pendingSyncWaiters.clear();
    _syncRecoveryPipelines.clear();
    _syncRecoveryInProgress.clear();
    _deferredEventsDuringRecovery.clear();
    _latestThreadsDuringRecovery.clear();
    _deletedThreadsDuringRecovery.clear();
    _syncRecoveryTokens.clear();

    _setState(errorState
        ? KiteonConnectionState.error
        : KiteonConnectionState.disconnected);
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
    await _workspacesUpdatedController.close();
    await _workItemsUpdatedController.close();
    await _stateController.close();
  }
}
