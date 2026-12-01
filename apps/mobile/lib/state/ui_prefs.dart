import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'file_kv_store.dart';

const String _kUiPrefsBlobKey = 'ui_prefs_v1';

enum ToolDetailsDisplayMode { smart, collapsed, expanded }

/// Persisted non-secret user preferences (theme mode, language, code
/// highlighting, conversation display, offline queue auto-drain, and local
/// notification opt-in).
class UiPrefsController extends ChangeNotifier {
  UiPrefsController(
    this._store, {
    Locale initialLocale = const Locale('en'),
    ThemeMode initialThemeMode = ThemeMode.system,
    bool initialCodeHighlight = true,
    bool initialFollowStreamingOutput = true,
    ToolDetailsDisplayMode initialToolDetailsDisplayMode =
        ToolDetailsDisplayMode.smart,
    bool initialGroupConsecutiveTools = true,
    bool initialGroupFailedTools = true,
    bool initialAutoDrainQueue = true,
    bool initialNotificationsEnabled = true,
    bool initialDualPaneCollapsed = false,
    Set<String> initialHomeCollapsedGroups = const {},
  })  : _locale = initialLocale,
        _themeMode = initialThemeMode,
        _codeHighlightEnabled = initialCodeHighlight,
        _followStreamingOutput = initialFollowStreamingOutput,
        _toolDetailsDisplayMode = initialToolDetailsDisplayMode,
        _groupConsecutiveTools = initialGroupConsecutiveTools,
        _groupFailedTools = initialGroupFailedTools,
        _autoDrainQueue = initialAutoDrainQueue,
        _notificationsEnabled = initialNotificationsEnabled,
        _dualPaneCollapsed = initialDualPaneCollapsed,
        _homeCollapsedGroups = Set<String>.of(initialHomeCollapsedGroups);

  final LocalBlobStore _store;
  Locale _locale;
  ThemeMode _themeMode;
  bool _codeHighlightEnabled;
  bool _followStreamingOutput;
  ToolDetailsDisplayMode _toolDetailsDisplayMode;
  bool _groupConsecutiveTools;
  bool _groupFailedTools;
  bool _autoDrainQueue;
  bool _notificationsEnabled;
  bool _dualPaneCollapsed;
  final Set<String> _homeCollapsedGroups;
  bool _loaded = false;
  bool _disposed = false;
  Future<void> _persistQueue = Future<void>.value();
  final Set<String> _dirtyFields = {};
  Completer<void>? _loadCompleter;

  Locale get locale => _locale;
  ThemeMode get themeMode => _themeMode;
  bool get codeHighlightEnabled => _codeHighlightEnabled;
  bool get followStreamingOutput => _followStreamingOutput;
  ToolDetailsDisplayMode get toolDetailsDisplayMode => _toolDetailsDisplayMode;
  bool get groupConsecutiveTools => _groupConsecutiveTools;
  bool get groupFailedTools => _groupFailedTools;
  bool get autoDrainQueue => _autoDrainQueue;
  bool get notificationsEnabled => _notificationsEnabled;
  bool get dualPaneCollapsed => _dualPaneCollapsed;
  Set<String> get homeCollapsedGroups => Set.unmodifiable(_homeCollapsedGroups);
  bool get isLoaded => _loaded;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    final inFlight = _loadCompleter;
    if (inFlight != null) {
      await inFlight.future;
      return;
    }
    final loadCompleter = Completer<void>();
    _loadCompleter = loadCompleter;
    try {
      final raw = await _store.read(_kUiPrefsBlobKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return;
      if (!_dirtyFields.contains('locale')) {
        final lang = decoded['locale'];
        if (lang == 'zh') {
          _locale = const Locale('zh', 'CN');
        } else if (lang == 'en') {
          _locale = const Locale('en');
        }
      }
      if (!_dirtyFields.contains('themeMode')) {
        final tm = decoded['themeMode'];
        if (tm == 'light') {
          _themeMode = ThemeMode.light;
        } else if (tm == 'dark') {
          _themeMode = ThemeMode.dark;
        } else if (tm == 'system') {
          _themeMode = ThemeMode.system;
        }
      }
      if (!_dirtyFields.contains('codeHighlightEnabled') &&
          decoded['codeHighlightEnabled'] is bool) {
        _codeHighlightEnabled = decoded['codeHighlightEnabled']! as bool;
      }
      if (!_dirtyFields.contains('followStreamingOutput') &&
          decoded['followStreamingOutput'] is bool) {
        _followStreamingOutput = decoded['followStreamingOutput']! as bool;
      }
      if (!_dirtyFields.contains('toolDetailsDisplayMode') &&
          decoded['toolDetailsDisplayMode'] is String) {
        _toolDetailsDisplayMode = switch (decoded['toolDetailsDisplayMode']) {
          'collapsed' => ToolDetailsDisplayMode.collapsed,
          'expanded' => ToolDetailsDisplayMode.expanded,
          _ => ToolDetailsDisplayMode.smart,
        };
      }
      if (!_dirtyFields.contains('groupConsecutiveTools') &&
          decoded['groupConsecutiveTools'] is bool) {
        _groupConsecutiveTools = decoded['groupConsecutiveTools']! as bool;
      }
      if (!_dirtyFields.contains('groupFailedTools') &&
          decoded['groupFailedTools'] is bool) {
        _groupFailedTools = decoded['groupFailedTools']! as bool;
      }
      if (!_dirtyFields.contains('autoDrainQueue') &&
          decoded['autoDrainQueue'] is bool) {
        _autoDrainQueue = decoded['autoDrainQueue']! as bool;
      }
      if (!_dirtyFields.contains('notificationsEnabled') &&
          decoded['notificationsEnabled'] is bool) {
        _notificationsEnabled = decoded['notificationsEnabled']! as bool;
      }
      if (!_dirtyFields.contains('dualPaneCollapsed') &&
          decoded['dualPaneCollapsed'] is bool) {
        _dualPaneCollapsed = decoded['dualPaneCollapsed']! as bool;
      }
      if (!_dirtyFields.contains('homeCollapsedGroups') &&
          decoded['homeCollapsedGroups'] is List) {
        _homeCollapsedGroups
          ..clear()
          ..addAll((decoded['homeCollapsedGroups']! as List)
              .whereType<String>()
              .take(200));
      }
    } catch (_) {
      // Ignore corrupt prefs file
    } finally {
      _loaded = true;
      if (identical(_loadCompleter, loadCompleter)) {
        _loadCompleter = null;
      }
      loadCompleter.complete();
      _safeNotify();
    }
  }

  Future<void> setLocale(Locale locale) async {
    if (_locale.languageCode == locale.languageCode) return;
    _dirtyFields.add('locale');
    _locale = locale.languageCode == 'zh'
        ? const Locale('zh', 'CN')
        : const Locale('en');
    _safeNotify();
    await _persist();
  }

  Future<void> toggleLocale() {
    return setLocale(_locale.languageCode == 'zh'
        ? const Locale('en')
        : const Locale('zh', 'CN'));
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    _dirtyFields.add('themeMode');
    _themeMode = mode;
    _safeNotify();
    await _persist();
  }

  Future<void> toggleThemeMode(Brightness platformBrightness) {
    final currentlyDark = _themeMode == ThemeMode.dark ||
        (_themeMode == ThemeMode.system &&
            platformBrightness == Brightness.dark);
    return setThemeMode(currentlyDark ? ThemeMode.light : ThemeMode.dark);
  }

  Future<void> setCodeHighlightEnabled(bool enabled) async {
    if (_codeHighlightEnabled == enabled) return;
    _dirtyFields.add('codeHighlightEnabled');
    _codeHighlightEnabled = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setFollowStreamingOutput(bool enabled) async {
    if (_followStreamingOutput == enabled) return;
    _dirtyFields.add('followStreamingOutput');
    _followStreamingOutput = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setToolDetailsDisplayMode(ToolDetailsDisplayMode mode) async {
    if (_toolDetailsDisplayMode == mode) return;
    _dirtyFields.add('toolDetailsDisplayMode');
    _toolDetailsDisplayMode = mode;
    _safeNotify();
    await _persist();
  }

  Future<void> setGroupConsecutiveTools(bool enabled) async {
    if (_groupConsecutiveTools == enabled) return;
    _dirtyFields.add('groupConsecutiveTools');
    _groupConsecutiveTools = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setGroupFailedTools(bool enabled) async {
    if (_groupFailedTools == enabled) return;
    _dirtyFields.add('groupFailedTools');
    _groupFailedTools = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setAutoDrainQueue(bool enabled) async {
    if (_autoDrainQueue == enabled) return;
    _dirtyFields.add('autoDrainQueue');
    _autoDrainQueue = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setNotificationsEnabled(bool enabled) async {
    if (_notificationsEnabled == enabled) return;
    _dirtyFields.add('notificationsEnabled');
    _notificationsEnabled = enabled;
    _safeNotify();
    await _persist();
  }

  Future<void> setDualPaneCollapsed(bool collapsed) async {
    if (_dualPaneCollapsed == collapsed) return;
    _dirtyFields.add('dualPaneCollapsed');
    _dualPaneCollapsed = collapsed;
    _safeNotify();
    await _persist();
  }

  Future<void> setHomeGroupCollapsed(String groupKey, bool collapsed) async {
    final changed = collapsed
        ? _homeCollapsedGroups.add(groupKey)
        : _homeCollapsedGroups.remove(groupKey);
    if (!changed) return;
    if (_homeCollapsedGroups.length > 200) {
      _homeCollapsedGroups.remove(_homeCollapsedGroups.first);
    }
    _dirtyFields.add('homeCollapsedGroups');
    _safeNotify();
    await _persist();
  }

  Future<void> _persist() {
    final pendingLoad = _loadCompleter?.future;
    _persistQueue = _persistQueue.then((_) async {
      // Build the full blob only after any in-flight snapshot has merged. An
      // early setter must not write constructor defaults over unrelated prefs.
      if (pendingLoad != null) await pendingLoad;
      final modeStr = switch (_themeMode) {
        ThemeMode.light => 'light',
        ThemeMode.dark => 'dark',
        ThemeMode.system => 'system',
      };
      final payload = jsonEncode({
        'locale': _locale.languageCode == 'zh' ? 'zh' : 'en',
        'themeMode': modeStr,
        'codeHighlightEnabled': _codeHighlightEnabled,
        'followStreamingOutput': _followStreamingOutput,
        'toolDetailsDisplayMode': _toolDetailsDisplayMode.name,
        'groupConsecutiveTools': _groupConsecutiveTools,
        'groupFailedTools': _groupFailedTools,
        'autoDrainQueue': _autoDrainQueue,
        'notificationsEnabled': _notificationsEnabled,
        'dualPaneCollapsed': _dualPaneCollapsed,
        'homeCollapsedGroups': _homeCollapsedGroups.toList(growable: false),
      });
      try {
        await _store.write(_kUiPrefsBlobKey, payload);
      } catch (_) {
        // Best-effort local persistence; keep in-memory UI prefs responsive.
      }
    });
    return _persistQueue;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
