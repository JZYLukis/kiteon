import 'dart:async';

import 'package:flutter/services.dart';

enum NetworkChangeEvent {
  /// Active network changed (e.g. Wi-Fi <-> cellular switch or restored).
  changed,

  /// Active network was lost.
  lost,
}

/// Platform-agnostic stream of OS network connectivity transitions so mobile
/// reconnects / re-races promptly when switching between Wi-Fi and cellular
/// without relying on third-party plugins or aggressive polling.
abstract class NetworkMonitor {
  Stream<NetworkChangeEvent> get changes;
}

class PlatformNetworkMonitor implements NetworkMonitor {
  PlatformNetworkMonitor({EventChannel? channel})
      : _channel = channel ?? const EventChannel('dev.kiteon/network');

  final EventChannel _channel;
  StreamController<NetworkChangeEvent>? _controller;
  StreamSubscription<dynamic>? _channelSub;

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
    try {
      _channelSub = _channel.receiveBroadcastStream().listen(
        (dynamic raw) {
          final ctrl = _controller;
          if (ctrl == null || ctrl.isClosed || raw is! String) return;
          if (raw.startsWith('changed')) {
            ctrl.add(NetworkChangeEvent.changed);
          } else if (raw == 'lost') {
            ctrl.add(NetworkChangeEvent.lost);
          }
        },
        onError: (Object _) {
          // MissingPluginException on desktop/test hosts is non-fatal.
        },
      );
    } catch (_) {
      // Unsupported platform or test environment without native channel.
    }
  }

  void _stopChannel() {
    final sub = _channelSub;
    _channelSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
  }
}

class InMemoryNetworkMonitor implements NetworkMonitor {
  final StreamController<NetworkChangeEvent> _controller =
      StreamController<NetworkChangeEvent>.broadcast();

  @override
  Stream<NetworkChangeEvent> get changes => _controller.stream;

  void emit(NetworkChangeEvent event) {
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }

  Future<void> dispose() => _controller.close();
}
