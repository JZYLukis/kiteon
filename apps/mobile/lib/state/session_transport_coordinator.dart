import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import 'host_store.dart';
import 'network_monitor.dart';
import 'session_types.dart';

/// Coordinates LAN vs Blind Relay Happy-Eyeballs transport racing, OS network
/// change probing/failover, and bounded auto-reconnect backoff.
class SessionTransportCoordinator {
  SessionTransportCoordinator({
    required SessionRuntimeHost host,
    required KiteonClientFactory clientFactory,
    NetworkMonitor? networkMonitor,
    required Duration lanHeadStart,
    required Duration networkProbeTimeout,
    required List<Duration> autoReconnectDelays,
  })  : _host = host,
        _clientFactory = clientFactory,
        _networkMonitor = networkMonitor,
        _lanHeadStart = lanHeadStart,
        _networkProbeTimeout = networkProbeTimeout,
        _autoReconnectDelays = autoReconnectDelays;

  final SessionRuntimeHost _host;
  final KiteonClientFactory _clientFactory;
  final NetworkMonitor? _networkMonitor;
  final Duration _lanHeadStart;
  final Duration _networkProbeTimeout;
  final List<Duration> _autoReconnectDelays;

  final Map<String, ActiveTransportKind> _lastWinningTransportByHost = {};
  NetworkTransportType _lastKnownNetworkTransport =
      NetworkTransportType.unknown;
  bool _hasPendingNetworkChange = false;
  NetworkTransportType? _pendingNetworkChangeTransport;
  Timer? _autoReconnectTimer;
  VoidCallback? _cancelActiveRace;
  int _autoReconnectAttempt = 0;
  bool _probingNetwork = false;

  bool get isAutoReconnecting => _autoReconnectTimer?.isActive ?? false;
  int get autoReconnectAttempt => _autoReconnectAttempt;
  int get maxAutoReconnectAttempts => _autoReconnectDelays.length;
  bool get hasPendingNetworkChange => _hasPendingNetworkChange;

  void resetAutoReconnectAttempt() {
    _autoReconnectAttempt = 0;
  }

  void recordWinningTransport(
    String daemonIdentityPub,
    ActiveTransportKind transport,
  ) {
    _lastWinningTransportByHost[daemonIdentityPub] = transport;
  }

  void clearWinningTransportForHost(String daemonIdentityPub) {
    _lastWinningTransportByHost.remove(daemonIdentityPub);
  }

  void clearPendingNetworkChange() {
    _hasPendingNetworkChange = false;
    _pendingNetworkChangeTransport = null;
  }

  void resetProbingFlag() {
    _probingNetwork = false;
  }

  void abortActiveRace() {
    final cancel = _cancelActiveRace;
    _cancelActiveRace = null;
    cancel?.call();
  }

  void cancelAutoReconnect({bool resetAttempts = true}) {
    final hadTimer = _autoReconnectTimer != null;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    if (resetAttempts) {
      _autoReconnectAttempt = 0;
    }
    if (hadTimer) {
      _host.safeNotify();
    }
  }

  void scheduleAutoReconnectIfEligible() {
    if (_host.isDisposed ||
        !_host.isForegrounded ||
        !_host.allowAutoReconnect ||
        _host.isDemoMode ||
        _host.isBusy ||
        _host.isConnected ||
        _host.activeHost == null ||
        _autoReconnectDelays.isEmpty) {
      return;
    }
    if (_autoReconnectTimer?.isActive ?? false) return;
    if (_autoReconnectAttempt >= _autoReconnectDelays.length) {
      _host.allowAutoReconnect = false;
      return;
    }
    final delay = _autoReconnectDelays[_autoReconnectAttempt];
    _autoReconnectAttempt += 1;
    final epoch = _host.connectEpoch;
    _autoReconnectTimer = Timer(delay, () {
      _autoReconnectTimer = null;
      if (_host.isDisposed ||
          !_host.isForegrounded ||
          !_host.allowAutoReconnect ||
          _host.isDemoMode ||
          _host.isBusy ||
          _host.isConnected ||
          epoch != _host.connectEpoch ||
          _host.activeHost == null) {
        return;
      }
      unawaited(_host.runAutoReconnect());
    });
    _host.safeNotify();
  }

  /// Records the current OS transport when entering background so a silent
  /// Doze-mode switch can still be detected on resume.
  void recordKnownNetworkTransport(NetworkTransportType? transport) {
    final resolved =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    if (resolved != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolved;
    }
  }

  /// Refreshes cached OS transport state when resuming from background so a
  /// background cellular -> Wi-Fi (or Wi-Fi A -> Wi-Fi B) transition clears
  /// stale Relay preference before reconnecting. Returns `true` when the
  /// transport visibly changed from a previously known transport.
  bool syncNetworkTransportOnResume(
    NetworkTransportType? transport, {
    bool networkChangedWhileBackgrounded = false,
  }) {
    final resolved =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    final prevKnown = _lastKnownNetworkTransport;
    final transportChanged = resolved != NetworkTransportType.unknown &&
        prevKnown != NetworkTransportType.unknown &&
        resolved != prevKnown;
    if ((networkChangedWhileBackgrounded || transportChanged) &&
        (resolved == NetworkTransportType.wifi ||
            resolved == NetworkTransportType.ethernet)) {
      _lastWinningTransportByHost.clear();
    }
    if (resolved != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolved;
    }
    return transportChanged;
  }

  void flushPendingNetworkChange() {
    if (_host.isDisposed ||
        !_hasPendingNetworkChange ||
        _host.isBusy ||
        !_host.isForegrounded) {
      return;
    }
    final pendingTransport = _pendingNetworkChangeTransport;
    _hasPendingNetworkChange = false;
    _pendingNetworkChangeTransport = null;
    final liveTransport = _networkMonitor?.currentTransport;
    final effectiveTransport =
        (liveTransport != null && liveTransport != NetworkTransportType.unknown)
            ? liveTransport
            : pendingTransport;
    unawaited(handleNetworkChanged(transport: effectiveTransport));
  }

  /// Handles an OS network connectivity transition (e.g. Wi-Fi <-> cellular)
  /// while foregrounded:
  /// - If currently disconnected and eligible to reconnect, cancels any backoff
  ///   sleep and immediately re-races LAN/Relay.
  /// - If currently racing a connect attempt (`_cancelActiveRace != null`),
  ///   aborts the stale-interface race and re-races immediately on the new network.
  /// - If currently connected on a private LAN URL and the OS explicitly switched
  ///   to cellular with a Relay configured, fails over to Relay immediately without
  ///   waiting out a dead-socket ping timeout.
  /// - Otherwise runs a short non-disruptive `ping()` probe; if the existing socket
  ///   is dead/stalled after the network change, triggers immediate re-racing.
  Future<void> handleNetworkChanged({NetworkTransportType? transport}) async {
    final resolvedTransport =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    if (resolvedTransport != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolvedTransport;
      if (resolvedTransport == NetworkTransportType.wifi ||
          resolvedTransport == NetworkTransportType.ethernet) {
        // Returning to Wi-Fi/Ethernet gives LAN a fresh head start.
        _lastWinningTransportByHost.clear();
      }
    }

    final activeHost = _host.activeHost;
    if (_host.isDisposed ||
        !_host.isForegrounded ||
        _host.isDemoMode ||
        activeHost == null) {
      return;
    }
    if (_host.explicitlyDisconnected || _host.haltedByAuthError) return;

    // Invalidate pooled HTTP/TLS sockets tied to the previous OS network interface.
    KiteonClient.resetSharedHttpClient();

    if (_host.isBusy) {
      final activeParams = _host.inFlightConnectParams;
      final isPairingOrOverride = activeParams != null &&
          (activeParams.pairingToken != null ||
              activeParams.daemonIdentityPub != activeHost.daemonIdentityPub ||
              activeParams.url.trim() != activeHost.url.trim() ||
              (activeParams.relayUrl?.trim() ?? '') !=
                  (activeHost.relayUrl?.trim() ?? ''));
      if (_cancelActiveRace != null && !isPairingOrOverride) {
        // Abort an in-flight connect race stuck on the previous interface and re-race immediately.
        _hasPendingNetworkChange = false;
        _pendingNetworkChangeTransport = null;
        unawaited(_host.reconnectAndSync());
      } else {
        _hasPendingNetworkChange = true;
        _pendingNetworkChangeTransport = resolvedTransport;
      }
      return;
    }

    final client = _host.client;
    if (!_host.isConnected || client == null || !client.isConnected) {
      if (_host.canResumeReconnect) {
        cancelAutoReconnect(resetAttempts: true);
        await _host.reconnectAndSync();
      }
      return;
    }

    final activeRelay = activeHost.relayUrl?.trim();
    final hasDistinctRelay = activeRelay != null &&
        activeRelay.isNotEmpty &&
        activeRelay != activeHost.url.trim();
    if (_host.activeTransport == ActiveTransportKind.lan &&
        hasDistinctRelay &&
        resolvedTransport == NetworkTransportType.cellular &&
        isPrivateLanHostUrl(activeHost.url)) {
      unawaited(_host.reconnectAndSync());
      return;
    }

    if (_probingNetwork) return;
    _probingNetwork = true;
    final epoch = _host.connectEpoch;
    final probeStartedAt = DateTime.now();
    try {
      await client.ping().timeout(_networkProbeTimeout);
    } catch (_) {
      if (_host.isDisposed ||
          !_host.isForegrounded ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      // If fresh frames arrived on this WebSocket AFTER the probe started (e.g.
      // pong queued behind a large decrypting sync_batch), keep the live socket.
      final lastIn = client.lastInboundAt;
      if (lastIn != null && lastIn.isAfter(probeStartedAt)) {
        return;
      }
      if (!_host.explicitlyDisconnected &&
          !_host.haltedByAuthError &&
          _host.activeHost != null) {
        unawaited(_host.reconnectAndSync());
      }
    } finally {
      if (epoch == _host.connectEpoch && identical(_host.client, client)) {
        _probingNetwork = false;
      }
    }
  }

  Future<SessionConnectRaceResult> connectWithRacing({
    required DeviceIdentityRecord identity,
    required String lanUrl,
    required String? relayUrl,
    required String daemonIdentityPub,
    required String? pairingToken,
    required int epoch,
    KiteonBootstrapOptions? bootstrap,
  }) async {
    final cleanLan = lanUrl.trim();
    final cleanRelay = relayUrl?.trim();
    final hasDistinctRelay =
        cleanRelay != null && cleanRelay.isNotEmpty && cleanRelay != cleanLan;

    var currentNet =
        _networkMonitor?.currentTransport ?? _lastKnownNetworkTransport;
    if (hasDistinctRelay &&
        currentNet == NetworkTransportType.unknown &&
        _networkMonitor != null) {
      currentNet = await _networkMonitor.queryCurrentTransport();
    }
    if (currentNet != NetworkTransportType.unknown) {
      if (currentNet != _lastKnownNetworkTransport &&
          (currentNet == NetworkTransportType.wifi ||
              currentNet == NetworkTransportType.ethernet)) {
        _lastWinningTransportByHost.clear();
      }
      _lastKnownNetworkTransport = currentNet;
    }
    if (_host.isDisposed || epoch != _host.connectEpoch) {
      throw KiteonClientException('Connection cancelled', code: 'DISCONNECTED');
    }

    // On cellular networks with a private RFC1918/local LAN address, start Relay
    // directly at t=0 without wasting time or X25519 keygen on unreachable LAN
    // (falling back to LAN only if Relay fails with a non-offline transport error).
    final cellularRelayFirst = hasDistinctRelay &&
        currentNet == NetworkTransportType.cellular &&
        isPrivateLanHostUrl(cleanLan);
    // If Relay won on the current network recently, start both LAN and Relay
    // simultaneously at t=0 so foreign Wi-Fi never pays the head-start delay twice.
    final effectiveHeadStart =
        (_lastWinningTransportByHost[daemonIdentityPub] ==
                ActiveTransportKind.relay)
            ? Duration.zero
            : _lanHeadStart;

    KiteonClient createClient(String targetUrl) => _clientFactory(
          KiteonClientOptions(
            url: targetUrl,
            clientId: identity.clientId,
            clientLabel: 'Kiteon Mobile',
            clientIdentity: identity.keyPair,
            pinnedDaemonIdentityPub: daemonIdentityPub,
            pairingToken: pairingToken,
            // Paint the latest conversation tail immediately and load older
            // pages on demand instead of blocking first render on full history.
            autoRecoverHistory: false,
            bootstrap: bootstrap,
          ),
        );

    final completer = Completer<SessionConnectRaceResult>();
    final activeCandidates = <KiteonClient>[];
    Timer? headStartTimer;
    var remaining = hasDistinctRelay ? 2 : 1;
    var relayStarted = !hasDistinctRelay;
    var lanStarted = false;
    final errors = <({Object err, ActiveTransportKind transport})>[];

    void disposeOtherClients(KiteonClient? keep) {
      final snapshot = List<KiteonClient>.of(activeCandidates);
      activeCandidates.clear();
      for (final c in snapshot) {
        if (!identical(c, keep)) {
          unawaited(c.dispose().catchError((Object _) {}));
        }
      }
    }

    late void Function(String targetUrl, ActiveTransportKind transport)
        startCandidate;

    void handleCandidateError(Object err, ActiveTransportKind transport) {
      if (completer.isCompleted) return;
      errors.add((err: err, transport: transport));
      remaining -= 1;

      // Happy-Eyeballs fast-fail: if LAN fails immediately, start Relay right away
      // without waiting out the remainder of the LAN head-start window.
      if (transport == ActiveTransportKind.lan &&
          !relayStarted &&
          hasDistinctRelay &&
          !_host.isDisposed &&
          epoch == _host.connectEpoch) {
        headStartTimer?.cancel();
        headStartTimer = null;
        relayStarted = true;
        startCandidate(cleanRelay, ActiveTransportKind.relay);
        return;
      }
      // On cellular Relay-first: if Relay failed for a non-DAEMON_OFFLINE reason
      // (e.g. relay unreachable or pre-auth relay UNAUTHORIZED), still attempt LAN fallback.
      if (transport == ActiveTransportKind.relay &&
          !lanStarted &&
          !_host.isDisposed &&
          epoch == _host.connectEpoch) {
        final isDaemonOffline =
            err is KiteonClientException && err.code == 'DAEMON_OFFLINE';
        if (!isDaemonOffline &&
            !isNonRecoverableConnectError(err,
                transport: ActiveTransportKind.relay)) {
          lanStarted = true;
          startCandidate(cleanLan, ActiveTransportKind.lan);
          return;
        }
        remaining = 0;
      }
      if (remaining <= 0 && !completer.isCompleted) {
        headStartTimer?.cancel();
        headStartTimer = null;
        completer.completeError(selectBestRaceError(errors));
      }
    }

    startCandidate = (String targetUrl, ActiveTransportKind transport) {
      if (completer.isCompleted ||
          _host.isDisposed ||
          epoch != _host.connectEpoch) {
        return;
      }
      final KiteonClient candidate;
      try {
        candidate = createClient(targetUrl);
      } catch (err) {
        handleCandidateError(err, transport);
        return;
      }
      activeCandidates.add(candidate);

      Future<ServerReadyInfo> connectFuture;
      try {
        connectFuture = candidate.connect();
      } catch (err) {
        activeCandidates.remove(candidate);
        unawaited(candidate.dispose().catchError((Object _) {}));
        handleCandidateError(err, transport);
        return;
      }

      connectFuture.then((ready) {
        if (!completer.isCompleted &&
            !_host.isDisposed &&
            epoch == _host.connectEpoch) {
          headStartTimer?.cancel();
          headStartTimer = null;
          disposeOtherClients(candidate);
          completer.complete(
              (client: candidate, ready: ready, transport: transport));
        } else {
          unawaited(candidate.dispose().catchError((Object _) {}));
        }
      }, onError: (Object err) {
        activeCandidates.remove(candidate);
        unawaited(candidate.dispose().catchError((Object _) {}));
        handleCandidateError(err, transport);
      });
    };

    _cancelActiveRace = () {
      headStartTimer?.cancel();
      headStartTimer = null;
      disposeOtherClients(null);
      if (!completer.isCompleted) {
        completer.completeError(KiteonClientException('Connection cancelled',
            code: 'DISCONNECTED'));
      }
    };

    try {
      if (cellularRelayFirst) {
        relayStarted = true;
        startCandidate(cleanRelay, ActiveTransportKind.relay);
      } else {
        lanStarted = true;
        startCandidate(cleanLan, ActiveTransportKind.lan);
        if (hasDistinctRelay && !relayStarted && !completer.isCompleted) {
          if (effectiveHeadStart <= Duration.zero) {
            relayStarted = true;
            startCandidate(cleanRelay, ActiveTransportKind.relay);
          } else {
            headStartTimer = Timer(effectiveHeadStart, () {
              headStartTimer = null;
              if (!relayStarted &&
                  !completer.isCompleted &&
                  !_host.isDisposed &&
                  epoch == _host.connectEpoch) {
                relayStarted = true;
                startCandidate(cleanRelay, ActiveTransportKind.relay);
              }
            });
          }
        }
      }
      return await completer.future;
    } finally {
      headStartTimer?.cancel();
      headStartTimer = null;
      if (epoch == _host.connectEpoch) {
        _cancelActiveRace = null;
      }
    }
  }

  void dispose() {
    abortActiveRace();
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
  }
}
