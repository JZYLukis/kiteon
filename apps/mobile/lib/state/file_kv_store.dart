import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Minimal key-value blob store for non-secret local UI caches, drafts,
/// queues, and preferences. Secret keys and PIN digests MUST stay in
/// [SecureKeyValueStore] (OS Keychain / Keystore), never here.
abstract class LocalBlobStore {
  Future<String?> read(String key);
  Future<void> write(String key, String content);
  Future<void> delete(String key);
  Future<void> sweepTempFiles({Duration minAge = const Duration(seconds: 30)});
}

/// Deterministic in-memory blob store for unit and widget tests.
class InMemoryBlobStore implements LocalBlobStore {
  final Map<String, String> _data = {};

  Map<String, String> get debugSnapshot => Map.unmodifiable(_data);

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String content) async {
    _data[key] = content;
  }

  @override
  Future<void> delete(String key) async {
    _data.remove(key);
  }

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(seconds: 30)}) async {}
}

/// Atomic file-backed blob store under the app support directory.
///
/// Writes go to a sibling `.tmp` file followed by atomic rename, serialized
/// per key so overlapping updates never race or leave truncated JSON on disk.
class DirectoryBlobStore implements LocalBlobStore {
  DirectoryBlobStore({
    Future<Directory> Function()? directoryProvider,
    @visibleForTesting Future<void> Function(File file, String newPath)? renameFile,
  })  : _directoryProvider = directoryProvider ?? _defaultDirectory,
        _renameFile = renameFile ?? _defaultRename;

  final Future<Directory> Function() _directoryProvider;
  final Future<void> Function(File file, String newPath) _renameFile;
  Future<Directory>? _dirFuture;
  final Map<String, Future<void>> _locks = {};
  final Set<String> _activeTempPaths = {};
  int _tmpCounter = 0;

  static Future<void> _defaultRename(File file, String newPath) async {
    await file.rename(newPath);
  }

  static bool _isMissingFileError(Object err) {
    if (err is PathNotFoundException) return true;
    if (err is FileSystemException) {
      final code = err.osError?.errorCode;
      return code == 2 || code == 3;
    }
    return false;
  }

  static Future<Directory> _defaultDirectory() async {
    final base = await getApplicationSupportDirectory();
    final sub = Directory('${base.path}${Platform.pathSeparator}kiteon_state');
    if (!await sub.exists()) {
      await sub.create(recursive: true);
    }
    return sub;
  }

  Future<Directory> _dir() {
    return _dirFuture ??= _directoryProvider().then((d) async {
      if (!await d.exists()) {
        await d.create(recursive: true);
      }
      return d;
    });
  }

  /// Maps any arbitrary logical key to a traversal-proof filename.
  static String safeFileName(String key) {
    final digest = sha256.convert(utf8.encode(key)).toString().substring(0, 24);
    final safePrefix = key.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final prefix = safePrefix.length > 24 ? safePrefix.substring(0, 24) : safePrefix;
    return '${prefix}_$digest.json';
  }

  Future<T> _serialized<T>(String key, Future<T> Function() op) {
    final prev = _locks[key] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.then((_) async {
      try {
        completer.complete(await op());
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    late final Future<void> tail;
    tail = next.catchError((Object _) {}).whenComplete(() {
      if (identical(_locks[key], tail)) {
        _locks.remove(key);
      }
    });
    _locks[key] = tail;
    return completer.future;
  }

  /// Reads [key], returning `null` ONLY when the underlying file is genuinely
  /// missing (`!existsSync()` / ENOENT). Throws on transient I/O errors so
  /// callers like [LocalCache] never confuse a read failure with an empty store.
  Future<String?> readStrict(String key) {
    return _serialized(key, () async {
      final dir = await _dir();
      final file = File('${dir.path}${Platform.pathSeparator}${safeFileName(key)}');
      if (!file.existsSync()) {
        final bak = File('${file.path}.bak');
        if (bak.existsSync()) {
          await _renameFile(bak, file.path);
        } else {
          return null;
        }
      }
      try {
        return await file.readAsString();
      } catch (err) {
        if (_isMissingFileError(err)) return null;
        rethrow;
      }
    });
  }

  @override
  Future<String?> read(String key) async {
    try {
      return await readStrict(key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String content) {
    return _serialized(key, () async {
      try {
        final dir = await _dir();
        final name = safeFileName(key);
        final target = File('${dir.path}${Platform.pathSeparator}$name');
        final tmp = File(
          '${dir.path}${Platform.pathSeparator}$name.${DateTime.now().microsecondsSinceEpoch}_${_tmpCounter++}.tmp',
        );
        _activeTempPaths.add(tmp.path);
        try {
          await tmp.writeAsString(content, flush: true);
          try {
            await _renameFile(tmp, target.path);
          } on FileSystemException {
            // Windows rename over an existing file can fail if concurrently indexed;
            // swap via a .bak backup and restore it if the new rename fails.
            final bak = File('${target.path}.bak');
            var movedToBak = false;
            try {
              if (await bak.exists()) {
                await bak.delete();
              }
              if (await target.exists()) {
                await _renameFile(target, bak.path);
                movedToBak = true;
              }
              await _renameFile(tmp, target.path);
              if (movedToBak && await bak.exists()) {
                await bak.delete();
              }
            } catch (_) {
              if (movedToBak && !await target.exists() && await bak.exists()) {
                try {
                  await _renameFile(bak, target.path);
                } catch (_) {
                  // Best-effort restore
                }
              }
              rethrow;
            }
          }
        } finally {
          _activeTempPaths.remove(tmp.path);
          try {
            if (await tmp.exists()) {
              await tmp.delete();
            }
          } catch (_) {
            // ignore
          }
        }
      } catch (_) {
        // Non-fatal cache/preference IO failure must never crash the UI.
      }
    });
  }

  @override
  Future<void> delete(String key) {
    return _serialized(key, () async {
      try {
        final dir = await _dir();
        final file = File('${dir.path}${Platform.pathSeparator}${safeFileName(key)}');
        if (await file.exists()) {
          await file.delete();
        }
        final bak = File('${file.path}.bak');
        if (await bak.exists()) {
          await bak.delete();
        }
      } catch (_) {
        // ignore
      }
    });
  }

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(seconds: 30)}) async {
    try {
      final dir = await _dir();
      if (!await dir.exists()) return;
      final cutoff = DateTime.now().subtract(minAge);
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.tmp')) {
          if (_activeTempPaths.contains(entity.path)) continue;
          try {
            if (minAge > Duration.zero) {
              final stat = await entity.stat();
              if (stat.modified.isAfter(cutoff)) continue;
            }
            await entity.delete();
          } catch (_) {
            // ignore
          }
        }
      }
    } catch (_) {
      // ignore
    }
  }
}
