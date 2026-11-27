import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../state/file_kv_store.dart';
import '../state/host_store.dart';

const String _kAppLockKey = 'kiteon_app_lock_v1';
const String _kAppLockHintKey = 'app_lock_configured_hint_v1';
const int _kPinHashRounds = 10000;
const int _kMaxFailedAttempts = 5;
const Duration _kLockCooldown = Duration(seconds: 30);
const MethodChannel _kSecurityChannel = MethodChannel('dev.kiteon/security');

final RegExp _kPinFormatRe = RegExp(r'^\d{4,8}$');

enum PinUnlockStatus {
  unlocked,
  invalidPin,
  cooldownActive,
  notConfigured,
}

typedef ScreenSecurityCallback = void Function(bool secure);

void _defaultSetScreenSecure(bool secure) {
  unawaited(
    _kSecurityChannel
        .invokeMethod<void>('setScreenSecure', {'secure': secure})
        .catchError((Object _) {}),
  );
}

/// Optional on-device PIN lock storing salted, iterated HMAC-SHA256 digests and
/// rate-limit state in [SecureKeyValueStore] (OS Keychain / Keystore, excluded
/// from OS cloud and D2D backups).
///
/// Security invariants:
/// - Fails CLOSED if a configured/corrupt secure record cannot be read (exposes
///   [hasLoadError] + retry via [load] instead of unlocking silently).
/// - Propagates write failures in [enablePin] so the app never claims PIN lock
///   is active when persistence failed.
/// - Clamps persisted cooldown deadlines to `<= 30s` to protect against backward
///   wall-clock skew.
/// - Coordinates native Android `FLAG_SECURE` & iOS app-switcher privacy cover.
class AppLockController extends ChangeNotifier {
  AppLockController(
    this._secureStore, {
    LocalBlobStore? hintStore,
    DateTime Function()? clock,
    Duration Function()? monotonicClock,
    Duration backgroundRelockGrace = const Duration(seconds: 30),
    ScreenSecurityCallback? onScreenSecurityChanged,
  })  : _hintStore = hintStore,
        _clock = clock ?? DateTime.now,
        _customClock = clock != null,
        _monotonicClock = monotonicClock,
        _backgroundRelockGrace = backgroundRelockGrace,
        _onScreenSecurityChanged = onScreenSecurityChanged ?? _defaultSetScreenSecure {
    if (!_customClock && _monotonicClock == null) {
      _monoWatch.start();
    }
  }

  final SecureKeyValueStore _secureStore;
  final LocalBlobStore? _hintStore;
  final DateTime Function() _clock;
  final bool _customClock;
  final Duration Function()? _monotonicClock;
  final Stopwatch _monoWatch = Stopwatch();
  final Duration _backgroundRelockGrace;
  final ScreenSecurityCallback _onScreenSecurityChanged;

  bool _loaded = false;
  bool _enabled = false;
  bool _locked = false;
  bool _loadError = false;
  bool _obscuredForInactive = false;
  Uint8List? _salt;
  Uint8List? _digest;
  int _rounds = _kPinHashRounds;

  int _failedAttempts = 0;
  DateTime? _cooldownUntilWall;
  Duration? _cooldownUntilMono;
  Duration? _backgroundedMono;
  Future<void> _persistQueue = Future<void>.value();
  bool _disposed = false;

  Duration _monoNow() {
    final injected = _monotonicClock;
    if (injected != null) return injected();
    if (_customClock) return Duration(milliseconds: _clock().millisecondsSinceEpoch);
    return _monoWatch.elapsed;
  }

  /// Resolves when all queued secure-storage persistence writes have settled.
  Future<void> get pendingPersist => _persistQueue;

  bool get isLoaded => _loaded;
  bool get isEnabled => _enabled;
  bool get isLocked => _enabled && _locked;
  bool get hasLoadError => _loadError;
  bool get shouldObscureContent => isLocked || (_enabled && _obscuredForInactive);
  int get failedAttempts => _failedAttempts;

  Duration get remainingCooldown {
    final monoEnd = _cooldownUntilMono;
    if (monoEnd == null) return Duration.zero;
    final diff = monoEnd - _monoNow();
    if (diff <= Duration.zero) {
      return Duration.zero;
    }
    return diff > _kLockCooldown ? _kLockCooldown : diff;
  }

  bool get isInCooldown => remainingCooldown > Duration.zero;

  static bool isValidPinFormat(String pin) => _kPinFormatRe.hasMatch(pin);

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _syncNativeScreenSecure() {
    _onScreenSecurityChanged(_enabled);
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

  Future<bool> _persistRecord({bool throwOnError = false}) {
    final salt = _salt;
    final digest = _digest;
    if (!_enabled || salt == null || digest == null) return Future<bool>.value(false);
    final payload = jsonEncode({
      'v': 1,
      'rounds': _rounds,
      'salt': toBase64Url(salt),
      'digest': toBase64Url(digest),
      'failedAttempts': _failedAttempts,
      if (_cooldownUntilWall != null) 'cooldownUntilMs': _cooldownUntilWall!.millisecondsSinceEpoch,
    });
    final completer = Completer<bool>();
    _persistQueue = _persistQueue.then((_) async {
      try {
        await _secureStore.write(_kAppLockKey, payload);
        completer.complete(true);
      } catch (err, st) {
        if (throwOnError) {
          completer.completeError(err, st);
        } else {
          completer.complete(false);
        }
      }
    });
    return completer.future;
  }

  Future<bool> _readConfiguredHint() async {
    try {
      return (await _hintStore?.read(_kAppLockHintKey)) == '1';
    } catch (_) {
      return false;
    }
  }

  Future<void> _writeConfiguredHint(bool configured) async {
    try {
      if (configured) {
        await _hintStore?.write(_kAppLockHintKey, '1');
      } else {
        await _hintStore?.delete(_kAppLockHintKey);
      }
    } catch (_) {
      // Non-fatal hint write
    }
  }

  Future<void> load() async {
    final hintEnabled = await _readConfiguredHint();
    try {
      final raw = await _secureStore.read(_kAppLockKey);
      if (raw == null || raw.isEmpty) {
        if (hintEnabled) {
          // Hint indicates PIN lock was enabled, but secure record is missing/unreadable -> fail closed
          _enabled = true;
          _locked = true;
          _loadError = true;
        } else {
          _enabled = false;
          _locked = false;
          _loadError = false;
        }
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) {
        _enabled = true;
        _locked = true;
        _loadError = true;
        return;
      }
      final saltStr = decoded['salt'];
      final digestStr = decoded['digest'];
      final rounds = decoded['rounds'];
      if (saltStr is! String || digestStr is! String) {
        _enabled = true;
        _locked = true;
        _loadError = true;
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
        final now = _clock();
        final candidate = DateTime.fromMillisecondsSinceEpoch(cooldownMs);
        final maxAllowed = now.add(_kLockCooldown);
        if (candidate.isAfter(now)) {
          final clamped = candidate.isAfter(maxAllowed) ? maxAllowed : candidate;
          _cooldownUntilWall = clamped;
          _cooldownUntilMono = _monoNow() + clamped.difference(now);
        } else {
          _cooldownUntilWall = null;
          _cooldownUntilMono = null;
        }
      } else {
        _cooldownUntilWall = null;
        _cooldownUntilMono = null;
      }
      _enabled = true;
      _locked = true; // Require PIN on cold launch whenever enabled
      _loadError = false;
      unawaited(_writeConfiguredHint(true));
    } catch (_) {
      if (hintEnabled) {
        // Configured PIN lock MUST fail closed on transient Keychain/Keystore read error
        _enabled = true;
        _locked = true;
        _loadError = true;
      } else {
        // Unconfigured fresh install must not hang cold boot if keystore throws
        _enabled = false;
        _locked = false;
        _loadError = false;
      }
    } finally {
      _loaded = true;
      _syncNativeScreenSecure();
      _safeNotify();
    }
  }

  Future<bool> enablePin(String pin) async {
    if (!isValidPinFormat(pin)) return false;
    final salt = randomBytes(16);
    final digest = _deriveDigest(pin, salt, _kPinHashRounds);
    final prevSalt = _salt;
    final prevDigest = _digest;
    final prevRounds = _rounds;
    final prevEnabled = _enabled;
    final prevLocked = _locked;
    final prevLoadError = _loadError;

    _salt = salt;
    _digest = digest;
    _rounds = _kPinHashRounds;
    _enabled = true;
    _locked = false;
    _loadError = false;
    _failedAttempts = 0;
    _cooldownUntilWall = null;
    _cooldownUntilMono = null;
    try {
      await _persistRecord(throwOnError: true);
    } catch (_) {
      // Roll back in-memory state if secure storage rejected the write
      _salt = prevSalt;
      _digest = prevDigest;
      _rounds = prevRounds;
      _enabled = prevEnabled;
      _locked = prevLocked;
      _loadError = prevLoadError;
      _safeNotify();
      return false;
    }
    await _writeConfiguredHint(true);
    _syncNativeScreenSecure();
    _safeNotify();
    return true;
  }

  Future<bool> disablePin(String currentPin) async {
    if (!_enabled) return true;
    final status = verifyAndUnlock(currentPin);
    if (status != PinUnlockStatus.unlocked) {
      await _persistQueue;
      return false;
    }
    await _persistQueue;
    // Clear the fail-closed hint BEFORE deleting the secure record so a crash
    // or failure between the two calls can never brick the app into permanent lockout.
    await _writeConfiguredHint(false);
    try {
      await _secureStore.delete(_kAppLockKey);
    } catch (_) {
      // Restore hint if secure-store deletion failed so fail-closed remains intact.
      await _writeConfiguredHint(true);
      return false;
    }
    _enabled = false;
    _locked = false;
    _loadError = false;
    _obscuredForInactive = false;
    _salt = null;
    _digest = null;
    _failedAttempts = 0;
    _cooldownUntilWall = null;
    _cooldownUntilMono = null;
    _backgroundedMono = null;
    _syncNativeScreenSecure();
    _safeNotify();
    return true;
  }

  Future<bool> changePin(String currentPin, String newPin) async {
    if (!_enabled || !isValidPinFormat(newPin)) return false;
    final status = verifyAndUnlock(currentPin);
    if (status != PinUnlockStatus.unlocked) {
      await _persistQueue;
      return false;
    }
    return enablePin(newPin);
  }

  PinUnlockStatus verifyAndUnlock(String candidatePin) {
    if (!_enabled || _loadError || _salt == null || _digest == null) {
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
      final hadPenalty = _failedAttempts > 0 || _cooldownUntilMono != null || _cooldownUntilWall != null;
      _locked = false;
      _obscuredForInactive = false;
      _failedAttempts = 0;
      _cooldownUntilWall = null;
      _cooldownUntilMono = null;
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
      _cooldownUntilWall = _clock().add(_kLockCooldown);
      _cooldownUntilMono = _monoNow() + _kLockCooldown;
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

  void onAppInactive() {
    if (!_enabled || _obscuredForInactive) return;
    _obscuredForInactive = true;
    _safeNotify();
  }

  void onAppBackgrounded() {
    if (!_enabled) return;
    _obscuredForInactive = true;
    _backgroundedMono ??= _monoNow();
    _safeNotify();
  }

  void onAppResumed() {
    final wasObscured = _obscuredForInactive;
    _obscuredForInactive = false;
    if (!_enabled) {
      _backgroundedMono = null;
      if (wasObscured) _safeNotify();
      return;
    }
    final bgMono = _backgroundedMono;
    _backgroundedMono = null;
    if (bgMono != null && (_monoNow() - bgMono) >= _backgroundRelockGrace) {
      _locked = true;
    }
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
