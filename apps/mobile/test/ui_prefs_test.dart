import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';

class _FrozenReadDelayedBlobStore implements LocalBlobStore {
  _FrozenReadDelayedBlobStore(this._inner, this._gate, this._snapshot);

  final LocalBlobStore _inner;
  final Completer<void> _gate;
  final String? _snapshot;

  @override
  Future<String?> read(String key) async {
    await _gate.future;
    return _snapshot ?? _inner.read(key);
  }

  @override
  Future<void> write(String key, String value) => _inner.write(key, value);

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(minutes: 5)}) =>
      _inner.sweepTempFiles(minAge: minAge);
}

void main() {
  test('conversation display prefs use smart defaults and survive a reload',
      () async {
    final store = InMemoryBlobStore();
    final prefs = UiPrefsController(store);
    expect(prefs.followStreamingOutput, isTrue);
    expect(prefs.toolDetailsDisplayMode, ToolDetailsDisplayMode.smart);
    expect(prefs.groupConsecutiveTools, isTrue);
    expect(prefs.groupFailedTools, isTrue);

    await prefs.setFollowStreamingOutput(false);
    await prefs.setToolDetailsDisplayMode(ToolDetailsDisplayMode.expanded);
    await prefs.setGroupConsecutiveTools(false);
    await prefs.setGroupFailedTools(false);
    prefs.dispose();

    final reloaded = UiPrefsController(store);
    await reloaded.load();
    expect(reloaded.followStreamingOutput, isFalse);
    expect(reloaded.toolDetailsDisplayMode, ToolDetailsDisplayMode.expanded);
    expect(reloaded.groupConsecutiveTools, isFalse);
    expect(reloaded.groupFailedTools, isFalse);
    reloaded.dispose();
  });

  test('legacy and unknown conversation pref values fall back safely',
      () async {
    final store = InMemoryBlobStore();
    await store.write(
      'ui_prefs_v1',
      jsonEncode(
          {'locale': 'en', 'toolDetailsDisplayMode': 'unknown-future-mode'}),
    );
    final prefs = UiPrefsController(store);
    await prefs.load();

    expect(prefs.followStreamingOutput, isTrue);
    expect(prefs.toolDetailsDisplayMode, ToolDetailsDisplayMode.smart);
    expect(prefs.groupConsecutiveTools, isTrue);
    expect(prefs.groupFailedTools, isTrue);
    prefs.dispose();
  });

  test('late loading does not overwrite newer conversation display choices',
      () async {
    final store = InMemoryBlobStore();
    final seed = UiPrefsController(store);
    await seed.setCodeHighlightEnabled(false);
    seed.dispose();
    final snapshot = await store.read('ui_prefs_v1');

    final gate = Completer<void>();
    final prefs =
        UiPrefsController(_FrozenReadDelayedBlobStore(store, gate, snapshot));
    final loading = prefs.load();
    final pendingWrites = <Future<void>>[
      prefs.setFollowStreamingOutput(false),
      prefs.setToolDetailsDisplayMode(ToolDetailsDisplayMode.expanded),
      prefs.setGroupConsecutiveTools(false),
      prefs.setGroupFailedTools(false),
    ];
    gate.complete();
    await Future.wait([loading, ...pendingWrites]);

    expect(prefs.followStreamingOutput, isFalse);
    expect(prefs.toolDetailsDisplayMode, ToolDetailsDisplayMode.expanded);
    expect(prefs.groupConsecutiveTools, isFalse);
    expect(prefs.groupFailedTools, isFalse);
    prefs.dispose();
  });

  test('a setter during load preserves every unrelated persisted preference',
      () async {
    final store = InMemoryBlobStore();
    final seed = UiPrefsController(store);
    await seed.setCodeHighlightEnabled(false);
    seed.dispose();

    final gate = Completer<void>();
    final prefs =
        UiPrefsController(_FrozenReadDelayedBlobStore(store, gate, null));
    final loading = prefs.load();
    final pendingWrite = prefs.setFollowStreamingOutput(false);
    gate.complete();
    await Future.wait([loading, pendingWrite]);
    prefs.dispose();

    final reloaded = UiPrefsController(store);
    await reloaded.load();
    expect(reloaded.codeHighlightEnabled, isFalse);
    expect(reloaded.followStreamingOutput, isFalse);
    reloaded.dispose();
  });
}
