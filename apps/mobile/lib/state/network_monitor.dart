import 'dart:async';

import 'package:flutter/services.dart';

enum NetworkChangeEvent {
  /// Active network changed (e.g. Wi-Fi <-> cellular switch or restored).
  changed,

  /// Active network was lost.
  lost,
}

/// Active OS network transport category used for smart LAN/Relay racing
/// (e.g. skipping the LAN head-start wait when clearly on cellular 4G/5G).
enum NetworkTransportType {
  unknown,
  wifi,
  cellular,
  ethernet,
  vpn,
  other,
}

NetworkTransportType parseNetworkTransportType(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'wifi':
      return NetworkTransportType.wifi;
    case 'cellular':
      return NetworkTransportType.cellular;
    case 'ethernet':
      return NetworkTransportType.ethernet;
    case 'vpn':
      return NetworkTransportType.vpn;
    case 'other':
      return NetworkTransportType.other;
    default:
      return NetworkTransportType.unknown;
  }
}

/// Platform-agnostic stream of OS network connectivity transitions so mobile
/// reconnects / re-races promptly when switching between Wi-Fi and cellular
/// without relying on third-party plugins or aggressive polling.
abstract class NetworkMonitor {
  Stream<NetworkChangeEvent> get changes;

  /// Latest known active OS network transport type (best-effort; `unknown` if unavailable).
  NetworkTransportType get currentTransport => NetworkTransportType.unknown;

  /// Queries the active transport type if not yet seeded by the event stream.
  Future<NetworkTransportType> queryCurrentTransport() async =>
      currentTransport;
}

class PlatformNetworkMonitor implements NetworkMonitor {
  PlatformNetworkMonitor({
    EventChannel? channel,
    MethodChannel? stateChannel,
  })  : _channel = channel ?? const EventChannel('dev.kiteon/network'),
        _stateChannel =
            stateChannel ?? const MethodChannel('dev.kiteon/network_state');

  final EventChannel _channel;
  final MethodChannel _stateChannel;
  StreamController<NetworkChangeEvent>? _controller;
  StreamSubscription<dynamic>? _channelSub;
  NetworkTransportType _currentTransport = NetworkTransportType.unknown;
  bool _streamConfirmedLive = false;
  int _eventSeq = 0;

  @override
  NetworkTransportType get currentTransport => _currentTransport;

  @override
  Future<NetworkTransportType> queryCurrentTransport() async {
    // Only trust cached transport once the native EventChannel stream has
    // confirmed live callback registration via init:/transport:/changed/lost.
    if (_streamConfirmedLive &&
        _currentTransport != NetworkTransportType.unknown) {
      return _currentTransport;
    }
    final startSeq = _eventSeq;
    try {
      final raw = await _stateChannel.invokeMethod<String>('getTransport');
      final parsed = parseNetworkTransportType(raw);
      // Guard against stale MethodChannel responses clobbering newer EventChannel
      // transitions (e.g. a "lost" or "changed" event arriving while awaiting).
      if (_eventSeq != startSeq) {
        return _currentTransport;
      }
      if (_streamConfirmedLive && parsed != NetworkTransportType.unknown) {
        _currentTransport = parsed;
      }
      return parsed;
    } catch (_) {
      return _currentTransport;
    }
  }

  @override
  Stream<NetworkChangeEvent> get changes {
    final existing = _controller;
    if (existing != null && !existing.isClosed) {
      return existing.stream;
    }
    final ctrl = StreamController<NetworkChangeEvent>.broadcast(
      onListen: _startChannel,
      onCancel: _stopChannel,
    );
    _controller = ctrl;
    return ctrl.stream;
  }

  void _startChannel() {
    if (_channelSub != null) return;
    _eventSeq += 1;
    _streamConfirmedLive = false;
    try {
      _channelSub = _channel.receiveBroadcastStream().listen(
        (dynamic raw) {
          final ctrl = _controller;
          if (ctrl == null || ctrl.isClosed || raw is! String) return;
          if (raw.startsWith('init:')) {
            _eventSeq += 1;
            _streamConfirmedLive = true;
            _currentTransport = parseNetworkTransportType(raw.substring(5));
            return;
          }
          if (raw.startsWith('transport:')) {
            _eventSeq += 1;
            _streamConfirmedLive = true;
            _currentTransport = parseNetworkTransportType(raw.substring(10));
            return;
          }
          if (raw.startsWith('changed')) {
            _eventSeq += 1;
            _streamConfirmedLive = true;
            if (raw.startsWith('changed:')) {
              _currentTransport = parseNetworkTransportType(raw.substring(8));
            }
            ctrl.add(NetworkChangeEvent.changed);
          } else if (raw == 'lost') {
            _eventSeq += 1;
            _streamConfirmedLive = true;
            _currentTransport = NetworkTransportType.unknown;
            ctrl.add(NetworkChangeEvent.lost);
          }
        },
        onError: (Object _) {
          _eventSeq += 1;
          _streamConfirmedLive = false;
          _currentTransport = NetworkTransportType.unknown;
          _channelSub = null;
          // MissingPluginException on desktop/test hosts is non-fatal.
        },
        onDone: () {
          _eventSeq += 1;
          _streamConfirmedLive = false;
          _currentTransport = NetworkTransportType.unknown;
          _channelSub = null;
        },
      );
    } catch (_) {
      // Unsupported platform or test environment without native channel.
    }
  }

  void _stopChannel() {
    _eventSeq += 1;
    _streamConfirmedLive = false;
    _currentTransport = NetworkTransportType.unknown;
    final sub = _channelSub;
    _channelSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
  }
}

class InMemoryNetworkMonitor implements NetworkMonitor {
  InMemoryNetworkMonitor({
    NetworkTransportType initialTransport = NetworkTransportType.unknown,
  }) : _currentTransport = initialTransport;

  final StreamController<NetworkChangeEvent> _controller =
      StreamController<NetworkChangeEvent>.broadcast();
  NetworkTransportType _currentTransport;

  @override
  NetworkTransportType get currentTransport => _currentTransport;

  set currentTransport(NetworkTransportType value) {
    _currentTransport = value;
  }

  @override
  Future<NetworkTransportType> queryCurrentTransport() async =>
      _currentTransport;

  @override
  Stream<NetworkChangeEvent> get changes => _controller.stream;

  void emit(
    NetworkChangeEvent event, {
    NetworkTransportType? transport,
  }) {
    if (transport != null) {
      _currentTransport = transport;
    } else if (event == NetworkChangeEvent.lost) {
      _currentTransport = NetworkTransportType.unknown;
    }
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }

  Future<void> dispose() => _controller.close();
}
