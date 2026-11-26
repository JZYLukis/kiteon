import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:kiteon_client/kiteon_client.dart';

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
  });

  final String daemonId;
  final String daemonName;
  final String url;
  final String daemonIdentityPub;
  final int addedAt;

  Map<String, Object?> toJson() => {
        'daemonId': daemonId,
        'daemonName': daemonName,
        'url': url,
        'daemonIdentityPub': daemonIdentityPub,
        'addedAt': addedAt,
      };

  factory HostProfile.fromJson(Map<String, Object?> json) {
    return HostProfile(
      daemonId: json['daemonId'] as String? ?? '',
      daemonName: json['daemonName'] as String? ?? 'Kiteon Host',
      url: json['url'] as String? ?? '',
      daemonIdentityPub: json['daemonIdentityPub'] as String? ?? '',
      addedAt: (json['addedAt'] as num?)?.toInt() ?? 0,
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
        final kp = await ed25519KeyPairFromSeed(seed);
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
      jsonEncode({'clientId': clientId, 'seed': kp.privateKeyBase64Url}),
    );
    return DeviceIdentityRecord(clientId: clientId, keyPair: kp);
  }

  /// Loads saved host profiles. Throws [HostStoreException] instead of silently returning empty
  /// when stored data is corrupted, preventing subsequent writes from wiping saved hosts.
  Future<List<HostProfile>> loadHosts() async {
    final raw = await _kv.read(_hostsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        throw HostStoreException('Stored paired hosts entry is not a JSON list');
      }
      return decoded
          .whereType<Map<Object?, Object?>>()
          .map((m) => HostProfile.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
          .where((h) => h.daemonId.isNotEmpty && h.url.isNotEmpty && h.daemonIdentityPub.isNotEmpty)
          .toList(growable: false);
    } catch (err) {
      if (err is HostStoreException) rethrow;
      throw HostStoreException('Stored paired hosts list is corrupted and was not overwritten: $err');
    }
  }

  Future<List<HostProfile>> saveHost(HostProfile profile) {
    return _serializedHostsOp(() async {
      final existing = await loadHosts();
      final updated = <HostProfile>[
        profile,
        ...existing.where((h) => h.daemonIdentityPub != profile.daemonIdentityPub),
      ];
      await _kv.write(_hostsKey, jsonEncode(updated.map((h) => h.toJson()).toList()));
      return updated;
    });
  }

  Future<List<HostProfile>> removeHost(String daemonIdentityPub) {
    return _serializedHostsOp(() async {
      final existing = await loadHosts();
      final updated = existing.where((h) => h.daemonIdentityPub != daemonIdentityPub).toList(growable: false);
      await _kv.write(_hostsKey, jsonEncode(updated.map((h) => h.toJson()).toList()));
      return updated;
    });
  }
}
