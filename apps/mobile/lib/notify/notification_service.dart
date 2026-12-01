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
  });
}

@immutable
class RecordedNotification {
  const RecordedNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.channelId,
    this.payload,
  });

  final int id;
  final String title;
  final String body;
  final String channelId;
  final String? payload;
}

class InMemoryNotificationBackend implements NotificationBackend {
  final List<RecordedNotification> sent = [];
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
  }) async {
    sent.add(RecordedNotification(
      id: id,
      title: title,
      body: body,
      channelId: channelId,
      payload: payload,
    ));
  }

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
  }) async {
    if (!_initialized) return;
    try {
      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.high,
          priority: Priority.high,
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
  bool _permissionsRequested = false;
  final Set<String> _notifiedKeys = {};
  void Function(NotificationTarget target)? _onSelectTarget;

  bool get isForeground => _isForeground;
  bool get isEnabled => _enabled;
  bool get isZh => _isZh;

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
    final cleanThread =
        threadTitle.trim().isEmpty ? 'Kiteon' : threadTitle.trim();
    final cleanPerm = permissionTitle.trim().isEmpty
        ? (_isZh ? '等待你的确认' : 'Approval requested')
        : permissionTitle.trim();
    await _backend.show(
      id: _stableId(dedupKey),
      title: _isZh
          ? '需要确认 · $cleanThread'
          : 'Approval required · $cleanThread',
      body: cleanPerm,
      channelId: 'kiteon_approvals',
      channelName: _isZh ? '权限审批' : 'Permission Approvals',
      payload:
          NotificationTarget(threadId: threadId, hostKey: hostKey).encode(),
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
    final cleanThread =
        threadTitle.trim().isEmpty ? 'Kiteon' : threadTitle.trim();
    await _backend.show(
      id: _stableId(dedupKey),
      title: _isZh
          ? '任务已完成 · $cleanThread'
          : 'Task completed · $cleanThread',
      body: _isZh
          ? 'Agent 已完成本轮处理，点击查看结果。'
          : 'Agent finished its turn and is ready for review.',
      channelId: 'kiteon_updates',
      channelName: _isZh ? '任务动态' : 'Task Updates',
      payload:
          NotificationTarget(threadId: threadId, hostKey: hostKey).encode(),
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
