import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../core/app_lock.dart';
import '../core/external_quota.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../notify/notification_service.dart';
import '../state/draft_store.dart';
import '../state/file_kv_store.dart';
import '../state/host_store.dart';
import '../state/lifecycle_manager.dart';
import '../state/local_cache.dart';
import '../state/network_monitor.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'app_lock_gate.dart';
import 'conversation_pane.dart';
import 'pairing_page.dart';
import 'qr_scan_page.dart';
import 'settings_page.dart';
import 'task_home_shell.dart';
import 'usage_quick_sheet.dart';

/// Root Kiteon Mobile application widget.
///
/// Navigation follows the local-first Task Home model:
/// - Zero paired hosts & not in Demo Mode -> full-screen [PairingPage].
/// - At least one paired host or Demo Mode -> directly into [TaskHomeShell]
///   with a top-bar host switcher, SWR cached first frame, and background reconnect.
/// - [AppLockGate] wraps [MaterialApp.builder] so every route pushed on the root
///   [Navigator] (diffs, annotator, settings, modals) is fully occluded when locked.
class KiteonApp extends StatefulWidget {
  const KiteonApp({
    super.key,
    required this.controller,
    this.initialLocale = const Locale('en'),
    this.initialThemeMode = ThemeMode.system,
    this.autoConnectOnStart = false,
    this.qrScannerSurfaceBuilder,
    this.uiPrefs,
    this.appLock,
    this.externalQuotaStore,
    this.externalQuotaClient,
    this.localCache,
    this.draftStore,
    this.notifications,
    this.networkMonitor,
    this.onPickImage,
    this.backgroundDisconnectGrace = const Duration(seconds: 75),
  });

  final SessionController controller;
  final Locale initialLocale;
  final ThemeMode initialThemeMode;
  final bool autoConnectOnStart;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;
  final UiPrefsController? uiPrefs;
  final AppLockController? appLock;
  final ExternalQuotaStore? externalQuotaStore;
  final ExternalQuotaClient? externalQuotaClient;
  final LocalCache? localCache;
  final DraftStore? draftStore;
  final NotificationService? notifications;
  final NetworkMonitor? networkMonitor;
  final ImagePickerCallback? onPickImage;
  final Duration backgroundDisconnectGrace;

  @override
  State<KiteonApp> createState() => _KiteonAppState();
}

class _KiteonAppState extends State<KiteonApp> with WidgetsBindingObserver {
  late final UiPrefsController _prefs;
  late final bool _ownsPrefs;
  late final AppLockController _appLock;
  late final bool _ownsAppLock;
  late final ExternalQuotaStore _externalQuotaStore;
  late final bool _ownsExternalQuotaStore;
  late final LocalCache _localCache;
  late final bool _ownsLocalCache;
  late final DraftStore _draftStore;
  late final bool _ownsDraftStore;
  late final NotificationService _notifications;
  late final MobileLifecycleManager _lifecycle;
  NotificationTarget? _pendingNotificationTarget;

  @override
  void initState() {
    super.initState();
    // Register BEFORE MaterialApp mounts so our didPopRoute() interceptor runs
    // ahead of _WidgetsAppState and prevents Android Back from popping routes
    // hidden underneath AppLockGate.
    WidgetsBinding.instance.addObserver(this);
    _ownsPrefs = widget.uiPrefs == null;
    _prefs = widget.uiPrefs ??
        UiPrefsController(
          InMemoryBlobStore(),
          initialLocale: widget.initialLocale,
          initialThemeMode: widget.initialThemeMode,
        );
    _ownsAppLock = widget.appLock == null;
    _appLock = widget.appLock ?? AppLockController(InMemoryKeyValueStore());
    _ownsExternalQuotaStore = widget.externalQuotaStore == null;
    _externalQuotaStore =
        widget.externalQuotaStore ?? ExternalQuotaStore(InMemoryKeyValueStore());
    _ownsLocalCache = widget.localCache == null;
    _localCache = widget.localCache ?? LocalCache(InMemoryBlobStore());
    _ownsDraftStore = widget.draftStore == null;
    _draftStore = widget.draftStore ?? widget.controller.draftStore ?? DraftStore(InMemoryBlobStore());
    _notifications = widget.notifications ?? NotificationService(InMemoryNotificationBackend());

    _prefs.addListener(_syncNotificationPreference);
    _appLock.addListener(_flushPendingNotificationIfReady);
    _lifecycle = MobileLifecycleManager(
      sessionController: widget.controller,
      localCache: _localCache,
      draftStore: _draftStore,
      appLock: _appLock,
      notifications: _notifications,
      networkMonitor: widget.networkMonitor,
      backgroundDisconnectGrace: widget.backgroundDisconnectGrace,
    )..attach();

    unawaited(_bootstrap());
  }

  @override
  Future<bool> didPopRoute() async {
    return _appLock.shouldObscureContent;
  }

  Future<void> _bootstrap() async {
    try {
      await _prefs.load();
    } catch (_) {
      // Non-fatal preference load failure
    }
    try {
      await _appLock.load();
    } catch (_) {
      // Non-fatal lock load failure; never hang cold boot
    }
    try {
      await _externalQuotaStore.load();
    } catch (_) {
      // Non-fatal external quota store load failure
    }
    try {
      _notifications.setEnabled(_prefs.notificationsEnabled);
      await _notifications.initialize(onSelectTarget: _handleNotificationTarget);
    } catch (_) {
      // Non-fatal notification init failure
    }
    await widget.controller.initialize(autoConnect: widget.autoConnectOnStart);
    if (mounted) {
      _flushPendingNotificationIfReady();
    }
  }

  void _handleNotificationTarget(NotificationTarget target) {
    if (_appLock.isLocked || !widget.controller.isInitialized) {
      _pendingNotificationTarget = target;
      return;
    }
    _applyNotificationTarget(target);
  }

  void _flushPendingNotificationIfReady() {
    if (_appLock.isLocked || !widget.controller.isInitialized) return;
    final target = _pendingNotificationTarget;
    if (target == null) return;
    _pendingNotificationTarget = null;
    _applyNotificationTarget(target);
  }

  void _applyNotificationTarget(NotificationTarget target) {
    final activeHost = widget.controller.activeHostKey;
    if (target.hostKey != null && activeHost != null && target.hostKey != activeHost) {
      return;
    }
    unawaited(widget.controller.selectThread(target.threadId));
  }

  void _syncNotificationPreference() {
    _notifications.setEnabled(_prefs.notificationsEnabled);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lifecycle.detach();
    _prefs.removeListener(_syncNotificationPreference);
    _appLock.removeListener(_flushPendingNotificationIfReady);
    if (_ownsPrefs) _prefs.dispose();
    if (_ownsAppLock) _appLock.dispose();
    if (_ownsExternalQuotaStore) _externalQuotaStore.dispose();
    if (_ownsLocalCache) _localCache.dispose();
    if (_ownsDraftStore && widget.controller.draftStore == null) _draftStore.dispose();
    super.dispose();
  }

  void _openUsage(BuildContext navContext) {
    unawaited(
      showUsageQuickSheet(
        context: navContext,
        controller: widget.controller,
        strings: KiteonStrings.of(_prefs.locale),
        externalQuotaStore: _externalQuotaStore,
        externalQuotaClient: widget.externalQuotaClient,
      ),
    );
  }

  void _openSettings(BuildContext navContext) {
    Navigator.of(navContext).push<void>(
      MaterialPageRoute<void>(
        builder: (settingsCtx) => SettingsPage(
          prefs: _prefs,
          appLock: _appLock,
          onOpenUsage: () => _openUsage(settingsCtx),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _prefs,
      builder: (context, _) {
        final strings = KiteonStrings.of(_prefs.locale);
        return MaterialApp(
          title: 'Kiteon',
          debugShowCheckedModeBanner: false,
          theme: KiteonTheme.light(),
          darkTheme: KiteonTheme.dark(),
          themeMode: _prefs.themeMode,
          locale: _prefs.locale,
          supportedLocales: const [Locale('en'), Locale('zh', 'CN')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          builder: (context, child) => AppLockGate(
            appLock: _appLock,
            strings: strings,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Builder(
            builder: (navContext) => ListenableBuilder(
              listenable: Listenable.merge([widget.controller, _appLock]),
              builder: (context, _) {
                final ctrl = widget.controller;
                if (!ctrl.isInitialized || !_appLock.isLoaded) {
                  return const Scaffold(
                    body: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  );
                }
                if (!ctrl.shouldShowTaskHome) {
                  return PairingPage(
                    controller: ctrl,
                    strings: strings,
                    onToggleLocale: _prefs.toggleLocale,
                    onToggleTheme: () => _prefs.toggleThemeMode(
                      WidgetsBinding.instance.platformDispatcher.platformBrightness,
                    ),
                    qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
                  );
                }
                return TaskHomeShell(
                  controller: ctrl,
                  strings: strings,
                  uiPrefs: _prefs,
                  codeHighlightEnabled: _prefs.codeHighlightEnabled,
                  autoDrainQueue: _prefs.autoDrainQueue,
                  onToggleAutoDrain: () => _prefs.setAutoDrainQueue(!_prefs.autoDrainQueue),
                  onOpenSettings: () => _openSettings(navContext),
                  onOpenUsage: () => _openUsage(navContext),
                  onPickImage: widget.onPickImage,
                  qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
                );
              },
            ),
          ),
        );
      },
    );
  }
}
