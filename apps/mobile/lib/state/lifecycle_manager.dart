import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/app_lock.dart';
import '../notify/notification_service.dart';
import 'draft_store.dart';
import 'local_cache.dart';
import 'network_monitor.dart';
import 'session_controller.dart';

/// Coordinates mobile foreground/background lifecycle and OS network switches:
/// - On background (`paused` / `hidden`): flushes SWR cache and drafts, enables
///   background local notifications, records lock timestamp, and schedules a
///   grace-window disconnect (default 75s) to preserve battery without
///   discarding the user's open thread or scroll context.
/// - On foreground (`resumed`): cancels pending background disconnect, suppresses
///   local notifications, evaluates PIN re-lock grace, and automatically triggers
///   `reconnectAndSync()` if disconnected while backgrounded.
/// - On OS network transitions (`NetworkMonitor`): debounces rapid Wi-Fi <->
///   cellular flaps and delegates to `sessionController.handleNetworkChanged()`.
class MobileLifecycleManager with WidgetsBindingObserver {
  MobileLifecycleManager({
    required this.sessionController,
    required this.localCache,
    required this.draftStore,
    required this.appLock,
    required this.notifications,
    this.networkMonitor,
    this.backgroundDisconnectGrace = const Duration(seconds: 75),
    this.networkChangeDebounce = const Duration(milliseconds: 600),
  });

  final SessionController sessionController;
  final LocalCache localCache;
  final DraftStore draftStore;
  final AppLockController appLock;
  final NotificationService notifications;
  final NetworkMonitor? networkMonitor;
  final Duration backgroundDisconnectGrace;
  final Duration networkChangeDebounce;

  Timer? _bgDisconnectTimer;
  Timer? _networkDebounceTimer;
  StreamSubscription<NetworkChangeEvent>? _networkSub;
  bool _attached = false;
  bool _disconnectedForBackground = false;
  bool _isBackgrounded = false;

  bool get isBackgrounded => _isBackgrounded;
  bool get hasPendingBackgroundDisconnect => _bgDisconnectTimer?.isActive ?? false;

  void attach() {
    if (_attached) return;
    _attached = true;
    sessionController.addListener(_onSessionChanged);
    WidgetsBinding.instance.addObserver(this);
    _networkSub = networkMonitor?.changes.listen(_onNetworkEvent);
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    sessionController.removeListener(_onSessionChanged);
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = null;
    _networkDebounceTimer?.cancel();
    _networkDebounceTimer = null;
    unawaited(_networkSub?.cancel());
    _networkSub = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  void _onNetworkEvent(NetworkChangeEvent event) {
    if (!_attached || _isBackgrounded) return;
    if (event != NetworkChangeEvent.changed) return;
    _networkDebounceTimer?.cancel();
    _networkDebounceTimer = Timer(networkChangeDebounce, () {
      _networkDebounceTimer = null;
      if (!_attached || _isBackgrounded) return;
      unawaited(sessionController.handleNetworkChanged());
    });
  }

  void _onSessionChanged() {
    // If the app was backgrounded while autoConnect was still handshaking and
    // finished connecting in the background, start the grace disconnect timer.
    if (_isBackgrounded &&
        !_disconnectedForBackground &&
        !hasPendingBackgroundDisconnect &&
        !sessionController.isDemoMode &&
        sessionController.isConnected) {
      _scheduleBackgroundDisconnect();
    }
  }

  void _scheduleBackgroundDisconnect() {
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = Timer(backgroundDisconnectGrace, () {
      _bgDisconnectTimer = null;
      if (!_isBackgrounded) return;
      if (!sessionController.isDemoMode && sessionController.isConnected) {
        _disconnectedForBackground = true;
        unawaited(sessionController.disconnectForBackground());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    handleLifecycleState(state);
  }

  /// Directly callable in unit tests to verify lifecycle transitions without
  /// relying on platform channel bindings.
  void handleLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        if (_isBackgrounded) return;
        _isBackgrounded = true;
        _networkDebounceTimer?.cancel();
        _networkDebounceTimer = null;
        sessionController.setForegrounded(false);
        notifications.setForeground(false);
        appLock.onAppBackgrounded();
        unawaited(localCache.flushAll());
        unawaited(draftStore.flush());

        _bgDisconnectTimer?.cancel();
        if (!sessionController.isDemoMode && sessionController.isConnected) {
          _scheduleBackgroundDisconnect();
        }
        break;

      case AppLifecycleState.resumed:
        _isBackgrounded = false;
        _bgDisconnectTimer?.cancel();
        _bgDisconnectTimer = null;
        sessionController.setForegrounded(true);
        notifications.setForeground(true);
        appLock.onAppResumed();

        final shouldReconnect = sessionController.canResumeReconnect;
        _disconnectedForBackground = false;
        if (shouldReconnect) {
          unawaited(sessionController.reconnectAndSync());
        }
        break;

      case AppLifecycleState.inactive:
        appLock.onAppInactive();
        break;

      case AppLifecycleState.detached:
        break;
    }
  }
}
