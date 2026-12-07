import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../ui/task_home_model.dart';
import 'host_store.dart';

typedef KiteonClientFactory = KiteonClient Function(
    KiteonClientOptions options);

enum ActiveTransportKind {
  none,
  lan,
  relay,
  demo,
}

@immutable
class ThreadCompletionAlert {
  const ThreadCompletionAlert({
    required this.threadId,
    required this.threadTitle,
    this.workspaceTitle,
    required this.isActiveThread,
    required this.timestampMs,
  });

  final String threadId;
  final String threadTitle;
  final String? workspaceTitle;
  final bool isActiveThread;
  final int timestampMs;
}

class RaceConnectException implements Exception {
  const RaceConnectException(this.cause, this.transport);

  final Object cause;
  final ActiveTransportKind transport;

  @override
  String toString() => cause.toString();
}

@immutable
class InFlightConnectParams {
  const InFlightConnectParams({
    required this.url,
    required this.relayUrl,
    required this.daemonIdentityPub,
    required this.pairingToken,
    required this.fallbackName,
    required this.isAutoReconnect,
  });

  final String url;
  final String? relayUrl;
  final String daemonIdentityPub;
  final String? pairingToken;
  final String? fallbackName;
  final bool isAutoReconnect;
}

typedef SessionConnectRaceResult = ({
  KiteonClient client,
  ServerReadyInfo ready,
  ActiveTransportKind transport,
});

/// Internal runtime contract shared between [SessionController] and its
/// cohesive state/action coordinators so each coordinator remains an
/// independent Dart library without circular imports.
abstract interface class SessionRuntimeHost {
  bool get isDisposed;
  bool get isDemoMode;
  bool get isBusy;
  set isBusy(bool value);
  bool get isConnected;
  bool get isForegrounded;
  bool get isContentVisible;
  bool get explicitlyDisconnected;
  bool get haltedByAuthError;
  bool get allowAutoReconnect;
  set allowAutoReconnect(bool value);
  bool get canResumeReconnect;

  HostProfile? get activeHost;
  List<HostProfile> get savedHosts;
  String? get activeHostKey;
  String? get effectiveReadHostKey;
  ActiveTransportKind get activeTransport;
  KiteonClient? get client;
  InFlightConnectParams? get inFlightConnectParams;

  int get connectEpoch;
  int get selectEpoch;
  int bumpSelectEpoch();
  int get threadDeleteEpoch;
  int bumpThreadDeleteEpoch();

  String? get selectedThreadId;
  set selectedThreadId(String? value);
  String? get selectedWorkspaceId;
  set selectedWorkspaceId(String? value);

  void setLastError(String? error);
  void safeNotify();
  void scheduleStreamNotify();
  void scheduleCacheSave({String? dirtyThreadId, bool streaming = false});
  void flushPendingNetworkChange();
  void scheduleAutoReconnectIfEligible();

  Future<void> maybeDrainQueue(String threadId);
  Future<bool> reconnectAndSync();
  Future<bool> runAutoReconnect();
  Future<bool> connectSavedHost(HostProfile host);
}

bool isPrivateLanHostUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();
  if (host == 'localhost' ||
      host.endsWith('.local') ||
      host.endsWith('.lan') ||
      !host.contains('.') && !host.contains(':')) {
    return true;
  }
  // IPv6 loopback, link-local (fe80::/10), or unique-local (fc00::/7)
  if (host.contains(':')) {
    return host == '::1' ||
        host.startsWith('fe8') ||
        host.startsWith('fe9') ||
        host.startsWith('fea') ||
        host.startsWith('feb') ||
        host.startsWith('fc') ||
        host.startsWith('fd');
  }
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final o0 = int.tryParse(parts[0]);
  final o1 = int.tryParse(parts[1]);
  final o2 = int.tryParse(parts[2]);
  final o3 = int.tryParse(parts[3]);
  if (o0 == null || o1 == null || o2 == null || o3 == null) return false;
  if (o0 < 0 ||
      o0 > 255 ||
      o1 < 0 ||
      o1 > 255 ||
      o2 < 0 ||
      o2 > 255 ||
      o3 < 0 ||
      o3 > 255) {
    return false;
  }
  if (o0 == 10 || o0 == 127) return true;
  if (o0 == 192 && o1 == 168) return true;
  if (o0 == 172 && o1 >= 16 && o1 <= 31) return true;
  if (o0 == 169 && o1 == 254) return true;
  return false;
}

String? extractConnectorIdFromThreadId(String threadId) {
  if (!threadId.startsWith('kconn::')) return null;
  final rest = threadId.substring('kconn::'.length);
  final sep = rest.indexOf('::');
  if (sep <= 0) return null;
  return rest.substring(0, sep);
}

bool isNonRecoverableConnectError(
  Object err, {
  ActiveTransportKind? transport,
}) {
  if (err is KiteonCryptoException) return true;
  if (err is KiteonClientException) {
    // Transient handshake rate-limiting and relay channel client-limit rejections
    // are reported with UNAUTHORIZED; never permanently halt auto-reconnect for them.
    if (err.code == 'RATE_LIMITED' ||
        err.message.contains('Too many concurrent or frequent handshakes') ||
        err.message.contains('Too many clients connected to relay channel')) {
      return false;
    }
    if (err.code == 'UNAUTHORIZED') {
      if (transport == ActiveTransportKind.relay) {
        // Pre-auth relay rejections occur before daemon identity proof; only
        // halt permanently on authenticated daemon-level auth/pairing/revocation.
        final msg = err.message.toLowerCase();
        return msg.contains('clientid does not match') ||
            msg.contains('not paired') ||
            msg.contains('revoked');
      }
      return true;
    }
    return const {
      'MITM_KEY_MISMATCH',
      'INVALID_SIGNATURE',
      'INVALID_PAIRING_TOKEN',
      'INVALID_URL',
      'UNSUPPORTED_VERSION',
    }.contains(err.code);
  }
  return false;
}

RaceConnectException selectBestRaceError(
  List<({Object err, ActiveTransportKind transport})> errors,
) {
  // 1. Prefer hard security/auth/protocol failures if all paths failed.
  for (final entry in errors) {
    if (isNonRecoverableConnectError(entry.err, transport: entry.transport)) {
      return RaceConnectException(entry.err, entry.transport);
    }
  }
  // 2. Prefer actionable DAEMON_OFFLINE (relay reached, host offline) over LAN timeout/refused.
  for (final entry in errors) {
    if (entry.err is KiteonClientException &&
        (entry.err as KiteonClientException).code == 'DAEMON_OFFLINE') {
      return RaceConnectException(entry.err, entry.transport);
    }
  }
  final first = errors.first;
  return RaceConnectException(first.err, first.transport);
}

bool isCancelledStopReason(String? stopReason) {
  if (stopReason == null) return false;
  final norm = stopReason.trim().toLowerCase();
  return norm == 'cancelled' || norm == 'canceled';
}

List<ThreadSummary> sortThreadsForWorkspace(
  List<ThreadSummary> matching,
  Set<String> unreadIds,
) {
  if (matching.length <= 1) return List.unmodifiable(matching);
  int statusRank(ThreadSummary t) => switch (t.status) {
        'waiting_permission' => 0,
        'running' => 1,
        _ => unreadIds.contains(t.threadId) ? 2 : 3,
      };
  final sorted = List<ThreadSummary>.of(matching)
    ..sort((a, b) {
      final rA = statusRank(a);
      final rB = statusRank(b);
      if (rA != rB) return rA.compareTo(rB);
      final byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return a.threadId.compareTo(b.threadId);
    });
  return List.unmodifiable(sorted);
}

List<String> computeRecentWorkspaces(List<ThreadSummary> threads) {
  final seen = <String>{};
  final out = <String>[];
  for (final t in threads) {
    final path = t.cwd.trim();
    if (path.isEmpty) continue;
    final dedupKey = normalizeWorkspaceKey(path);
    if (dedupKey.isNotEmpty && seen.add(dedupKey)) {
      out.add(path);
      if (out.length >= 8) break;
    }
  }
  return List.unmodifiable(out);
}
