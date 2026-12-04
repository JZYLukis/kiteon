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
import '../state/read_state_store.dart';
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
    this.readStateStore,
    this.notifications,
    this.networkMonitor,
    this.onPickImage,
    this.backgroundDisconnectGrace = const Duration(seconds: 180),
    this.bootstrapStorageTimeout = const Duration(seconds: 6),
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
  final ThreadReadStore? readStateStore;
  final NotificationService? notifications;
  final NetworkMonitor? networkMonitor;
  final ImagePickerCallback? onPickImage;
  final Duration backgroundDisconnectGrace;
  final Duration bootstrapStorageTimeout;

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
  late final ThreadReadStore _readStateStore;
  late final NotificationService _notifications;
  late final MobileLifecycleManager _lifecycle;
  NotificationTarget? _pendingNotificationTarget;
  int _notificationApplyEpoch = 0;
  late bool _rootInitialized;
  late bool _rootLockLoaded;
  late bool _rootShowTaskHome;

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
    _externalQuotaStore = widget.externalQuotaStore ??
        ExternalQuotaStore(InMemoryKeyValueStore());
    _ownsLocalCache = widget.localCache == null;
    _localCache = widget.localCache ?? LocalCache(InMemoryBlobStore());
    _ownsDraftStore = widget.draftStore == null;
    _draftStore = widget.draftStore ??
        widget.controller.draftStore ??
        DraftStore(InMemoryBlobStore());
    _readStateStore = widget.readStateStore ?? widget.controller.readStateStore;
    _notifications = widget.notifications ??
        NotificationService(InMemoryNotificationBackend());
    _notifications.setIsZh(_prefs.locale.languageCode.toLowerCase() == 'zh');

    _rootInitialized = widget.controller.isInitialized;
    _rootLockLoaded = _appLock.isLoaded;
    _rootShowTaskHome = widget.controller.shouldShowTaskHome;
    widget.controller.addListener(_syncRootRouteState);
    _prefs.addListener(_syncNotificationPreference);
    _appLock.addListener(_onAppLockChanged);
    _lifecycle = MobileLifecycleManager(
      sessionController: widget.controller,
      localCache: _localCache,
      draftStore: _draftStore,
      readStateStore: _readStateStore,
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
    final timeout = widget.bootstrapStorageTimeout;
    // Load external quota keys in the background so OS secure storage reads for
    // the optional Usage sheet never block cold boot or initial reconnect.
    unawaited(
      _externalQuotaStore
          .load()
          .timeout(timeout, onTimeout: () {})
          .catchError((Object _) {}),
    );

    final prefsFuture = _prefs
        .load()
        .timeout(timeout, onTimeout: () {})
        .catchError((Object _) {})
        .then((_) {
      try {
        _notifications.setEnabled(_prefs.notificationsEnabled);
        _notifications.setIsZh(_prefs.locale.languageCode.toLowerCase() == 'zh');
        unawaited(
          _notifications
              .initialize(onSelectTarget: _handleNotificationTarget)
              .catchError((Object _) {}),
        );
      } catch (_) {
        // Non-fatal notification init failure
      }
    });
    final launchPayloadFuture = _notifications
        .getLaunchNotificationPayload()
        .timeout(timeout, onTimeout: () => null)
        .catchError((Object _) => null);
    final lockFuture = _appLock
        .load()
        .timeout(timeout, onTimeout: () {})
        .catchError((Object _) {});
    final controllerFuture = widget.controller
        .initialize(autoConnect: widget.autoConnectOnStart)
        .timeout(timeout, onTimeout: () {})
        .catchError((Object _) {});

    await Future.wait<void>([
      prefsFuture,
      lockFuture,
      controllerFuture,
      launchPayloadFuture.then<void>((_) {}),
    ]);
    if (!mounted) return;
    if (!_rootInitialized || !_rootLockLoaded) {
      setState(() {
        _rootInitialized = true;
        _rootLockLoaded = true;
        _rootShowTaskHome = widget.controller.shouldShowTaskHome;
      });
    }
    final launchRaw = await launchPayloadFuture;
    final launchTarget = NotificationTarget.decode(launchRaw);
    if (launchTarget != null && mounted) {
      _handleNotificationTarget(launchTarget);
    }
    if (mounted) {
      _flushPendingNotificationIfReady();
    }
  }

  void _handleNotificationTarget(NotificationTarget target) {
    if (!_appLock.isLoaded ||
        _appLock.isLocked ||
        !widget.controller.isInitialized) {
      _pendingNotificationTarget = target;
      return;
    }
    unawaited(_applyNotificationTarget(target));
  }

  void _flushPendingNotificationIfReady() {
    if (!_appLock.isLoaded ||
        _appLock.isLocked ||
        !widget.controller.isInitialized) {
      return;
    }
    final target = _pendingNotificationTarget;
    if (target == null) return;
    _pendingNotificationTarget = null;
    unawaited(_applyNotificationTarget(target));
  }

  Future<void> _applyNotificationTarget(NotificationTarget target) async {
    final epoch = ++_notificationApplyEpoch;
    final targetHost = target.hostKey?.trim();
    if (targetHost != null && targetHost.isNotEmpty) {
      if (targetHost == 'demo') {
        if (!widget.controller.isDemoMode) {
          final ok = await widget.controller.enterDemoMode();
          if (!ok || !mounted || epoch != _notificationApplyEpoch) return;
        }
      } else if (widget.controller.isDemoMode ||
          widget.controller.activeHostKey != targetHost) {
        final saved = widget.controller.savedHosts
            .where((h) => h.daemonIdentityPub == targetHost)
            .firstOrNull;
        if (saved == null) return;
        final ok = await widget.controller.connectSavedHost(saved);
        if (!mounted ||
            epoch != _notificationApplyEpoch ||
            widget.controller.activeHostKey != targetHost) {
          return;
        }
        if (!ok &&
            !widget.controller.threads
                .any((t) => t.threadId == target.threadId)) {
          return;
        }
      }
    }
    if (!mounted || epoch != _notificationApplyEpoch) return;
    await widget.controller.selectThread(target.threadId);
  }

  void _syncRootRouteState() {
    final nextInit = widget.controller.isInitialized;
    final nextLock = _appLock.isLoaded;
    final nextHome = widget.controller.shouldShowTaskHome;
    if (nextInit == _rootInitialized &&
        nextLock == _rootLockLoaded &&
        nextHome == _rootShowTaskHome) {
      return;
    }
    if (mounted) {
      setState(() {
        _rootInitialized = nextInit;
        _rootLockLoaded = nextLock;
        _rootShowTaskHome = nextHome;
      });
    }
  }

  void _onAppLockChanged() {
    _syncRootRouteState();
    _flushPendingNotificationIfReady();
  }

  @override
  void didUpdateWidget(covariant KiteonApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_syncRootRouteState);
      widget.controller.addListener(_syncRootRouteState);
      _rootInitialized = widget.controller.isInitialized;
      _rootLockLoaded = _appLock.isLoaded;
      _rootShowTaskHome = widget.controller.shouldShowTaskHome;
    }
  }

  void _syncNotificationPreference() {
    _notifications.setEnabled(_prefs.notificationsEnabled);
    _notifications.setIsZh(_prefs.locale.languageCode.toLowerCase() == 'zh');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lifecycle.detach();
    widget.controller.removeListener(_syncRootRouteState);
    _prefs.removeListener(_syncNotificationPreference);
    _appLock.removeListener(_onAppLockChanged);
    if (_ownsPrefs) _prefs.dispose();
    if (_ownsAppLock) _appLock.dispose();
    if (_ownsExternalQuotaStore) _externalQuotaStore.dispose();
    if (_ownsLocalCache) _localCache.dispose();
    if (_ownsDraftStore && widget.controller.draftStore == null) {
      _draftStore.dispose();
    }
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
          builder: (context, child) => KiteonUiPrefsScope(
            notifier: _prefs,
            child: AppLockGate(
              appLock: _appLock,
              strings: strings,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
          home: Builder(
            builder: (navContext) {
              final ctrl = widget.controller;
              if (!_rootInitialized || !_rootLockLoaded) {
                return const Scaffold(
                  body: Center(
                      child: CircularProgressIndicator(strokeWidth: 2)),
                );
              }
              if (!_rootShowTaskHome) {
                return PairingPage(
                  controller: ctrl,
                  strings: strings,
                  onToggleLocale: _prefs.toggleLocale,
                  onToggleTheme: () => _prefs.toggleThemeMode(
                    WidgetsBinding
                        .instance.platformDispatcher.platformBrightness,
                  ),
                  qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
                );
              }
              return TaskHomeShell(
                controller: ctrl,
                strings: strings,
                uiPrefs: _prefs,
                codeHighlightEnabled: _prefs.codeHighlightEnabled,
                followStreamingOutput: _prefs.followStreamingOutput,
                toolDetailsDisplayMode: _prefs.toolDetailsDisplayMode,
                groupConsecutiveTools: _prefs.groupConsecutiveTools,
                groupFailedTools: _prefs.groupFailedTools,
                autoDrainQueue: _prefs.autoDrainQueue,
                onToggleAutoDrain: () =>
                    _prefs.setAutoDrainQueue(!_prefs.autoDrainQueue),
                onOpenSettings: () => _openSettings(navContext),
                onOpenUsage: () => _openUsage(navContext),
                onPickImage: widget.onPickImage,
                qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
              );
            },
          ),
        );
      },
    );
  }
}
