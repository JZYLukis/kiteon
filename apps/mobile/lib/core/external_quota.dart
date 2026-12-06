import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../state/host_store.dart';

/// Maximum number of user-configured external subscription quota entries.
const int maxExternalQuotaEntries = 20;

/// Secure-storage key holding user-configured external quota API keys & metadata.
/// Strictly stored in device secure storage (never in plain JSON preferences).
const String externalQuotaStorageKey = 'kiteon.external_quota_entries.v1';

/// Single time-window quota bar (e.g. 5h rolling window, weekly quota, monthly allowance).
@immutable
class ExternalQuotaWindow {
  const ExternalQuotaWindow({
    required this.label,
    required this.usedPercent,
    required this.remainingPercent,
    this.resetAt,
    this.resetLabel = '',
    this.id = '',
    this.durationSeconds,
  });

  final String label;
  final double usedPercent;
  final double remainingPercent;
  final DateTime? resetAt;
  final String resetLabel;

  /// Stable window kind (`five-hour`, `weekly`, ...) used to classify the bar.
  final String id;

  /// Window length in seconds when the provider's window length is intrinsic.
  final int? durationSeconds;
}

/// Result of querying one user-configured external subscription quota endpoint.
@immutable
class ExternalQuotaSnapshot {
  const ExternalQuotaSnapshot({
    required this.entryId,
    required this.providerId,
    required this.providerName,
    required this.ok,
    required this.fetchedAt,
    this.accountLabel = '',
    this.windows = const [],
    this.notes = const [],
    this.error,
    this.hint,
  });

  final String entryId;
  final String providerId;
  final String providerName;
  final String accountLabel;
  final bool ok;
  final DateTime fetchedAt;
  final List<ExternalQuotaWindow> windows;
  final List<String> notes;
  final String? error;
  final String? hint;

  String get displayTitle {
    final trimmed = accountLabel.trim();
    return trimmed.isEmpty ? providerName : '$providerName · $trimmed';
  }

  ExternalQuotaSnapshot withAccount({
    required String entryId,
    required String accountLabel,
  }) =>
      ExternalQuotaSnapshot(
        entryId: entryId,
        providerId: providerId,
        providerName: providerName,
        accountLabel: accountLabel,
        ok: ok,
        fetchedAt: fetchedAt,
        windows: windows,
        notes: notes,
        error: error,
        hint: hint,
      );
}

/// Validates that an API key contains only visible printable ASCII characters
/// (0x21..0x7E) so HTTP headers can never suffer CRLF/header injection.
bool isValidExternalApiKey(String key) {
  final trimmed = key.trim();
  if (trimmed.isEmpty || trimmed.length > 512) return false;
  for (var i = 0; i < trimmed.length; i++) {
    final unit = trimmed.codeUnitAt(i);
    if (unit < 0x21 || unit > 0x7E) return false;
  }
  return true;
}

/// Persisted configuration for one user-added external subscription quota account.
@immutable
class ExternalQuotaConfig {
  const ExternalQuotaConfig({
    required this.id,
    required this.providerId,
    required this.apiKey,
    this.baseUrl = '',
    this.label = '',
    this.enabled = true,
  });

  final String id;
  final String providerId;
  final String apiKey;
  final String baseUrl;
  final String label;
  final bool enabled;

  bool get isConfigured => apiKey.trim().isNotEmpty;

  ExternalQuotaConfig copyWith({
    String? id,
    String? providerId,
    String? apiKey,
    String? baseUrl,
    String? label,
    bool? enabled,
  }) =>
      ExternalQuotaConfig(
        id: id ?? this.id,
        providerId: providerId ?? this.providerId,
        apiKey: apiKey ?? this.apiKey,
        baseUrl: baseUrl ?? this.baseUrl,
        label: label ?? this.label,
        enabled: enabled ?? this.enabled,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'providerId': providerId,
        'apiKey': apiKey,
        if (label.trim().isNotEmpty) 'label': label.trim(),
        if (baseUrl.trim().isNotEmpty) 'baseUrl': baseUrl.trim(),
        if (!enabled) 'enabled': false,
      };

  static ExternalQuotaConfig? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawKey = raw['apiKey'];
    final rawPid = raw['providerId'];
    final rawId = raw['id'];
    if (rawKey is! String || rawPid is! String) return null;
    final key = rawKey.trim();
    final pid = rawPid.trim();
    if (key.isEmpty || pid.isEmpty) return null;
    final id = (rawId is String && rawId.trim().isNotEmpty) ? rawId.trim() : pid;
    final base = raw['baseUrl'] is String ? (raw['baseUrl']! as String).trim() : '';
    final label = raw['label'] is String ? (raw['label']! as String).trim() : '';
    final enabled = raw['enabled'] is bool ? raw['enabled']! as bool : true;
    return ExternalQuotaConfig(
      id: id,
      providerId: pid,
      apiKey: key,
      baseUrl: base,
      label: label,
      enabled: enabled,
    );
  }
}

/// Secure-storage persistence for user-configured external quota accounts.
/// Starts strictly empty by default — zero outbound traffic until the user
/// explicitly adds an account.
class ExternalQuotaStore extends ChangeNotifier {
  ExternalQuotaStore(this._kv);

  final SecureKeyValueStore _kv;
  List<ExternalQuotaConfig> _entries = const [];
  final Set<String> _dirtyIds = {};
  final Set<String> _removedIds = {};
  bool _loaded = false;
  bool _disposed = false;
  bool _needsPersistAfterLoad = false;
  Future<void>? _loadFuture;
  Future<void> _writeQueue = Future<void>.value();

  List<ExternalQuotaConfig> get entries => _entries;
  bool get isLoaded => _loaded;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() {
    if (_disposed) return Future<void>.value();
    final inflight = _loadFuture;
    if (inflight != null) return inflight;
    final future = _loadInternal();
    _loadFuture = future;
    return future.whenComplete(() {
      if (identical(_loadFuture, future)) {
        _loadFuture = null;
      }
    });
  }

  Future<void> _loadInternal() async {
    try {
      final raw = await _kv.read(externalQuotaStorageKey);
      if (_disposed) return;
      final inMemoryById = <String, ExternalQuotaConfig>{
        for (final entry in _entries) entry.id: entry,
      };
      final merged = <ExternalQuotaConfig>[];
      final seen = <String>{};
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (merged.length >= maxExternalQuotaEntries) break;
            final cfg = ExternalQuotaConfig.fromJson(item);
            if (cfg == null || !seen.add(cfg.id)) continue;
            if (_removedIds.contains(cfg.id)) continue;
            if (_dirtyIds.contains(cfg.id)) {
              final updated = inMemoryById[cfg.id];
              if (updated != null) merged.add(updated);
              continue;
            }
            merged.add(cfg);
          }
        }
      }
      for (final entry in _entries) {
        if (merged.length >= maxExternalQuotaEntries) break;
        if (_removedIds.contains(entry.id)) continue;
        if (seen.add(entry.id)) {
          merged.add(entry);
        }
      }
      _entries = List.unmodifiable(merged);
    } catch (_) {
      // Corrupt or unavailable secure storage preserves any pre-load in-memory edits safely.
    } finally {
      _loaded = true;
      final shouldPersist = _needsPersistAfterLoad;
      _dirtyIds.clear();
      _removedIds.clear();
      _needsPersistAfterLoad = false;
      _safeNotify();
      if (shouldPersist && !_disposed) {
        await _persist();
      }
    }
  }

  Future<void> upsert(ExternalQuotaConfig config) async {
    final cleanId = config.id.trim();
    final cleanPid = config.providerId.trim();
    final cleanKey = config.apiKey.trim();
    if (cleanId.isEmpty || cleanPid.isEmpty || !isValidExternalApiKey(cleanKey)) {
      throw const FormatException('Invalid external quota configuration');
    }
    final next = List<ExternalQuotaConfig>.of(_entries);
    final idx = next.indexWhere((e) => e.id == cleanId);
    final sanitized = ExternalQuotaConfig(
      id: cleanId,
      providerId: cleanPid,
      apiKey: cleanKey,
      baseUrl: config.baseUrl.trim(),
      label: config.label.trim().length > 48
          ? config.label.trim().substring(0, 48)
          : config.label.trim(),
      enabled: config.enabled,
    );
    if (idx >= 0) {
      next[idx] = sanitized;
    } else {
      if (next.length >= maxExternalQuotaEntries) {
        throw StateError('External quota entry limit reached');
      }
      next.add(sanitized);
    }
    _entries = List.unmodifiable(next);
    if (!_loaded) {
      _dirtyIds.add(cleanId);
      _removedIds.remove(cleanId);
      _needsPersistAfterLoad = true;
      _safeNotify();
      if (_loadFuture == null) {
        await _persist();
      }
      return;
    }
    _safeNotify();
    await _persist();
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0 || _entries[idx].enabled == enabled) return;
    final next = List<ExternalQuotaConfig>.of(_entries);
    next[idx] = next[idx].copyWith(enabled: enabled);
    _entries = List.unmodifiable(next);
    if (!_loaded) {
      _dirtyIds.add(id);
      _removedIds.remove(id);
      _needsPersistAfterLoad = true;
      _safeNotify();
      if (_loadFuture == null) {
        await _persist();
      }
      return;
    }
    _safeNotify();
    await _persist();
  }

  Future<void> remove(String id) async {
    final next = _entries.where((e) => e.id != id).toList(growable: false);
    final changed = next.length != _entries.length;
    if (changed) {
      _entries = List.unmodifiable(next);
    }
    if (!_loaded) {
      _dirtyIds.remove(id);
      _removedIds.add(id);
      _needsPersistAfterLoad = true;
      if (changed) _safeNotify();
      if (_loadFuture == null && changed) {
        await _persist();
      }
      return;
    }
    if (!changed) return;
    _safeNotify();
    await _persist();
  }

  Future<void> _persist() {
    final isEmpty = _entries.isEmpty;
    final payload = isEmpty ? '' : jsonEncode(_entries.map((e) => e.toJson()).toList(growable: false));
    _writeQueue = _writeQueue.then((_) async {
      try {
        if (isEmpty) {
          await _kv.delete(externalQuotaStorageKey);
        } else {
          await _kv.write(externalQuotaStorageKey, payload);
        }
      } catch (_) {
        // Ignore transient secure storage write errors; keep in-memory state responsive.
      }
    });
    return _writeQueue;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Public API-key subscription quota adapter interface.
abstract class ExternalQuotaAdapter {
  const ExternalQuotaAdapter();

  String get id;
  String get displayName;
  String get defaultBaseUrl;
  String get endpointPath;
  String authHint({required bool isZh});

  /// True for `Authorization: Bearer <key>`, false when provider takes raw key.
  bool get useBearerAuth => true;

  Map<String, String> get extraHeaders => const {};

  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh});
}

class ExternalQuotaAuthException implements Exception {
  const ExternalQuotaAuthException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Strictly validates and builds the final HTTPS endpoint URI:
/// - Requires `https://` scheme and non-empty host
/// - Mirrors `isValidWebSocketUrl` raw authority & port checks (`1..65535`, rejects
///   bare `@`, empty `:`, trailing `#`, `\`, leading/trailing dot hosts)
/// - Rejects query, fragment, whitespace, control chars, and path traversal / smuggling
///   segments (`.`, `..`, `//`, `%2e`, `%2f`, `%5c`)
Uri? resolveExternalQuotaUri(
  ExternalQuotaAdapter adapter, {
  String customBaseUrl = '',
}) {
  final rawBase = customBaseUrl.trim().isEmpty ? adapter.defaultBaseUrl : customBaseUrl.trim();
  if (rawBase.isEmpty ||
      rawBase.contains(RegExp(r'[\s\x00-\x1f\x7f]')) ||
      rawBase.contains('#') ||
      rawBase.contains('\\')) {
    return null;
  }
  final baseUri = Uri.tryParse(rawBase);
  if (baseUri == null ||
      baseUri.scheme != 'https' ||
      baseUri.host.isEmpty ||
      baseUri.host.startsWith('.') ||
      baseUri.host.endsWith('.') ||
      baseUri.userInfo.isNotEmpty ||
      baseUri.hasQuery ||
      baseUri.hasFragment) {
    return null;
  }
  if (baseUri.hasPort && (baseUri.port <= 0 || baseUri.port > 65535)) {
    return null;
  }

  // Validate raw authority directly to catch bare "@", empty ":", or explicit ":0".
  final schemeEnd = rawBase.indexOf('://');
  if (schemeEnd < 0) return null;
  final afterScheme = rawBase.substring(schemeEnd + 3);
  final authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
  final authority = authorityEnd >= 0 ? afterScheme.substring(0, authorityEnd) : afterScheme;
  if (authority.isEmpty || authority.contains('@')) return null;
  String? rawPort;
  if (authority.startsWith('[')) {
    final closeBracket = authority.indexOf(']');
    if (closeBracket < 0) return null;
    final rest = authority.substring(closeBracket + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return null;
      rawPort = rest.substring(1);
    }
  } else {
    final colonIdx = authority.indexOf(':');
    if (colonIdx >= 0) {
      if (authority.indexOf(':', colonIdx + 1) >= 0) return null;
      rawPort = authority.substring(colonIdx + 1);
    }
  }
  if (rawPort != null) {
    if (rawPort.isEmpty || !RegExp(r'^\d+$').hasMatch(rawPort)) return null;
    final parsedPort = int.tryParse(rawPort);
    if (parsedPort == null || parsedPort <= 0 || parsedPort > 65535) return null;
  }

  // Reject path traversal / double-slash / percent-encoded dot or slash smuggling.
  final rawPath = authorityEnd >= 0 ? afterScheme.substring(authorityEnd) : '';
  if (rawPath.isNotEmpty) {
    final lowerPath = rawPath.toLowerCase();
    if (rawPath.contains('//') ||
        lowerPath.contains('%2e') ||
        lowerPath.contains('%2f') ||
        lowerPath.contains('%5c')) {
      return null;
    }
    for (final seg in rawPath.split('/')) {
      if (seg == '.' || seg == '..') return null;
    }
  }

  final cleanBasePath = baseUri.path.replaceFirst(RegExp(r'/+$'), '');
  final cleanEndpoint =
      adapter.endpointPath.startsWith('/') ? adapter.endpointPath : '/${adapter.endpointPath}';
  return baseUri.replace(path: '$cleanBasePath$cleanEndpoint');
}

DateTime? _parseIsoTime(Object? raw) {
  if (raw == null) return null;
  final s = '$raw'.trim();
  if (s.isEmpty) return null;
  return DateTime.tryParse(s)?.toLocal();
}

DateTime? _parseEpochTime(Object? raw) {
  if (raw is! num || !raw.isFinite) return null;
  final v = raw.toInt();
  if (v <= 0) return null;
  return v < 100000000000
      ? DateTime.fromMillisecondsSinceEpoch(v * 1000)
      : DateTime.fromMillisecondsSinceEpoch(v);
}

DateTime? _parseUtcCompactTime(Object? raw) {
  if (raw == null) return null;
  final s = '$raw'.trim();
  if (s.isEmpty) return null;
  if (RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$').hasMatch(s)) {
    return DateTime.tryParse('${s.replaceFirst(' ', 'T')}Z')?.toLocal();
  }
  return DateTime.tryParse(s)?.toLocal();
}

/// Formats a reset timestamp compactly (`18:30` today, or `04-18 18:30` on other days).
String formatUsageResetTime(DateTime? resetAt, DateTime now) {
  if (resetAt == null) return '';
  String two(int v) => v.toString().padLeft(2, '0');
  final localReset = resetAt.toLocal();
  final localNow = now.toLocal();
  final sameDay = localReset.year == localNow.year &&
      localReset.month == localNow.month &&
      localReset.day == localNow.day;
  final hm = '${two(localReset.hour)}:${two(localReset.minute)}';
  return sameDay ? hm : '${two(localReset.month)}-${two(localReset.day)} $hm';
}

double? _parseStrictNonNegative(Object? raw) {
  if (raw == null) return null;
  final double? val;
  if (raw is num) {
    val = raw.toDouble();
  } else if (raw is String) {
    val = double.tryParse(raw.trim());
  } else {
    return null;
  }
  if (val == null || !val.isFinite || val < 0) return null;
  return val;
}

ExternalQuotaWindow? _makeWindow(
  String label,
  double? usedPercent,
  DateTime? resetAt,
  DateTime now, {
  String id = '',
  int? durationSeconds,
}) {
  if (usedPercent == null || !usedPercent.isFinite) return null;
  final used = usedPercent.clamp(0.0, 100.0);
  final remaining = (100.0 - used).clamp(0.0, 100.0);
  return ExternalQuotaWindow(
    id: id,
    label: label,
    usedPercent: double.parse(used.toStringAsFixed(1)),
    remainingPercent: double.parse(remaining.toStringAsFixed(1)),
    resetAt: resetAt,
    resetLabel: formatUsageResetTime(resetAt, now),
    durationSeconds: durationSeconds,
  );
}

Map<String, dynamic>? _findQuotaLimit(
  List<dynamic> limits, {
  required bool tokenKind,
  required int unit,
}) {
  for (final raw in limits) {
    if (raw is! Map) continue;
    final type = '${raw['type'] ?? ''}'.toUpperCase();
    final isToken = type.contains('TOKEN');
    if (tokenKind && !isToken) continue;
    final u = raw['unit'];
    if (u is num && u.toInt() == unit) {
      return raw.cast<String, dynamic>();
    }
  }
  return null;
}

/// Kimi Coding subscription quota adapter (`GET https://api.kimi.com/coding/v1/usages`).
class KimiCodingQuotaAdapter extends ExternalQuotaAdapter {
  const KimiCodingQuotaAdapter();

  @override
  String get id => 'kimi_coding';

  @override
  String get displayName => 'Kimi Coding';

  @override
  String get defaultBaseUrl => 'https://api.kimi.com/coding';

  @override
  String get endpointPath => '/v1/usages';

  @override
  String authHint({required bool isZh}) => isZh
      ? '请使用 Kimi Coding API Key（kimi.com/code/console）'
      : 'Use your Kimi Coding API Key (kimi.com/code/console)';

  @override
  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh}) {
    final usages = data['usages'];
    final windows = <ExternalQuotaWindow>[];
    if (usages is Map) {
      for (final pair in [
        ('limit_5h', 'five-hour', 5 * 3600, isZh ? '5 小时窗口' : '5h Window'),
        ('limit_7d', 'seven-day', 7 * 86400, isZh ? '7 天额度' : '7d Quota'),
      ]) {
        final item = usages[pair.$1];
        if (item is Map) {
          final ratio = _parseStrictNonNegative(item['used_ratio']);
          if (ratio == null) continue;
          final w = _makeWindow(
            pair.$4,
            ratio.clamp(0.0, 1.0) * 100.0,
            _parseIsoTime(item['reset_time']),
            now,
            id: pair.$2,
            durationSeconds: pair.$3,
          );
          if (w != null) windows.add(w);
        }
      }
    }
    if (windows.isEmpty) {
      throw const FormatException('Missing valid usage windows');
    }
    final notes = <String>[];
    final limits = data['limits'];
    if (limits is List && limits.isNotEmpty && limits.first is Map) {
      final detail = (limits.first as Map)['detail'];
      if (detail is Map) {
        final remNum = _parseStrictNonNegative(detail['remaining']);
        if (remNum != null) {
          String fmtNum(double v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
          final limNum = _parseStrictNonNegative(detail['limit']);
          final remStr = fmtNum(remNum);
          notes.add(
            limNum != null && limNum > 0
                ? (isZh ? '5 小时请求 剩余 $remStr / ${fmtNum(limNum)}' : '5h requests: $remStr / ${fmtNum(limNum)} left')
                : (isZh ? '5 小时请求 剩余 $remStr' : '5h requests: $remStr left'),
          );
        }
      }
    }
    return ExternalQuotaSnapshot(
      entryId: id,
      providerId: id,
      providerName: displayName,
      ok: true,
      fetchedAt: now,
      windows: windows,
      notes: notes,
    );
  }
}

/// OpenCode Go subscription quota adapter (`GET https://opencode.ai/inference/go/v1/usage`, the path given in the vendor's documentation).
class OpenCodeGoQuotaAdapter extends ExternalQuotaAdapter {
  const OpenCodeGoQuotaAdapter();

  @override
  String get id => 'opencode_go';

  @override
  String get displayName => 'OpenCode Go';

  @override
  String get defaultBaseUrl => 'https://opencode.ai/inference/go/v1';

  @override
  String get endpointPath => '/usage';

  @override
  String authHint({required bool isZh}) => isZh
      ? '请使用 OpenCode Go API Key（opencode.ai/auth）'
      : 'Use your OpenCode Go API Key (opencode.ai/auth)';

  @override
  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh}) {
    final usage = data['usage'];
    final windows = <ExternalQuotaWindow>[];
    if (usage is Map) {
      for (final pair in [
        ('rolling', isZh ? '5 小时滚动' : '5h Rolling'),
        ('weekly', isZh ? '每周额度' : 'Weekly'),
        ('monthly', isZh ? '每月额度' : 'Monthly'),
      ]) {
        final item = usage[pair.$1];
        if (item is Map) {
          final w = _makeWindow(
            pair.$2,
            _parseStrictNonNegative(item['percent']),
            _parseIsoTime(item['resetsAt']),
            now,
            id: pair.$1,
          );
          if (w != null) windows.add(w);
        }
      }
    }
    if (windows.isEmpty) {
      throw const FormatException('Missing valid usage windows');
    }
    return ExternalQuotaSnapshot(
      entryId: id,
      providerId: id,
      providerName: displayName,
      ok: true,
      fetchedAt: now,
      windows: windows,
    );
  }
}

/// Zhipu GLM Coding Plan direct quota adapter (`GET https://open.bigmodel.cn/api/monitor/usage/quota/limit`).
/// International accounts can set custom base URL to `https://api.z.ai`.
class ZhipuCodingQuotaAdapter extends ExternalQuotaAdapter {
  const ZhipuCodingQuotaAdapter();

  @override
  String get id => 'zhipu_coding';

  @override
  String get displayName => 'GLM Coding Plan';

  @override
  String get defaultBaseUrl => 'https://open.bigmodel.cn';

  @override
  String get endpointPath => '/api/monitor/usage/quota/limit';

  @override
  bool get useBearerAuth => false;

  @override
  Map<String, String> get extraHeaders => const {'Accept-Language': 'en-US,en'};

  @override
  String authHint({required bool isZh}) => isZh
      ? '请使用 GLM Coding Plan API Key（国际版可将地址改为 https://api.z.ai）'
      : 'Use your GLM Coding Plan API Key (set base URL to https://api.z.ai for international)';

  @override
  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh}) {
    if (data['success'] == false) {
      if (data['code'] == 401) {
        throw ExternalQuotaAuthException(isZh ? 'API Key 失效或未授权（401）' : 'API Key unauthorized (401)');
      }
      throw const FormatException('Provider returned error response');
    }
    final payload = data['data'];
    final rawLimits = payload is Map ? payload['limits'] : null;
    final windows = <ExternalQuotaWindow>[];
    if (rawLimits is List) {
      for (final pair in [
        (3, 'five-hour', 5 * 3600, isZh ? '5 小时窗口' : '5h Window'),
        (6, 'weekly', 7 * 86400, isZh ? '每周额度' : 'Weekly'),
      ]) {
        final limit = _findQuotaLimit(rawLimits, tokenKind: true, unit: pair.$1);
        if (limit == null) continue;
        final w = _makeWindow(
          pair.$4,
          _parseStrictNonNegative(limit['percentage']),
          _parseEpochTime(limit['nextResetTime']),
          now,
          id: pair.$2,
          durationSeconds: pair.$3,
        );
        if (w != null) windows.add(w);
      }
    }
    if (windows.isEmpty) {
      throw const FormatException('Missing valid quota limits');
    }
    return ExternalQuotaSnapshot(
      entryId: id,
      providerId: id,
      providerName: displayName,
      ok: true,
      fetchedAt: now,
      windows: windows,
    );
  }
}

/// Xiaomi MiMo Token Plan quota adapter (`GET https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan`).
class MimoTokenPlanQuotaAdapter extends ExternalQuotaAdapter {
  const MimoTokenPlanQuotaAdapter();

  @override
  String get id => 'mimo_token_plan';

  @override
  String get displayName => 'MiMo Token Plan';

  @override
  String get defaultBaseUrl => 'https://token-plan-cn.xiaomimimo.com';

  @override
  String get endpointPath => '/v1/platform/token_plan';

  @override
  String authHint({required bool isZh}) => isZh
      ? '请使用 MiMo Token Plan 专用 API Key（tp- 开头）'
      : 'Use your MiMo Token Plan API Key (starts with tp-)';

  @override
  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh}) {
    final quota = data['quota'];
    final total = quota is Map ? _parseStrictNonNegative(quota['total_credits']) : null;
    if (total == null || total <= 0) {
      throw const FormatException('Missing token plan credits');
    }
    final used = quota['used_credits'] == null ? null : _parseStrictNonNegative(quota['used_credits']);
    final remaining =
        quota['remaining_credits'] == null ? null : _parseStrictNonNegative(quota['remaining_credits']);
    final usedCredits = used ?? (remaining != null ? total - remaining : null);
    if (usedCredits == null) {
      throw const FormatException('Missing token plan usage');
    }
    final period = data['period'];
    final window = _makeWindow(
      isZh ? '本期额度' : 'Current Cycle',
      usedCredits / total * 100.0,
      period is Map ? _parseUtcCompactTime(period['end_at']) : null,
      now,
    );
    if (window == null) {
      throw const FormatException('Invalid token plan period');
    }
    String fmtNum(double v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
    final remLeft = remaining ?? (total - usedCredits).clamp(0.0, total);
    return ExternalQuotaSnapshot(
      entryId: id,
      providerId: id,
      providerName: displayName,
      ok: true,
      fetchedAt: now,
      windows: [window],
      notes: [
        isZh
            ? '本期积分 剩余 ${fmtNum(remLeft)} / ${fmtNum(total)}'
            : 'Credits left: ${fmtNum(remLeft)} / ${fmtNum(total)}',
      ],
    );
  }
}

/// Ollama Cloud quota adapter (`GET https://ollama.com/api/balance`).
class OllamaCloudQuotaAdapter extends ExternalQuotaAdapter {
  const OllamaCloudQuotaAdapter();

  @override
  String get id => 'ollama_cloud';

  @override
  String get displayName => 'Ollama Cloud';

  @override
  String get defaultBaseUrl => 'https://ollama.com';

  @override
  String get endpointPath => '/api/balance';

  @override
  String authHint({required bool isZh}) => isZh
      ? '请使用 Ollama Cloud API Key（ollama.com/settings/keys）'
      : 'Use your Ollama Cloud API Key (ollama.com/settings/keys)';

  @override
  ExternalQuotaSnapshot parseResponse(Map<String, dynamic> data, DateTime now, {required bool isZh}) {
    final included = data['included'];
    if (included is! Map) {
      throw const FormatException('Missing included balance');
    }
    final windows = <ExternalQuotaWindow>[];
    final balance = _parseStrictNonNegative(included['balance_usd']);
    final allowance = _parseStrictNonNegative(included['allowance_usd']);
    if (balance != null && allowance != null && allowance > 0) {
      final period = included['period'];
      final w = _makeWindow(
        isZh ? '每月额度' : 'Monthly',
        (allowance - balance) / allowance * 100.0,
        period is Map ? _parseIsoTime(period['until']) : null,
        now,
        id: 'monthly',
      );
      if (w != null) windows.add(w);
    }
    if (windows.isEmpty) {
      for (final pair in [
        ('session', isZh ? '5 小时窗口' : '5h Window'),
        ('weekly', isZh ? '每周额度' : 'Weekly'),
      ]) {
        final win = included[pair.$1];
        if (win is! Map) continue;
        final remaining = _parseStrictNonNegative(win['remaining_percent']);
        if (remaining == null) continue;
        final w = _makeWindow(
          pair.$2,
          100.0 - remaining,
          _parseIsoTime(win['resets_at']),
          now,
          id: pair.$1 == 'session' ? 'five-hour' : pair.$1,
        );
        if (w != null) windows.add(w);
      }
    }
    if (windows.isEmpty) {
      throw const FormatException('Missing valid balance windows');
    }
    return ExternalQuotaSnapshot(
      entryId: id,
      providerId: id,
      providerName: displayName,
      ok: true,
      fetchedAt: now,
      windows: windows,
    );
  }
}

/// Built-in external quota adapters (strictly opt-in; never called unless user adds a key).
/// Each adapter's endpoint and its evidence are recorded in the Connector
/// Entry-Point Registry of `docs/backend-capability-matrix.md`.
const List<ExternalQuotaAdapter> kExternalQuotaAdapters = [
  KimiCodingQuotaAdapter(),
  OpenCodeGoQuotaAdapter(),
  ZhipuCodingQuotaAdapter(),
  MimoTokenPlanQuotaAdapter(),
  OllamaCloudQuotaAdapter(),
];

ExternalQuotaAdapter? externalQuotaAdapterById(String id) {
  for (final a in kExternalQuotaAdapters) {
    if (a.id == id) return a;
  }
  return null;
}

typedef ExternalQuotaHttpGet = Future<({int statusCode, String body})> Function(
  Uri uri,
  Map<String, String> headers,
);

/// Hardened direct-HTTPS client for user-configured subscription quota queries:
/// - Strictly HTTPS-only, `followRedirects = false`, honest `Kiteon-Mobile/1.0` User-Agent
/// - 256 KiB response body limit, 12s timeout with forced `HttpClient.close`
/// - Per-entry generation + global epoch guard preventing stale slow overwrites
/// - Error messages never echo API keys or raw upstream response bodies
class ExternalQuotaClient {
  ExternalQuotaClient({
    ExternalQuotaHttpGet? httpGet,
    DateTime Function()? now,
    this.cacheTtl = const Duration(seconds: 20),
    this.timeout = const Duration(seconds: 12),
    this.adapters = kExternalQuotaAdapters,
  })  : _httpGet = httpGet,
        _now = now ?? DateTime.now;

  static const int _maxBodyBytes = 256 * 1024;
  static const String _userAgent = 'Kiteon-Mobile/1.0';

  final ExternalQuotaHttpGet? _httpGet;
  final DateTime Function() _now;
  final Duration cacheTtl;
  final Duration timeout;
  final List<ExternalQuotaAdapter> adapters;

  // Per-instance random HMAC key so plaintext API keys are NEVER held in _cache.
  final List<int> _cacheHmacKey = List<int>.generate(
    32,
    (_) => math.Random.secure().nextInt(256),
    growable: false,
  );

  final Map<
      String,
      ({
        String providerId,
        String baseUrl,
        String apiKeyDigest,
        String label,
        bool isZh,
        int epoch,
        ExternalQuotaSnapshot snapshot,
      })> _cache = {};
  final Map<String, int> _entryGen = {};
  int _cacheEpoch = 0;

  String _digestApiKey(String apiKey) =>
      Hmac(sha256, _cacheHmacKey).convert(utf8.encode(apiKey)).toString();

  void clearCache() {
    _cacheEpoch += 1;
    _cache.clear();
    _entryGen.clear();
  }

  /// Evicts one entry's cached snapshot and invalidates any in-flight fetch for it.
  void evict(String id) {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return;
    _entryGen[cleanId] = (_entryGen[cleanId] ?? 0) + 1;
    _cache.remove(cleanId);
  }

  ExternalQuotaAdapter? _findAdapter(String providerId) {
    for (final a in adapters) {
      if (a.id == providerId) return a;
    }
    return null;
  }

  Future<List<ExternalQuotaSnapshot>> fetchAll(
    List<ExternalQuotaConfig> configs, {
    required bool isZh,
    bool force = false,
  }) async {
    final activeIds = <String>{};
    final active = <(ExternalQuotaAdapter, ExternalQuotaConfig)>[];
    for (final cfg in configs) {
      if (!cfg.enabled || !cfg.isConfigured) continue;
      final adapter = _findAdapter(cfg.providerId);
      if (adapter == null) continue;
      final cleanId = cfg.id.trim().isEmpty ? adapter.id : cfg.id.trim();
      if (!activeIds.add(cleanId)) continue;
      active.add((adapter, cfg));
    }

    final staleIds = <String>{
      for (final id in _cache.keys)
        if (!activeIds.contains(id)) id,
      for (final id in _entryGen.keys)
        if (!activeIds.contains(id)) id,
    };
    for (final id in staleIds) {
      _entryGen[id] = (_entryGen[id] ?? 0) + 1;
      _cache.remove(id);
    }

    if (active.isEmpty) return const [];
    return Future.wait([
      for (final pair in active) fetchOne(pair.$1, pair.$2, isZh: isZh, force: force),
    ]);
  }

  Future<ExternalQuotaSnapshot> fetchOne(
    ExternalQuotaAdapter adapter,
    ExternalQuotaConfig config, {
    required bool isZh,
    bool force = false,
  }) async {
    final cacheId = config.id.trim().isEmpty ? adapter.id : config.id.trim();
    final trimmedBase = config.baseUrl.trim();
    final trimmedKey = config.apiKey.trim();
    final keyDigest = _digestApiKey(trimmedKey);
    final trimmedLabel = config.label.trim();
    final startEpoch = _cacheEpoch;
    final nowBefore = _now();

    if (!force) {
      final cached = _cache[cacheId];
      if (cached != null &&
          cached.providerId == adapter.id &&
          cached.baseUrl == trimmedBase &&
          cached.apiKeyDigest == keyDigest &&
          cached.label == trimmedLabel &&
          cached.isZh == isZh &&
          cached.snapshot.ok &&
          nowBefore.difference(cached.snapshot.fetchedAt) < cacheTtl) {
        return cached.snapshot;
      }
    }

    final reqGen = (_entryGen[cacheId] ?? 0) + 1;
    _entryGen[cacheId] = reqGen;

    ExternalQuotaSnapshot fail(String error, {String? hint, DateTime? at}) => ExternalQuotaSnapshot(
          entryId: cacheId,
          providerId: adapter.id,
          providerName: adapter.displayName,
          accountLabel: trimmedLabel,
          ok: false,
          fetchedAt: at ?? _now(),
          error: error,
          hint: hint,
        );

    final uri = resolveExternalQuotaUri(adapter, customBaseUrl: trimmedBase);
    if (uri == null) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '接口地址无效（仅支持干净的 HTTPS 地址）' : 'Invalid endpoint URL (HTTPS only)');
    }

    if (!isValidExternalApiKey(trimmedKey)) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(
        isZh ? 'API Key 格式无效' : 'Invalid API Key format',
        hint: adapter.authHint(isZh: isZh),
      );
    }

    final headers = <String, String>{
      'Accept': 'application/json',
      'User-Agent': _userAgent,
      'Authorization': adapter.useBearerAuth ? 'Bearer $trimmedKey' : trimmedKey,
      ...adapter.extraHeaders,
    };

    ({int statusCode, String body}) resp;
    try {
      resp = await (_httpGet != null ? _httpGet(uri, headers) : _defaultHttpGet(uri, headers))
          .timeout(timeout);
    } on TimeoutException {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '请求超时，请检查网络连接' : 'Request timed out');
    } on _ResponseTooLargeException {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '服务端返回内容超出安全上限' : 'Response exceeded safety size limit');
    } catch (_) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '无法连接到额度接口' : 'Could not reach quota endpoint');
    }

    if (resp.statusCode >= 300 && resp.statusCode < 400) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '端点发生重定向，已出于安全原因拦截' : 'Redirect blocked for credential safety');
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(
        isZh ? 'API Key 失效或未授权（${resp.statusCode}）' : 'API Key unauthorized (${resp.statusCode})',
        hint: adapter.authHint(isZh: isZh),
      );
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '额度接口返回异常（HTTP ${resp.statusCode}）' : 'Quota endpoint error (HTTP ${resp.statusCode})');
    }

    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected JSON object');
      }
      final fetchedAt = _now();
      final parsed = adapter
          .parseResponse(decoded, fetchedAt, isZh: isZh)
          .withAccount(entryId: cacheId, accountLabel: trimmedLabel);
      if (_cacheEpoch == startEpoch && _entryGen[cacheId] == reqGen) {
        _cache[cacheId] = (
          providerId: adapter.id,
          baseUrl: trimmedBase,
          apiKeyDigest: keyDigest,
          label: trimmedLabel,
          isZh: isZh,
          epoch: startEpoch,
          snapshot: parsed,
        );
      }
      return parsed;
    } on ExternalQuotaAuthException catch (e) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(e.message, hint: adapter.authHint(isZh: isZh));
    } catch (_) {
      _evictIfCurrent(cacheId, startEpoch, reqGen);
      return fail(isZh ? '返回数据格式无法识别' : 'Unrecognized quota response format');
    }
  }

  void _evictIfCurrent(String cacheId, int startEpoch, int reqGen) {
    if (_cacheEpoch == startEpoch && _entryGen[cacheId] == reqGen) {
      _cache.remove(cacheId);
    }
  }

  Future<({int statusCode, String body})> _defaultHttpGet(
    Uri uri,
    Map<String, String> headers,
  ) async {
    final client = HttpClient()..connectionTimeout = timeout;
    var timedOut = false;
    final abortTimer = Timer(timeout, () {
      timedOut = true;
      client.close(force: true);
    });
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      final res = await req.close().timeout(timeout);
      final bytes = <int>[];
      await for (final chunk in res.timeout(timeout)) {
        if (bytes.length + chunk.length > _maxBodyBytes) {
          throw const _ResponseTooLargeException();
        }
        bytes.addAll(chunk);
      }
      return (statusCode: res.statusCode, body: utf8.decode(bytes, allowMalformed: true));
    } catch (err) {
      if (timedOut) throw TimeoutException('Quota request exceeded deadline', timeout);
      rethrow;
    } finally {
      abortTimer.cancel();
      client.close(force: true);
    }
  }
}

class _ResponseTooLargeException implements Exception {
  const _ResponseTooLargeException();
}
