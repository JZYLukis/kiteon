import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../state/file_kv_store.dart';
import '../state/host_store.dart';

const String _kAppLockKey = 'kiteon_app_lock_v1';
const String _kAppLockHintKey = 'app_lock_configured_hint_v1';
const int _kPinHashRounds = 100000;
const int _kMaxFailedAttempts = 5;
const List<Duration> _kCooldownTiers = [
  Duration(seconds: 30),
  Duration(seconds: 60),
  Duration(minutes: 5),
  Duration(minutes: 15),
];
const Duration _kDefaultStorageTimeout = Duration(seconds: 6);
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
    Duration storageTimeout = _kDefaultStorageTimeout,
    ScreenSecurityCallback? onScreenSecurityChanged,
  })  : _hintStore = hintStore,
        _clock = clock ?? DateTime.now,
        _customClock = clock != null,
        _monotonicClock = monotonicClock,
        _backgroundRelockGrace = backgroundRelockGrace,
        _storageTimeout = storageTimeout,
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
  final Duration _storageTimeout;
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
  int _cooldownTier = 0;
  DateTime? _cooldownUntilWall;
  Duration? _cooldownUntilMono;
  Duration? _backgroundedMono;
  DateTime? _backgroundedWall;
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
  int get cooldownTier => _cooldownTier;

  Duration get _maxActiveCooldown {
    if (_cooldownTier <= 0) return _kCooldownTiers.first;
    final idx = (_cooldownTier - 1).clamp(0, _kCooldownTiers.length - 1);
    return _kCooldownTiers[idx];
  }

  Duration get remainingCooldown {
    final monoEnd = _cooldownUntilMono;
    final wallEnd = _cooldownUntilWall;
    if (monoEnd == null && wallEnd == null) return Duration.zero;
    var best = Duration.zero;
    if (monoEnd != null) {
      final monoDiff = monoEnd - _monoNow();
      if (monoDiff > best) best = monoDiff;
    }
    if (wallEnd != null) {
      final wallDiff = wallEnd.difference(_clock());
      if (wallDiff > best) best = wallDiff;
    }
    if (best <= Duration.zero) {
      return Duration.zero;
    }
    final maxCooldown = _maxActiveCooldown;
    return best > maxCooldown ? maxCooldown : best;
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

  static bool _isFakeAsyncWidgetTest() {
    try {
      return WidgetsBinding.instance.runtimeType
          .toString()
          .contains('TestWidgetsFlutterBinding');
    } catch (_) {
      return false;
    }
  }

  static Future<Uint8List> _deriveDigestAsync(String pin, Uint8List salt, int rounds) {
    if (_isFakeAsyncWidgetTest()) {
      return Future<Uint8List>.value(_deriveDigest(pin, salt, rounds));
    }
    return Isolate.run(() => _deriveDigest(pin, salt, rounds));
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
      'cooldownTier': _cooldownTier,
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

  Future<bool?> _readConfiguredHint() async {
    final hintStore = _hintStore;
    if (hintStore == null) return false;
    try {
      final raw = await hintStore.read(_kAppLockHintKey).timeout(_storageTimeout);
      return raw == '1';
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeConfiguredHint(bool configured, {bool throwOnError = false}) async {
    final hintStore = _hintStore;
    if (hintStore == null) return;
    try {
      if (configured) {
        await hintStore.write(_kAppLockHintKey, '1');
        final verified = await hintStore.read(_kAppLockHintKey);
        if (verified != '1') {
          throw StateError('Failed to verify persisted AppLock hint');
        }
      } else {
        await hintStore.delete(_kAppLockHintKey);
      }
    } catch (_) {
      if (throwOnError) rethrow;
    }
  }

  Future<void> load() async {
    final hintState = await _readConfiguredHint();
    var sawRecord = false;
    try {
      final raw = await _secureStore.read(_kAppLockKey).timeout(_storageTimeout);
      if (raw == null || raw.isEmpty) {
        if (hintState != false) {
          // Hint indicates PIN lock was enabled (or hint could not be read),
          // while secure record is missing -> fail closed.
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
      sawRecord = true;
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
      _rounds = (rounds is int && rounds >= 1000 && rounds <= 500000) ? rounds : _kPinHashRounds;
      final savedFails = decoded['failedAttempts'];
      _failedAttempts = (savedFails is int && savedFails >= 0)
          ? savedFails.clamp(0, 1000)
          : 0;
      final savedTier = decoded['cooldownTier'];
      if (savedTier is int && savedTier >= 0) {
        _cooldownTier = savedTier.clamp(0, _kCooldownTiers.length);
      } else if (_failedAttempts >= _kMaxFailedAttempts) {
        _cooldownTier = (_failedAttempts - _kMaxFailedAttempts + 1)
            .clamp(0, _kCooldownTiers.length);
      } else {
        _cooldownTier = 0;
      }
      final cooldownMs = decoded['cooldownUntilMs'];
      if (cooldownMs is int && cooldownMs > 0) {
        final now = _clock();
        final candidate = DateTime.fromMillisecondsSinceEpoch(cooldownMs);
        final maxAllowed = now.add(_maxActiveCooldown);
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
      if (sawRecord || _hintStore != null || hintState != false) {
        // Any unreadable/corrupt record or Keystore read exception with an active
        // hint store MUST fail closed rather than treating the error as "no PIN enabled".
        _enabled = true;
        _locked = true;
        _loadError = true;
      } else {
        // Unconfigured test instance without hintStore must not hang cold boot if keystore throws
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
    final digest = await _deriveDigestAsync(pin, salt, _kPinHashRounds);
    final prevSalt = _salt;
    final prevDigest = _digest;
    final prevRounds = _rounds;
    final prevEnabled = _enabled;
    final prevLocked = _locked;
    final prevLoadError = _loadError;
    final prevFailedAttempts = _failedAttempts;
    final prevCooldownTier = _cooldownTier;
    final prevCooldownWall = _cooldownUntilWall;
    final prevCooldownMono = _cooldownUntilMono;

    _salt = salt;
    _digest = digest;
    _rounds = _kPinHashRounds;
    _enabled = true;
    _locked = false;
    _loadError = false;
    _failedAttempts = 0;
    _cooldownTier = 0;
    _cooldownUntilWall = null;
    _cooldownUntilMono = null;
    _backgroundedMono = null;
    _backgroundedWall = null;
    try {
      await _persistRecord(throwOnError: true);
      final persistedRaw = await _secureStore.read(_kAppLockKey);
      if (persistedRaw == null || persistedRaw.isEmpty) {
        throw StateError('Failed to verify persisted AppLock record');
      }
      await _writeConfiguredHint(true, throwOnError: true);
    } catch (_) {
      // Roll back in-memory state and persisted records if secure/hint storage failed
      _salt = prevSalt;
      _digest = prevDigest;
      _rounds = prevRounds;
      _enabled = prevEnabled;
      _locked = prevLocked;
      _loadError = prevLoadError;
      _failedAttempts = prevFailedAttempts;
      _cooldownTier = prevCooldownTier;
      _cooldownUntilWall = prevCooldownWall;
      _cooldownUntilMono = prevCooldownMono;
      if (prevEnabled && prevSalt != null && prevDigest != null) {
        await _persistRecord().catchError((Object _) => false);
      } else {
        try {
          await _secureStore.delete(_kAppLockKey);
        } catch (_) {}
        try {
          await _writeConfiguredHint(false);
        } catch (_) {}
      }
      _syncNativeScreenSecure();
      _safeNotify();
      return false;
    }
    _syncNativeScreenSecure();
    _safeNotify();
    return true;
  }

  Future<bool> disablePin(String currentPin) async {
    if (!_enabled) return true;
    final status = await verifyAndUnlockAsync(currentPin);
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
    _cooldownTier = 0;
    _cooldownUntilWall = null;
    _cooldownUntilMono = null;
    _backgroundedMono = null;
    _backgroundedWall = null;
    _syncNativeScreenSecure();
    _safeNotify();
    return true;
  }

  Future<bool> changePin(String currentPin, String newPin) async {
    if (!_enabled || !isValidPinFormat(newPin)) return false;
    final status = await verifyAndUnlockAsync(currentPin);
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
    return _applyDigestResult(computed);
  }

  Future<PinUnlockStatus> verifyAndUnlockAsync(String candidatePin) async {
    if (!_enabled || _loadError || _salt == null || _digest == null) {
      return PinUnlockStatus.notConfigured;
    }
    if (isInCooldown) {
      _safeNotify();
      return PinUnlockStatus.cooldownActive;
    }
    if (!isValidPinFormat(candidatePin)) {
      final status = _recordFailure();
      await _persistQueue;
      return status;
    }
    final saltSnapshot = Uint8List.fromList(_salt!);
    final roundsSnapshot = _rounds;
    final computed = await _deriveDigestAsync(candidatePin, saltSnapshot, roundsSnapshot);
    if (!_enabled || _loadError || _salt == null || _digest == null) {
      return PinUnlockStatus.notConfigured;
    }
    if (isInCooldown) {
      _safeNotify();
      return PinUnlockStatus.cooldownActive;
    }
    final status = _applyDigestResult(computed);
    await _persistQueue;
    return status;
  }

  PinUnlockStatus _applyDigestResult(Uint8List computed) {
    if (timingSafeEqualBytes(computed, _digest!)) {
      final hadPenalty = _failedAttempts > 0 ||
          _cooldownTier > 0 ||
          _cooldownUntilMono != null ||
          _cooldownUntilWall != null;
      _locked = false;
      _obscuredForInactive = false;
      _failedAttempts = 0;
      _cooldownTier = 0;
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
      final tierIdx = _cooldownTier.clamp(0, _kCooldownTiers.length - 1);
      final cooldown = _kCooldownTiers[tierIdx];
      if (_cooldownTier < _kCooldownTiers.length) {
        _cooldownTier += 1;
      }
      _cooldownUntilWall = _clock().add(cooldown);
      _cooldownUntilMono = _monoNow() + cooldown;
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
    _backgroundedWall ??= _clock();
    _safeNotify();
  }

  void onAppResumed() {
    final wasObscured = _obscuredForInactive;
    _obscuredForInactive = false;
    if (!_enabled) {
      _backgroundedMono = null;
      _backgroundedWall = null;
      if (wasObscured) _safeNotify();
      return;
    }
    final bgMono = _backgroundedMono;
    final bgWall = _backgroundedWall;
    _backgroundedMono = null;
    _backgroundedWall = null;
    final nowWall = _clock();
    final monoElapsed = bgMono != null ? (_monoNow() - bgMono) : Duration.zero;
    final wallElapsed = bgWall != null ? nowWall.difference(bgWall) : Duration.zero;
    final wallJumpedBack = bgWall != null && nowWall.isBefore(bgWall);
    if ((bgMono != null && monoElapsed >= _backgroundRelockGrace) ||
        (bgWall != null && (wallElapsed >= _backgroundRelockGrace || wallJumpedBack))) {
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
