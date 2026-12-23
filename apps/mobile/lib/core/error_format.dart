import 'l10n.dart';

/// Translates raw protocol/socket exception strings into concise,
/// human-friendly bilingual messages without exposing raw stack noise.
String formatUserFriendlyError(String raw, KiteonStrings s) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return s.unknownError;

  // Match handshake rate-limiting before generic UNAUTHORIZED (daemon emits
  // UNAUTHORIZED with a rate-limit message to avoid leaking auth state).
  if (trimmed.contains('Too many concurrent or frequent handshakes') ||
      trimmed.contains('RATE_LIMITED') ||
      trimmed.contains('PAIRING_LOCKED')) {
    return s.errRateLimited;
  }
  if (trimmed.contains('MITM_KEY_MISMATCH') || trimmed.contains('public key mismatch')) {
    return s.errMitmMismatch;
  }
  if (trimmed.contains('INVALID_PAIRING_TOKEN')) {
    return s.errInvalidPairingToken;
  }
  if (trimmed.contains('UNSUPPORTED_VERSION')) {
    return s.errUnsupportedVersion;
  }
  if (trimmed.contains('INVALID_URL') || trimmed.contains('Invalid WebSocket URL')) {
    return s.invalidHostUrlError;
  }
  if (trimmed.contains('DAEMON_OFFLINE')) {
    return s.errDaemonOffline;
  }
  if (trimmed.contains('UNAUTHORIZED') || trimmed.contains('INVALID_SIGNATURE')) {
    return s.errUnauthorized;
  }
  if (trimmed.contains('CONNECT_TIMEOUT') || trimmed.contains('HANDSHAKE_TIMEOUT')) {
    return s.errConnectTimeout;
  }
  if (trimmed.contains('TIMEOUT') || trimmed.toLowerCase().contains('timed out')) {
    return s.errRequestTimeout;
  }
  if (trimmed.contains('HandshakeException') ||
      trimmed.contains('TlsException') ||
      trimmed.contains('CERTIFICATE_VERIFY_FAILED')) {
    return s.errTlsHandshake;
  }
  if (trimmed.contains('CONNECT_FAILED') ||
      trimmed.contains('CLOSED_EARLY') ||
      trimmed.contains('STREAM_ERROR') ||
      trimmed.contains('SocketException') ||
      trimmed.contains('Connection refused') ||
      trimmed.contains('Failed host lookup')) {
    return s.errHostUnreachable;
  }
  if (trimmed.contains('TURN_IN_PROGRESS') ||
      trimmed.contains('Cannot switch engine while a turn is in progress')) {
    return s.engineBusyHint;
  }
  if (trimmed.contains('THREAD_NOT_FOUND')) {
    return s.errThreadNotFound;
  }
  if (trimmed.contains('WORKSPACE_NOT_FOUND')) {
    return s.errWorkspaceNotFound;
  }
  if (trimmed.contains('UNSUPPORTED_BY_BACKEND')) {
    return s.errUnsupportedByBackend;
  }
  if (trimmed.contains('CONNECTOR_OFFLINE')) {
    return s.errConnectorOffline;
  }
  if (trimmed.contains('UNSUPPORTED_IN_BRIDGE')) {
    return s.errUnsupportedInBridge;
  }
  if (trimmed.contains('ORCA_UNPAIRED')) {
    return s.errOrcaUnpaired;
  }
  if (trimmed.contains('ORCA_RECONNECTING')) {
    return s.errOrcaReconnecting;
  }
  if (trimmed.contains('RPC_TIMEOUT')) {
    return s.errRpcTimeout;
  }
  if (trimmed.contains('QUEUE_EDIT_CONFLICT')) {
    return s.errQueueEditConflict;
  }
  if (trimmed.contains('QUEUE_NOT_EDITABLE')) {
    return s.errQueueNotEditable;
  }
  if (trimmed.contains('QUEUE_ITEM_NOT_FOUND')) {
    return s.errQueueItemNotFound;
  }
  if (trimmed.contains('QUEUE_ITEM_ALREADY_SENT')) {
    return s.errQueueItemAlreadySent;
  }
  if (trimmed.contains('QUEUE_MOVE_STALE')) {
    return s.errQueueMoveStale;
  }
  final lower = trimmed.toLowerCase();
  if (trimmed.contains('QUEUE_REFUSED')) {
    if (lower.contains('conflict') ||
        lower.contains('stale_version') ||
        lower.contains('queue item changed on desktop')) {
      return s.errQueueConflict;
    }
    return s.errQueueRefused;
  }
  if (trimmed.contains('PERMISSION_STALE')) {
    return s.errPermissionStale;
  }
  if (trimmed.contains('ORCA_MUTATION_REFUSED')) {
    return s.errOrcaMutationRefused;
  }
  if (lower.contains('queue_conflict') ||
      lower.contains('stale_version') ||
      lower == 'conflict' ||
      RegExp(r'\bconflict\b').hasMatch(lower) ||
      lower.contains('queue item changed on desktop')) {
    return s.errQueueConflict;
  }
  if (trimmed.contains('INVALID_WORKSPACE')) {
    return s.errInvalidWorkspace;
  }
  if (trimmed.contains('CREATE_WORKSPACE_FAILED')) {
    return s.errCreateWorkspaceFailed;
  }
  if (trimmed.contains('RENAME_WORKSPACE_FAILED')) {
    return s.errRenameWorkspaceFailed;
  }
  if (trimmed.contains('ARCHIVE_WORKSPACE_FAILED')) {
    return s.errArchiveWorkspaceFailed;
  }
  if (trimmed.contains('INVALID_TITLE')) {
    return trimmed.toLowerCase().contains('workspace')
        ? s.errInvalidWorkspaceTitle
        : s.errInvalidThreadTitle;
  }
  if (trimmed.contains('Not connected to host') ||
      trimmed.contains('NOT_CONNECTED') ||
      trimmed.contains('DISCONNECTED')) {
    return s.notConnectedError;
  }
  if (trimmed.contains('KiteonCryptoException')) {
    if (trimmed.contains('Frame counter') ||
        trimmed.contains('GCM') ||
        trimmed.contains('Ciphertext') ||
        trimmed.contains('Decrypted payload') ||
        trimmed.contains('rekey') ||
        trimmed.contains('SecretBox') ||
        trimmed.contains('encrypted envelope')) {
      return s.errEncryptedSessionFailed;
    }
    return s.errInvalidPairingUri;
  }

  // Strip wrapper class prefixes safely without corrupting unrelated trailing ')'.
  var cleaned = trimmed.split(RegExp(r'\r?\n')).firstWhere(
        (line) => line.trim().isNotEmpty,
        orElse: () => trimmed,
      ).trim();
  final wrappedClientErr = RegExp(r'^KiteonClientException\([^:]+:\s*(.*)\)$').firstMatch(cleaned);
  if (wrappedClientErr != null) {
    cleaned = wrappedClientErr.group(1)!.trim();
  } else {
    cleaned = cleaned
        .replaceFirst(RegExp(r'^(KiteonClientException|HostStoreException|FormatException|Exception):\s*'), '')
        .trim();
  }
  if (cleaned.isEmpty) return s.unknownError;
  if (cleaned.length > 180) {
    return '${cleaned.substring(0, 179).trimRight()}…';
  }
  return cleaned;
}
