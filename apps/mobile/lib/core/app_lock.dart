import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../state/host_store.dart';

const String _kAppLockKey = 'kiteon_app_lock_v1';
const int _kPinHashRounds = 10000;
const int _kMaxFailedAttempts = 5;
const Duration _kLockCooldown = Duration(seconds: 30);

final RegExp _kPinFormatRe = RegExp(r'^\d{4,8}$');

enum PinUnlockStatus {
  unlocked,
  invalidPin,
  cooldownActive,
  notConfigured,
}

/// Optional on-device PIN lock storing salted, iterated HMAC-SHA256 digests and
/// rate-limit state in [SecureKeyValueStore] (OS Keychain / Keystore, excluded
/// from OS cloud and D2D backups).
class AppLockController extends ChangeNotifier {
  AppLockController(
    this._secureStore, {
    DateTime Function()? clock,
    Duration backgroundRelockGrace = const Duration(seconds: 30),
  })  : _clock = clock ?? DateTime.now,
        _backgroundRelockGrace = backgroundRelockGrace;

  final SecureKeyValueStore _secureStore;
  final DateTime Function() _clock;
  final Duration _backgroundRelockGrace;

  bool _loaded = false;
  bool _enabled = false;
  bool _locked = false;
  Uint8List? _salt;
  Uint8List? _digest;
  int _rounds = _kPinHashRounds;

  int _failedAttempts = 0;
  DateTime? _cooldownUntil;
  DateTime? _backgroundedAt;
  bool _disposed = false;

  bool get isLoaded => _loaded;
  bool get isEnabled => _enabled;
  bool get isLocked => _enabled && _locked;
  int get failedAttempts => _failedAttempts;

  Duration get remainingCooldown {
    final until = _cooldownUntil;
    if (until == null) return Duration.zero;
    final diff = until.difference(_clock());
    return diff.isNegative ? Duration.zero : diff;
  }

  bool get isInCooldown => remainingCooldown > Duration.zero;

  static bool isValidPinFormat(String pin) => _kPinFormatRe.hasMatch(pin);

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  static Uint8List _deriveDigest(String pin, Uint8List salt, int rounds) {
    final pinBytes = utf8.encode(pin);
    final hmac = Hmac(sha256, pinBytes);
    var cur = Uint8List.fromList(hmac.convert(<int>[...salt, 0, 0, 0, 1]).bytes);
    for (var i = 1; i < rounds; i++) {
      cur = Uint8List.fromList(hmac.convert(<int>[...cur, ...salt]).bytes);
    }
    return cur;
  }

  Future<void> _persistRecord() async {
    final salt = _salt;
    final digest = _digest;
    if (!_enabled || salt == null || digest == null) return;
    try {
      await _secureStore.write(
        _kAppLockKey,
        jsonEncode({
          'v': 1,
          'rounds': _rounds,
          'salt': toBase64Url(salt),
          'digest': toBase64Url(digest),
          'failedAttempts': _failedAttempts,
          if (_cooldownUntil != null) 'cooldownUntilMs': _cooldownUntil!.millisecondsSinceEpoch,
        }),
      );
    } catch (_) {
      // Best-effort persistence on transient keychain error; in-memory state remains authoritative.
    }
  }

  Future<void> load() async {
    try {
      final raw = await _secureStore.read(_kAppLockKey);
      if (raw == null || raw.isEmpty) {
        _enabled = false;
        _locked = false;
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) {
        _enabled = false;
        _locked = false;
        return;
      }
      final saltStr = decoded['salt'];
      final digestStr = decoded['digest'];
      final rounds = decoded['rounds'];
      if (saltStr is! String || digestStr is! String) {
        _enabled = false;
        _locked = false;
        return;
      }
      _salt = fromBase64Url(saltStr, expectedBytes: 16);
      _digest = fromBase64Url(digestStr, expectedBytes: 32);
      _rounds = (rounds is int && rounds >= 1000 && rounds <= 200000) ? rounds : _kPinHashRounds;
      final savedFails = decoded['failedAttempts'];
      _failedAttempts = (savedFails is int && savedFails >= 0 && savedFails < _kMaxFailedAttempts)
          ? savedFails
          : 0;
      final cooldownMs = decoded['cooldownUntilMs'];
      if (cooldownMs is int && cooldownMs > 0) {
        final candidate = DateTime.fromMillisecondsSinceEpoch(cooldownMs);
        _cooldownUntil = candidate.isAfter(_clock()) ? candidate : null;
      } else {
        _cooldownUntil = null;
      }
      _enabled = true;
      _locked = true; // Require PIN on cold launch whenever enabled
    } catch (_) {
      // Fail-safe: never hang cold boot or wipe a temporarily unreadable keychain record.
      _enabled = false;
      _locked = false;
    } finally {
      _loaded = true;
      _safeNotify();
    }
  }

  Future<bool> enablePin(String pin) async {
    if (!isValidPinFormat(pin)) return false;
    final salt = randomBytes(16);
    final digest = _deriveDigest(pin, salt, _kPinHashRounds);
    _salt = salt;
    _digest = digest;
    _rounds = _kPinHashRounds;
    _enabled = true;
    _locked = false;
    _failedAttempts = 0;
    _cooldownUntil = null;
    await _persistRecord();
    _safeNotify();
    return true;
  }

  Future<bool> disablePin(String currentPin) async {
    if (!_enabled) return true;
    final status = verifyAndUnlock(currentPin);
    if (status != PinUnlockStatus.unlocked) return false;
    await _secureStore.delete(_kAppLockKey);
    _enabled = false;
    _locked = false;
    _salt = null;
    _digest = null;
    _failedAttempts = 0;
    _cooldownUntil = null;
    _safeNotify();
    return true;
  }

  Future<bool> changePin(String currentPin, String newPin) async {
    if (!_enabled || !isValidPinFormat(newPin)) return false;
    final status = verifyAndUnlock(currentPin);
    if (status != PinUnlockStatus.unlocked) return false;
    return enablePin(newPin);
  }

  PinUnlockStatus verifyAndUnlock(String candidatePin) {
    if (!_enabled || _salt == null || _digest == null) {
      return PinUnlockStatus.notConfigured;
    }
    if (isInCooldown) {
      _safeNotify();
      return PinUnlockStatus.cooldownActive;
    }
    if (!isValidPinFormat(candidatePin)) {
      return _recordFailure();
    }
    final computed = _deriveDigest(candidatePin, _salt!, _rounds);
    if (timingSafeEqualBytes(computed, _digest!)) {
      final hadPenalty = _failedAttempts > 0 || _cooldownUntil != null;
      _locked = false;
      _failedAttempts = 0;
      _cooldownUntil = null;
      if (hadPenalty) {
        unawaited(_persistRecord());
      }
      _safeNotify();
      return PinUnlockStatus.unlocked;
    }
    return _recordFailure();
  }

  PinUnlockStatus _recordFailure() {
    _failedAttempts += 1;
    if (_failedAttempts >= _kMaxFailedAttempts) {
      _cooldownUntil = _clock().add(_kLockCooldown);
      _failedAttempts = 0;
      unawaited(_persistRecord());
      _safeNotify();
      return PinUnlockStatus.cooldownActive;
    }
    unawaited(_persistRecord());
    _safeNotify();
    return PinUnlockStatus.invalidPin;
  }

  void lockNow() {
    if (!_enabled || _locked) return;
    _locked = true;
    _safeNotify();
  }

  void onAppBackgrounded() {
    if (!_enabled) return;
    _backgroundedAt ??= _clock();
  }

  void onAppResumed() {
    if (!_enabled) {
      _backgroundedAt = null;
      return;
    }
    final bgAt = _backgroundedAt;
    _backgroundedAt = null;
    if (bgAt != null && _clock().difference(bgAt) >= _backgroundRelockGrace) {
      _locked = true;
      _safeNotify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
