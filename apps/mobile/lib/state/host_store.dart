import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:kiteon_client/kiteon_client.dart';

/// Validates that [raw] is a strict RFC-6455 `ws://` or `wss://` endpoint
/// without embedded credentials, fragments, whitespace/control chars, or
/// out-of-range port numbers (including explicit `:0`).
bool isValidWebSocketUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(trimmed) || trimmed.contains('#')) {
    return false;
  }
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return false;
  if (parsed.scheme != 'ws' && parsed.scheme != 'wss') return false;
  if (parsed.host.isEmpty) return false;
  if (parsed.userInfo.isNotEmpty || parsed.hasFragment) return false;
  if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) return false;

  // Dart's Uri normalizes an explicit ":0" port to hasPort=false/default port
  // and does not reject bare "@" in authority, so validate raw authority directly.
  final schemeEnd = trimmed.indexOf('://');
  if (schemeEnd < 0) return false;
  final afterScheme = trimmed.substring(schemeEnd + 3);
  final authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
  final authority = authorityEnd >= 0 ? afterScheme.substring(0, authorityEnd) : afterScheme;
  if (authority.contains('@')) return false;
  String? rawPort;
  if (authority.startsWith('[')) {
    final closeBracket = authority.indexOf(']');
    if (closeBracket < 0) return false;
    final rest = authority.substring(closeBracket + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return false;
      rawPort = rest.substring(1);
    }
  } else {
    final colonIdx = authority.lastIndexOf(':');
    if (colonIdx >= 0) {
      rawPort = authority.substring(colonIdx + 1);
    }
  }
  if (rawPort != null) {
    if (!RegExp(r'^[0-9]+$').hasMatch(rawPort)) return false;
    final portNum = int.tryParse(rawPort);
    if (portNum == null || portNum <= 0 || portNum > 65535) return false;
  }
  return true;
}

class HostStoreException implements Exception {
  HostStoreException(this.message);

  final String message;

  @override
  String toString() => 'HostStoreException: $message';
}

abstract class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  FlutterSecureKeyValueStore([FlutterSecureStorage? storage])
      : _storage = storage ??
            const FlutterSecureStorage(
              iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
            );

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) => _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class InMemoryKeyValueStore implements SecureKeyValueStore {
  final Map<String, String> _data = {};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async => _data[key] = value;

  @override
  Future<void> delete(String key) async => _data.remove(key);
}

@immutable
class DeviceIdentityRecord {
  const DeviceIdentityRecord({
    required this.clientId,
    required this.keyPair,
  });

  final String clientId;
  final RawKeyPair keyPair;
}

/// Persisted paired daemon profile. Never stores one-time pairing tokens.
@immutable
class HostProfile {
  const HostProfile({
    required this.daemonId,
    required this.daemonName,
    required this.url,
    required this.daemonIdentityPub,
    required this.addedAt,
    this.relayUrl,
  });

  final String daemonId;
  final String daemonName;
  final String url;
  final String daemonIdentityPub;
  final int addedAt;
  final String? relayUrl;

  Map<String, Object?> toJson() => {
        'daemonId': daemonId,
        'daemonName': daemonName,
        'url': url,
        'daemonIdentityPub': daemonIdentityPub,
        'addedAt': addedAt,
        if (relayUrl != null && relayUrl!.trim().isNotEmpty) 'relayUrl': relayUrl!.trim(),
      };

  factory HostProfile.fromJson(Map<String, Object?> json) {
    final rawRelay = (json['relayUrl'] as String?)?.trim();
    return HostProfile(
      daemonId: json['daemonId'] as String? ?? '',
      daemonName: json['daemonName'] as String? ?? 'Kiteon Host',
      url: json['url'] as String? ?? '',
      daemonIdentityPub: json['daemonIdentityPub'] as String? ?? '',
      addedAt: (json['addedAt'] as num?)?.toInt() ?? 0,
      relayUrl: (rawRelay != null && rawRelay.isNotEmpty) ? rawRelay : null,
    );
  }
}

class HostStore {
  HostStore(this._kv);

  static const String _identityKey = 'kiteon.device_identity.v1';
  static const String _hostsKey = 'kiteon.paired_hosts.v1';

  final SecureKeyValueStore _kv;
  Future<void> _hostsWriteQueue = Future<void>.value();

  Future<T> _serializedHostsOp<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _hostsWriteQueue = _hostsWriteQueue.then((_) async {
      try {
        completer.complete(await fn());
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    return completer.future;
  }

  /// Loads the local Ed25519 identity or generates a new one ONLY when storage is empty.
  /// Never silently overwrites an existing corrupted record.
  Future<DeviceIdentityRecord> loadOrCreateIdentity() async {
    final raw = await _kv.read(_identityKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<Object?, Object?>) {
          throw HostStoreException('Stored device identity is not a JSON object');
        }
        final clientId = decoded['clientId'];
        final seedStr = decoded['seed'];
        if (clientId is! String || clientId.isEmpty || seedStr is! String || seedStr.isEmpty) {
          throw HostStoreException('Stored device identity is missing required fields');
        }
        final seed = fromBase64Url(seedStr, expectedBytes: kiteonKeyBytes);
        final pubStr = decoded['pub'];
        if (pubStr != null) {
          if (pubStr is! String || pubStr.isEmpty) {
            throw HostStoreException('Stored device identity has invalid public key');
          }
          final pub = fromBase64Url(pubStr, expectedBytes: kiteonKeyBytes);
          return DeviceIdentityRecord(
            clientId: clientId,
            keyPair: RawKeyPair(publicKey: pub, privateKey: seed),
          );
        }
        final kp = await ed25519KeyPairFromSeed(seed);
        // Backfill cached public key best-effort so future cold boots skip Ed25519 derivation.
        unawaited(
          _kv
              .write(
                _identityKey,
                jsonEncode({
                  'clientId': clientId,
                  'seed': kp.privateKeyBase64Url,
                  'pub': kp.publicKeyBase64Url,
                }),
              )
              .catchError((Object _) {}),
        );
        return DeviceIdentityRecord(clientId: clientId, keyPair: kp);
      } catch (err) {
        if (err is HostStoreException) rethrow;
        throw HostStoreException('Stored device identity is corrupted and was not overwritten: $err');
      }
    }

    final kp = await generateIdentityKeyPair();
    final idSuffix = toBase64Url(randomBytes(6));
    final clientId = 'mobile_$idSuffix';
    await _kv.write(
      _identityKey,
      jsonEncode({
        'clientId': clientId,
        'seed': kp.privateKeyBase64Url,
        'pub': kp.publicKeyBase64Url,
      }),
    );
    return DeviceIdentityRecord(clientId: clientId, keyPair: kp);
  }

  Future<({List<HostProfile> hosts, List<Object?> unparsedRaw})>
      _loadHostsWithPreservedRaw() async {
    final raw = await _kv.read(_hostsKey);
    if (raw == null || raw.isEmpty) {
      return (hosts: const <HostProfile>[], unparsedRaw: const <Object?>[]);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        throw HostStoreException('Stored paired hosts entry is not a JSON list');
      }
      final hosts = <HostProfile>[];
      final unparsedRaw = <Object?>[];
      for (final item in decoded) {
        if (item is! Map<Object?, Object?>) {
          unparsedRaw.add(item);
          continue;
        }
        final map = item.map((k, v) => MapEntry(k.toString(), v));
        final profile = HostProfile.fromJson(map);
        if (profile.daemonId.isNotEmpty &&
            profile.url.isNotEmpty &&
            profile.daemonIdentityPub.isNotEmpty) {
          hosts.add(profile);
        } else {
          unparsedRaw.add(map);
        }
      }
      return (
        hosts: List<HostProfile>.unmodifiable(hosts),
        unparsedRaw: List<Object?>.unmodifiable(unparsedRaw),
      );
    } catch (err) {
      if (err is HostStoreException) rethrow;
      throw HostStoreException('Stored paired hosts list is corrupted and was not overwritten: $err');
    }
  }

  static bool _matchesRawHostPub(Object? raw, String daemonIdentityPub) {
    return raw is Map && raw['daemonIdentityPub'] == daemonIdentityPub;
  }

  /// Loads saved host profiles. Throws [HostStoreException] instead of silently returning empty
  /// when stored data is corrupted, preventing subsequent writes from wiping saved hosts.
  Future<List<HostProfile>> loadHosts() async {
    final loaded = await _loadHostsWithPreservedRaw();
    return loaded.hosts;
  }

  Future<List<HostProfile>> saveHost(HostProfile profile) {
    return _serializedHostsOp(() async {
      final loaded = await _loadHostsWithPreservedRaw();
      final updated = <HostProfile>[
        profile,
        ...loaded.hosts.where((h) => h.daemonIdentityPub != profile.daemonIdentityPub),
      ];
      final preservedUnparsed = loaded.unparsedRaw
          .where((item) => !_matchesRawHostPub(item, profile.daemonIdentityPub));
      await _kv.write(
        _hostsKey,
        jsonEncode([
          ...updated.map((h) => h.toJson()),
          ...preservedUnparsed,
        ]),
      );
      return updated;
    });
  }

  /// Updates an existing paired host's display name, LAN WebSocket URL, and/or
  /// optional Blind Relay URL in place while strictly preserving its pinned
  /// [daemonIdentityPub] and [daemonId].
  ///
  /// When [relayUrl] is omitted (`null`), the existing relay URL is preserved;
  /// pass an empty string (`''`) to clear a configured relay URL.
  Future<List<HostProfile>> updateHost({
    required String daemonIdentityPub,
    required String daemonName,
    required String url,
    String? relayUrl,
  }) {
    return _serializedHostsOp(() async {
      final rawName = daemonName.trim();
      final trimmedName = rawName.length > 80 ? rawName.substring(0, 80).trim() : rawName;
      final trimmedUrl = url.trim();
      if (!isValidWebSocketUrl(trimmedUrl)) {
        throw HostStoreException('Invalid WebSocket URL (must use ws:// or wss://)');
      }
      final trimmedRelay = relayUrl?.trim();
      if (trimmedRelay != null && trimmedRelay.isNotEmpty && !isValidWebSocketUrl(trimmedRelay)) {
        throw HostStoreException('Invalid Relay WebSocket URL (must use ws:// or wss://)');
      }
      final loaded = await _loadHostsWithPreservedRaw();
      var found = false;
      final updated = loaded.hosts.map((h) {
        if (h.daemonIdentityPub != daemonIdentityPub) return h;
        found = true;
        final nextRelay = trimmedRelay == null ? h.relayUrl : (trimmedRelay.isEmpty ? null : trimmedRelay);
        return HostProfile(
          daemonId: h.daemonId,
          daemonName: trimmedName.isNotEmpty ? trimmedName : h.daemonName,
          url: trimmedUrl,
          daemonIdentityPub: h.daemonIdentityPub,
          addedAt: h.addedAt,
          relayUrl: nextRelay,
        );
      }).toList(growable: false);
      if (!found) {
        throw HostStoreException('Paired host not found');
      }
      await _kv.write(
        _hostsKey,
        jsonEncode([
          ...updated.map((h) => h.toJson()),
          ...loaded.unparsedRaw,
        ]),
      );
      return updated;
    });
  }

  Future<List<HostProfile>> removeHost(String daemonIdentityPub) {
    return _serializedHostsOp(() async {
      final loaded = await _loadHostsWithPreservedRaw();
      final updated = loaded.hosts
          .where((h) => h.daemonIdentityPub != daemonIdentityPub)
          .toList(growable: false);
      final preservedUnparsed = loaded.unparsedRaw
          .where((item) => !_matchesRawHostPub(item, daemonIdentityPub));
      await _kv.write(
        _hostsKey,
        jsonEncode([
          ...updated.map((h) => h.toJson()),
          ...preservedUnparsed,
        ]),
      );
      return updated;
    });
  }
}
