import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Platform-agnostic backend seam so notification delivery, permission
/// requests, and foreground suppression are verified deterministically in tests.
abstract class NotificationBackend {
  Future<void> initialize({required void Function(String? payload) onTap});
  Future<void> requestPermissions();
  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String channelId,
    required String channelName,
    String? payload,
    bool privateVisibility = false,
  });
  Future<void> cancel(int id);
  Future<String?> getLaunchNotificationPayload();
}

@immutable
class RecordedNotification {
  const RecordedNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.channelId,
    this.payload,
    this.privateVisibility = false,
  });

  final int id;
  final String title;
  final String body;
  final String channelId;
  final String? payload;
  final bool privateVisibility;
}

class InMemoryNotificationBackend implements NotificationBackend {
  final List<RecordedNotification> sent = [];
  final List<int> cancelledIds = [];
  final Set<int> activeIds = {};
  String? launchPayload;
  void Function(String? payload)? _onTap;
  bool initialized = false;
  int permissionRequests = 0;

  @override
  Future<void> initialize({required void Function(String? payload) onTap}) async {
    initialized = true;
    _onTap = onTap;
  }

  @override
  Future<void> requestPermissions() async {
    permissionRequests += 1;
  }

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String channelId,
    required String channelName,
    String? payload,
    bool privateVisibility = false,
  }) async {
    activeIds.add(id);
    sent.add(RecordedNotification(
      id: id,
      title: title,
      body: body,
      channelId: channelId,
      payload: payload,
      privateVisibility: privateVisibility,
    ));
  }

  @override
  Future<void> cancel(int id) async {
    cancelledIds.add(id);
    activeIds.remove(id);
  }

  @override
  Future<String?> getLaunchNotificationPayload() async => launchPayload;

  void simulateTap(String? payload) {
    _onTap?.call(payload);
  }
}

class FlutterLocalNotificationBackend implements NotificationBackend {
  FlutterLocalNotificationBackend([FlutterLocalNotificationsPlugin? plugin])
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;

  @override
  Future<void> initialize({required void Function(String? payload) onTap}) async {
    if (_initialized) return;
    try {
      const settings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
        macOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
        linux: LinuxInitializationSettings(defaultActionName: 'Open'),
      );
      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: (resp) => onTap(resp.payload),
      );
      _initialized = true;
    } catch (_) {
      // Unsupported platform or missing permission must never crash the app.
    }
  }

  @override
  Future<void> requestPermissions() async {
    if (!_initialized) return;
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
      await _plugin
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, sound: true);
      await _plugin
          .resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, sound: true);
    } catch (_) {
      // Best-effort OS notification permission prompt.
    }
  }

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String channelId,
    required String channelName,
    String? payload,
    bool privateVisibility = false,
  }) async {
    if (!_initialized) return;
    try {
      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.high,
          priority: Priority.high,
          visibility: privateVisibility ? NotificationVisibility.private : null,
        ),
        iOS: const DarwinNotificationDetails(presentAlert: true, presentSound: true),
        macOS: const DarwinNotificationDetails(presentAlert: true, presentSound: true),
      );
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: details,
        payload: payload,
      );
    } catch (_) {
      // Best-effort notification delivery
    }
  }

  @override
  Future<void> cancel(int id) async {
    if (!_initialized) return;
    try {
      await _plugin.cancel(id: id);
    } catch (_) {
      // Best-effort notification cancellation
    }
  }

  @override
  Future<String?> getLaunchNotificationPayload() async {
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details != null && details.didNotificationLaunchApp) {
        return details.notificationResponse?.payload;
      }
    } catch (_) {
      // Best-effort launch details lookup
    }
    return null;
  }
}

@immutable
class NotificationTarget {
  const NotificationTarget({required this.threadId, this.hostKey});

  final String threadId;
  final String? hostKey;

  String encode() => jsonEncode({
        't': threadId,
        if (hostKey != null && hostKey!.isNotEmpty) 'h': hostKey,
      });

  static NotificationTarget? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is Map<Object?, Object?>) {
        final t = parsed['t'];
        final h = parsed['h'];
        if (t is String && t.isNotEmpty) {
          return NotificationTarget(threadId: t, hostKey: h is String && h.isNotEmpty ? h : null);
        }
      }
    } catch (_) {
      // Backward compatibility for plain threadId payload
    }
    return NotificationTarget(threadId: raw);
  }
}

/// Manages local background alerts for pending permissions and completed turns.
///
/// Privacy & ergonomics:
/// - Suppressed whenever the app is in the foreground or notifications are off.
/// - Deduplicates by `requestId` / `(threadId, seq)` with stable hash-derived
///   notification IDs so reconnect replay or app restarts never collide or storm.
/// - Tags notification payloads with `(hostKey, threadId)` so taps never open
///   the wrong host's thread.
/// - Never puts code diffs or sensitive secrets on the lock screen.
class NotificationService {
  NotificationService(this._backend);

  final NotificationBackend _backend;
  bool _initialized = false;
  bool _enabled = true;
  bool _isForeground = true;
  bool _isZh = false;
  bool _privateMode = false;
  bool _permissionsRequested = false;
  final Set<String> _notifiedKeys = {};
  final Map<String, Set<int>> _activePermIdsByThread = {};
  final Map<String, Set<int>> _activeTurnIdsByThread = {};
  final Map<String, int> _activeIdByPermission = {};
  void Function(NotificationTarget target)? _onSelectTarget;

  bool get isForeground => _isForeground;
  bool get isEnabled => _enabled;
  bool get isZh => _isZh;
  bool get isPrivateMode => _privateMode;

  Future<void> initialize({void Function(NotificationTarget target)? onSelectTarget}) async {
    _onSelectTarget = onSelectTarget;
    await _backend.initialize(
      onTap: (payload) {
        final target = NotificationTarget.decode(payload);
        if (target != null) {
          _onSelectTarget?.call(target);
        }
      },
    );
    _initialized = true;
    if (_enabled) {
      await requestPermissionsIfNeeded();
    }
  }

  Future<String?> getLaunchNotificationPayload() =>
      _backend.getLaunchNotificationPayload();

  Future<void> requestPermissionsIfNeeded() async {
    if (!_initialized || _permissionsRequested) return;
    _permissionsRequested = true;
    await _backend.requestPermissions();
  }

  void setEnabled(bool enabled) {
    _enabled = enabled;
    if (enabled && _initialized) {
      unawaited(requestPermissionsIfNeeded());
    }
  }

  void setForeground(bool foreground) {
    _isForeground = foreground;
  }

  void setIsZh(bool isZh) {
    _isZh = isZh;
  }

  void setPrivateMode(bool privateMode) {
    _privateMode = privateMode;
  }

  void setOnSelectTarget(void Function(NotificationTarget target)? handler) {
    _onSelectTarget = handler;
  }

  static int _stableId(String dedupKey) {
    // FNV-1a 31-bit positive int for deterministic cross-restart notification IDs
    var hash = 0x811c9dc5;
    for (final unit in dedupKey.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash == 0 ? 1 : hash;
  }

  static int permissionNotificationId(String threadId, String requestId) =>
      _stableId('perm:$threadId:$requestId');

  static int turnNotificationId(String threadId) =>
      _stableId('turn:$threadId');

  Future<void> cancel(int id) async {
    _activeIdByPermission.removeWhere((_, v) => v == id);
    for (final ids in _activePermIdsByThread.values) {
      ids.remove(id);
    }
    for (final ids in _activeTurnIdsByThread.values) {
      ids.remove(id);
    }
    await _backend.cancel(id);
  }

  Future<void> cancelPermissionNotification(
      String threadId, String requestId) async {
    if (threadId.isEmpty || requestId.isEmpty) return;
    final key = '$threadId::$requestId';
    final id = _activeIdByPermission.remove(key) ??
        permissionNotificationId(threadId, requestId);
    _activePermIdsByThread[threadId]?.remove(id);
    await _backend.cancel(id);
  }

  Future<void> cancelThreadPermissionNotifications(String threadId) async {
    if (threadId.isEmpty) return;
    final ids = _activePermIdsByThread.remove(threadId);
    _activeIdByPermission.removeWhere((k, _) => k.startsWith('$threadId::'));
    if (ids == null || ids.isEmpty) return;
    for (final id in ids) {
      await _backend.cancel(id);
    }
  }

  Future<void> cancelThreadNotifications(String threadId) async {
    if (threadId.isEmpty) return;
    final ids = <int>{
      turnNotificationId(threadId),
      ...?_activePermIdsByThread.remove(threadId),
      ...?_activeTurnIdsByThread.remove(threadId),
    };
    _activeIdByPermission.removeWhere((k, _) => k.startsWith('$threadId::'));
    for (final id in ids) {
      await _backend.cancel(id);
    }
  }

  Future<void> notifyPermissionRequired({
    required String threadId,
    required String requestId,
    required String threadTitle,
    required String permissionTitle,
    String? hostKey,
    String? dedupToken,
  }) async {
    if (!_enabled || _isForeground) return;
    final token = (dedupToken != null && dedupToken.isNotEmpty)
        ? dedupToken
        : requestId;
    final dedupKey = 'perm:${hostKey ?? ''}:$token';
    if (!_rememberKey(dedupKey)) return;
    final id = permissionNotificationId(threadId, requestId);
    _activeIdByPermission['$threadId::$requestId'] = id;
    _activePermIdsByThread.putIfAbsent(threadId, () => <int>{}).add(id);

    final cleanThread =
        threadTitle.trim().isEmpty ? 'Kiteon' : threadTitle.trim();
    // Never leak raw command arguments, file paths, or sensitive thread titles
    // onto lock-screen / OS notifications.
    final title = _privateMode
        ? (_isZh ? 'Kiteon · 需要确认' : 'Kiteon · Approval required')
        : (_isZh
            ? '需要确认 · $cleanThread'
            : 'Approval required · $cleanThread');
    final body = _privateMode
        ? (_isZh
            ? '解锁应用以查看待处理审批。'
            : 'Unlock app to review pending approval.')
        : (_isZh ? '等待你的确认' : 'Approval requested');
    await _backend.show(
      id: id,
      title: title,
      body: body,
      channelId: 'kiteon_approvals',
      channelName: _isZh ? '权限审批' : 'Permission Approvals',
      payload:
          NotificationTarget(threadId: threadId, hostKey: hostKey).encode(),
      privateVisibility: _privateMode,
    );
  }

  Future<void> notifyTurnCompleted({
    required String threadId,
    required int seq,
    required String threadTitle,
    required String stopReason,
    String? hostKey,
    String? dedupToken,
  }) async {
    if (!_enabled || _isForeground) return;
    final normalizedStop = stopReason.trim().toLowerCase();
    if (normalizedStop == 'cancelled' || normalizedStop == 'canceled') return;
    final token = (dedupToken != null && dedupToken.isNotEmpty)
        ? dedupToken
        : '$seq';
    final dedupKey = 'turn:${hostKey ?? ''}:$threadId:$token';
    if (!_rememberKey(dedupKey)) return;
    final id = turnNotificationId(threadId);
    _activeTurnIdsByThread.putIfAbsent(threadId, () => <int>{}).add(id);

    final cleanThread =
        threadTitle.trim().isEmpty ? 'Kiteon' : threadTitle.trim();
    final title = _privateMode
        ? (_isZh ? 'Kiteon · 任务已完成' : 'Kiteon · Task completed')
        : (_isZh
            ? '任务已完成 · $cleanThread'
            : 'Task completed · $cleanThread');
    final body = _privateMode
        ? (_isZh ? '解锁应用以查看结果。' : 'Unlock app to view the result.')
        : (_isZh
            ? 'Agent 已完成本轮处理，点击查看结果。'
            : 'Agent finished its turn and is ready for review.');
    await _backend.show(
      id: id,
      title: title,
      body: body,
      channelId: 'kiteon_updates',
      channelName: _isZh ? '任务动态' : 'Task Updates',
      payload:
          NotificationTarget(threadId: threadId, hostKey: hostKey).encode(),
      privateVisibility: _privateMode,
    );
  }

  bool _rememberKey(String key) {
    if (_notifiedKeys.contains(key)) return false;
    if (_notifiedKeys.length >= 256) {
      _notifiedKeys.remove(_notifiedKeys.first);
    }
    _notifiedKeys.add(key);
    return true;
  }
}
