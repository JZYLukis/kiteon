import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/system_gestures.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'backend_capability_card.dart';
import 'companion_inspector_pane.dart';
import 'conversation_pane.dart';
import 'host_switcher_sheet.dart';
import 'multi_pane_cockpit.dart';
import 'qr_scan_page.dart';
import 'task_home_chrome.dart';
import 'task_home_dialogs.dart';
import 'task_home_model.dart';
import 'task_home_multi_pane_state.dart';
import 'task_home_pane.dart';
import 'task_home_wide_workspace.dart';
import 'usage_quick_sheet.dart';

/// Primary Task Home shell supporting collapsible time-bucket grouping
/// (`Today` / `Yesterday` / `This Week` / `Earlier`) and `Workspaces` grouping,
/// clean top-bar Host Switcher with 3 high-frequency actions (`Search`,
/// `Settings`, `Usage`), collapsible dual-pane desktop-style sidebar at
/// `>= 600dp`, and narrow portrait cards + extended FAB at `< 600dp`.
class TaskHomeShell extends StatefulWidget {
  const TaskHomeShell({
    super.key,
    required this.controller,
    required this.strings,
    this.uiPrefs,
    this.codeHighlightEnabled = true,
    this.followStreamingOutput = true,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.groupConsecutiveTools = true,
    this.groupFailedTools = true,
    this.autoDrainQueue = true,
    this.onToggleAutoDrain,
    this.onOpenSettings,
    this.onOpenUsage,
    this.onPickImage,
    this.qrScannerSurfaceBuilder,
    this.homeNow,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final UiPrefsController? uiPrefs;
  final bool codeHighlightEnabled;
  final bool followStreamingOutput;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool groupConsecutiveTools;
  final bool groupFailedTools;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenUsage;
  final ImagePickerCallback? onPickImage;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;
  final DateTime? homeNow;

  @override
  State<TaskHomeShell> createState() => _TaskHomeShellState();
}

class _TaskHomeShellState extends State<TaskHomeShell>
    with WidgetsBindingObserver {
  final TextEditingController _promptController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  // Shared GlobalKey preserves ConversationPane state (pending attachments,
  // search query, expanded diff/tool states) across the 600dp layout breakpoint.
  final GlobalKey _conversationPaneKey = GlobalKey();

  final TaskHomeMultiPaneState _multiPane = TaskHomeMultiPaneState();
  final TaskHomeViewCaches _viewCaches = TaskHomeViewCaches();

  TaskHomeMode _mode = TaskHomeMode.recent;
  bool _searchOpen = false;
  bool _tabDropdownOpen = false;
  String _query = '';
  bool _paneCollapsed = false;
  bool? _lastSyncedPrefCollapsed;
  bool _hasUnfoldOverride = false;
  bool? _lastWideLayout;
  double? _lastLayoutWidth;
  double? _savedSidebarWidth;
  CompanionInspectorState? _inspector;
  bool _inspectorVisibleNow = false;
  bool _inPaneOverlayActive = false;
  double? _inspectorFraction;
  final Set<String> _collapsedGroups = {};
  final Map<String, int> _groupVisibleCounts = {};
  final Set<String> _fullyExpandedGroups = {};
  final Map<String, String> _sessionDismissedCapSigs = {};
  Set<String> _knownSavedHostPubs = {};
  String? _lastHostKey;
  String? _lastThreadId;
  String? _lastWorkspaceId;
  StreamSubscription<ThreadCompletionAlert>? _completionSub;
  ThreadCompletionAlert? _activeCompletionAlert;
  Timer? _completionAlertTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _seedPrefs();
    _lastHostKey = widget.controller.activeHostKey;
    _knownSavedHostPubs = {
      for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
    };
    _lastThreadId = widget.controller.selectedThreadId;
    _lastWorkspaceId = widget.controller.selectedWorkspaceId;
    widget.controller.addListener(_onControllerHostChanged);
    widget.uiPrefs?.addListener(_onUiPrefsChanged);
    _subscribeCompletionAlerts(widget.controller);
  }

  @override
  void didUpdateWidget(covariant TaskHomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerHostChanged);
      widget.controller.addListener(_onControllerHostChanged);
      _subscribeCompletionAlerts(widget.controller);
      _dismissCompletionAlert(notify: false);
      _lastHostKey = widget.controller.activeHostKey;
      _knownSavedHostPubs = {
        for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
      };
      _lastThreadId = widget.controller.selectedThreadId;
      _lastWorkspaceId = widget.controller.selectedWorkspaceId;
      _tabDropdownOpen = false;
      _inspector = null;
      _inspectorVisibleNow = false;
      _inPaneOverlayActive = false;
      unawaited(oldWidget.controller.setPinnedPaneThreads(const <String>[]));
      _resetMultiPaneState(clearControllerPins: true);
    }
    if (oldWidget.uiPrefs != widget.uiPrefs) {
      oldWidget.uiPrefs?.removeListener(_onUiPrefsChanged);
      widget.uiPrefs?.addListener(_onUiPrefsChanged);
      _seedPrefs();
    }
  }

  void _subscribeCompletionAlerts(SessionController controller) {
    unawaited(_completionSub?.cancel());
    _completionSub = controller.completionAlerts.listen(_onCompletionAlert);
  }

  void _onCompletionAlert(ThreadCompletionAlert alert) {
    if (!mounted) return;
    unawaited(HapticFeedback.lightImpact().catchError((Object _) {}));
    _completionAlertTimer?.cancel();
    setState(() => _activeCompletionAlert = alert);
    final duration = Duration(milliseconds: alert.isActiveThread ? 2600 : 4500);
    _completionAlertTimer = Timer(duration, () {
      if (!mounted) return;
      if (_activeCompletionAlert == alert) {
        setState(() => _activeCompletionAlert = null);
      }
    });
  }

  void _dismissCompletionAlert({bool notify = true}) {
    _completionAlertTimer?.cancel();
    _completionAlertTimer = null;
    if (_activeCompletionAlert == null) return;
    if (notify && mounted) {
      setState(() => _activeCompletionAlert = null);
    } else {
      _activeCompletionAlert = null;
    }
  }

  void _seedPrefs() {
    final prefs = widget.uiPrefs;
    if (prefs == null) return;
    _paneCollapsed = prefs.dualPaneCollapsed;
    _lastSyncedPrefCollapsed = prefs.dualPaneCollapsed;
    _hasUnfoldOverride = false;
    _savedSidebarWidth = prefs.dualPaneSidebarWidth;
    _collapsedGroups
      ..clear()
      ..addAll(prefs.homeCollapsedGroups);
  }

  void _onUiPrefsChanged() {
    if (!mounted) return;
    final prefs = widget.uiPrefs;
    if (prefs == null) return;
    final prefCollapsedChanged =
        prefs.dualPaneCollapsed != _lastSyncedPrefCollapsed;
    _lastSyncedPrefCollapsed = prefs.dualPaneCollapsed;
    final nextCollapsed = (prefCollapsedChanged && !_hasUnfoldOverride)
        ? prefs.dualPaneCollapsed
        : _paneCollapsed;
    final nextWidth = prefs.dualPaneSidebarWidth;
    final nextGroups = prefs.homeCollapsedGroups;
    final groupsEqual = nextGroups.length == _collapsedGroups.length &&
        nextGroups.every(_collapsedGroups.contains);
    if (nextCollapsed == _paneCollapsed &&
        nextWidth == _savedSidebarWidth &&
        groupsEqual) {
      return;
    }
    setState(() {
      _paneCollapsed = nextCollapsed;
      _savedSidebarWidth = nextWidth;
      _collapsedGroups
        ..clear()
        ..addAll(nextGroups);
    });
  }

  void _onControllerHostChanged() {
    if (!mounted) return;
    final currentSavedPubs = {
      for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
    };
    for (final removedPub in _knownSavedHostPubs.difference(currentSavedPubs)) {
      _sessionDismissedCapSigs.remove(removedPub);
      unawaited(
          widget.uiPrefs?.removeAcknowledgedBackendCapabilities(removedPub));
    }
    _knownSavedHostPubs = currentSavedPubs;
    final nextHost = widget.controller.activeHostKey;
    final nextThread = widget.controller.selectedThreadId;
    final nextWs = widget.controller.selectedWorkspaceId;
    var needsRebuild = false;
    if (nextThread != _lastThreadId || nextWs != _lastWorkspaceId) {
      _lastThreadId = nextThread;
      _lastWorkspaceId = nextWs;
      if (_tabDropdownOpen) {
        _tabDropdownOpen = false;
        needsRebuild = true;
      }
      if (_inspector != null && _inspector!.threadId != nextThread) {
        _inspector = null;
        needsRebuild = true;
      }
      final mp = _multiPane.reconcileSelectionChange(
        nextThread: nextThread,
        nextWorkspace: nextWs,
        lastWideLayout: _lastWideLayout,
      );
      if (mp.clearSearch) {
        _clearSearchState();
      }
      if (mp.resetWithPinClear) {
        _inPaneOverlayActive = false;
        unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
      } else if (mp.syncPins) {
        _multiPane.syncPinnedThreads(widget.controller);
      }
      if (mp.changed) {
        needsRebuild = true;
      }
      if (_activeCompletionAlert != null) {
        final dismissBgReached = !_activeCompletionAlert!.isActiveThread &&
            nextThread == _activeCompletionAlert!.threadId;
        final dismissLeftActive = _activeCompletionAlert!.isActiveThread &&
            nextThread != _activeCompletionAlert!.threadId;
        if (dismissBgReached || dismissLeftActive) {
          _dismissCompletionAlert(notify: false);
          needsRebuild = true;
        }
      }
    }
    if (nextHost != _lastHostKey) {
      _lastHostKey = nextHost;
      if (_multiPane.isMultiPane) {
        _resetMultiPaneState(clearControllerPins: true);
        needsRebuild = true;
      }
      if (_activeCompletionAlert != null) {
        _dismissCompletionAlert(notify: false);
        needsRebuild = true;
      }
      if (_tabDropdownOpen) {
        _tabDropdownOpen = false;
        needsRebuild = true;
      }
      if (_inspector != null) {
        _inspector = null;
        needsRebuild = true;
      }
      final hadExpansion =
          _groupVisibleCounts.isNotEmpty || _fullyExpandedGroups.isNotEmpty;
      if (hadExpansion) {
        _groupVisibleCounts.clear();
        _fullyExpandedGroups.clear();
        needsRebuild = true;
      }
      if (_searchOpen || _query.isNotEmpty) {
        _closeSearch();
        return;
      }
    } else if (_multiPane.isMultiPane &&
        widget.controller.connectionState ==
            KiteonConnectionState.disconnected &&
        widget.controller.threads.isEmpty &&
        widget.controller.pinnedPaneThreadIds.isEmpty) {
      // Explicit disconnect() cleared threads & pins while keeping activeHost;
      // reset multi-pane slots cleanly so reconnect never faces unpinned ghosts.
      _resetMultiPaneState();
      needsRebuild = true;
    } else if (_multiPane.isMultiPane &&
        (widget.controller.isConnected ||
            widget.controller.threads.isNotEmpty)) {
      final liveIds = {for (final t in widget.controller.threads) t.threadId};
      if (_multiPane.pruneMissingThreads(liveIds)) {
        _multiPane.syncPinnedThreads(widget.controller);
        needsRebuild = true;
      }
    }
    if (needsRebuild) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      SystemGestureExclusionBridge.invalidateCache();
      if (mounted) setState(() {});
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted) return false;
    if (event is! KeyDownEvent) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;

    // External keyboard Alt+1..4 focus switching in multi-pane mode (ADR 0009).
    if (_multiPane.visibleNow &&
        _multiPane.isMultiPane &&
        !_inspectorVisibleNow &&
        _multiPane.maximizedPaneIndex == null &&
        HardwareKeyboard.instance.isAltPressed) {
      final targetIdx = switch (event.logicalKey) {
        LogicalKeyboardKey.digit1 => 0,
        LogicalKeyboardKey.digit2 => 1,
        LogicalKeyboardKey.digit3 => 2,
        LogicalKeyboardKey.digit4 => 3,
        _ => -1,
      };
      if (targetIdx >= 0 && targetIdx < _multiPane.mode.slotCount) {
        _focusPane(targetIdx);
        return true;
      }
    }

    if (event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    if (_tabDropdownOpen) {
      setState(() => _tabDropdownOpen = false);
      return true;
    }
    if (_multiPane.overlaySidebarOpen) {
      _dismissMultiPaneOverlaySidebar();
      return true;
    }
    if (_multiPane.replyExpanded && _multiPane.visibleNow) {
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() => _multiPane.replyExpanded = false);
      return true;
    }
    // Let ConversationPane handle Escape for its own search/context overlay
    // before dismissing the docked Companion Inspector or sidebar search.
    if (_inPaneOverlayActive) {
      return false;
    }
    if (_inspector != null && _inspectorVisibleNow) {
      setState(() => _inspector = null);
      return true;
    }
    if (_multiPane.maximizedPaneIndex != null && _multiPane.isMultiPane) {
      setState(() => _multiPane.maximizedPaneIndex = null);
      return true;
    }
    if (_searchOpen) {
      _closeSearch();
      return true;
    }
    return false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    unawaited(SystemGestureExclusionBridge.clear());
    _completionAlertTimer?.cancel();
    _completionAlertTimer = null;
    unawaited(_completionSub?.cancel());
    _completionSub = null;
    widget.controller.removeListener(_onControllerHostChanged);
    widget.uiPrefs?.removeListener(_onUiPrefsChanged);
    _promptController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
    } else {
      final w = MediaQuery.maybeSizeOf(context)?.width ?? 0;
      setState(() {
        _searchOpen = true;
        if (_multiPane.visibleNow && w > 0 && w < 1080.0) {
          _multiPane.overlaySidebarOpen = true;
        } else if (_paneCollapsed) {
          _paneCollapsed = false;
        }
      });
    }
  }

  void _clearSearchState({bool deferControllerClear = false}) {
    final hadControllerText = _searchController.text.isNotEmpty;
    _searchOpen = false;
    _query = '';
    if (!hadControllerText) return;
    if (deferControllerClear) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_searchOpen && _searchController.text.isNotEmpty) {
          _searchController.clear();
        }
      });
    } else {
      _searchController.clear();
    }
  }

  void _closeSearch() {
    if (!_searchOpen && _query.isEmpty && _searchController.text.isEmpty) return;
    _searchController.clear();
    setState(() {
      _searchOpen = false;
      _query = '';
    });
  }

  void _dismissMultiPaneOverlaySidebar() {
    setState(() {
      _multiPane.overlaySidebarOpen = false;
      _clearSearchState();
    });
  }

  void _setPaneCollapsed(bool collapsed, {bool persist = true}) {
    if (collapsed && _searchOpen) {
      _closeSearch();
    }
    _hasUnfoldOverride = false;
    if (persist) {
      _lastSyncedPrefCollapsed = collapsed;
    }
    if (_paneCollapsed == collapsed) {
      if (persist) {
        unawaited(widget.uiPrefs?.setDualPaneCollapsed(collapsed));
      }
      return;
    }
    setState(() {
      _paneCollapsed = collapsed;
      // On foldable widths (< 1080dp), keep left sidebar and right inspector
      // mutually exclusive so both active panes retain generous width.
      if (!collapsed && _inspector != null) {
        final w = MediaQuery.maybeSizeOf(context)?.width ?? 0;
        if (w < 1080.0) {
          _inspector = null;
        }
      }
    });
    if (persist) {
      unawaited(widget.uiPrefs?.setDualPaneCollapsed(collapsed));
    }
  }

  void _togglePaneCollapsed() {
    final w = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    if (_multiPane.visibleNow && w > 0 && w < 1080.0 && _paneCollapsed) {
      setState(() {
        _multiPane.overlaySidebarOpen = !_multiPane.overlaySidebarOpen;
        if (!_multiPane.overlaySidebarOpen && _searchOpen) {
          _clearSearchState();
        }
      });
      return;
    }
    _setPaneCollapsed(!_paneCollapsed);
  }

  void _openInspector(CompanionInspectorState next) {
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    setState(() {
      _inspector = next;
      _multiPane.maximizedPaneIndex = null;
      _tabDropdownOpen = false;
      if (_multiPane.overlaySidebarOpen) {
        _multiPane.overlaySidebarOpen = false;
        _clearSearchState();
      }
      if (screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
        _clearSearchState();
      }
    });
  }

  void _closeInspector() {
    if (_inspector == null) return;
    setState(() => _inspector = null);
  }

  void _resetMultiPaneState({bool clearControllerPins = false}) {
    _multiPane.reset();
    _inPaneOverlayActive = false;
    if (clearControllerPins) {
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
    }
  }

  void _setMultiPaneLayout(MultiPaneLayoutMode nextMode) {
    final ctrl = widget.controller;
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    final res = _multiPane.applyLayoutMode(nextMode, ctrl);
    if (!res.changed) return;

    setState(() {
      if (res.clearSearch) {
        _clearSearchState();
      }
      if (res.closeTabDropdown) {
        _tabDropdownOpen = false;
      }
      if (res.closeInspector) {
        _inPaneOverlayActive = false;
        _inspector = null;
      }
      if (res.collapseSidebarIfFoldable && screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
        _clearSearchState();
      }
    });

    if (res.clearPins) {
      unawaited(ctrl.setPinnedPaneThreads(const <String>[]));
    } else if (res.syncPins) {
      _multiPane.syncPinnedThreads(ctrl);
    }
    if (res.selectThreadId != null &&
        ctrl.selectedThreadId != res.selectThreadId) {
      unawaited(ctrl.selectThread(res.selectThreadId!));
    }
  }

  void _focusPane(int index) {
    final res = _multiPane.focusPane(index);
    if (res.changed) {
      setState(() {});
    }
    if (res.selectThreadId != null &&
        widget.controller.selectedThreadId != res.selectThreadId) {
      unawaited(widget.controller.selectThread(res.selectThreadId!));
    }
  }

  void _toggleMaximizePane(int index) {
    final res = _multiPane.toggleMaximizePane(index);
    if (!res.changed) return;
    if (res.selectThreadId != null &&
        widget.controller.selectedThreadId != res.selectThreadId) {
      unawaited(widget.controller.selectThread(res.selectThreadId!));
    }
    setState(() {});
  }

  void _closePane(int index) {
    final res = _multiPane.closePane(
      index,
      fallbackSelectedThreadId: widget.controller.selectedThreadId,
    );
    if (!res.changed) return;
    setState(() {});
    if (res.clearPins) {
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
    } else if (res.syncPins) {
      _multiPane.syncPinnedThreads(widget.controller);
    }
    if (res.selectThreadId != null &&
        widget.controller.selectedThreadId != res.selectThreadId) {
      unawaited(widget.controller.selectThread(res.selectThreadId!));
    }
  }

  Future<void> _swapPaneThread(int paneIndex) async {
    if (!_multiPane.isMultiPane ||
        paneIndex < 0 ||
        paneIndex >= _multiPane.paneSlots.length) {
      return;
    }
    final origHostKey = widget.controller.activeHostKey;
    final picked = await showMultiPaneThreadPickerSheet(
      context: context,
      controller: widget.controller,
      currentSlots: _multiPane.paneSlots,
      targetPaneIndex: paneIndex,
      strings: widget.strings,
      now: widget.homeNow,
    );
    if (!mounted ||
        picked == null ||
        widget.controller.activeHostKey != origHostKey ||
        !_multiPane.isMultiPane ||
        paneIndex < 0 ||
        paneIndex >= _multiPane.paneSlots.length) {
      return;
    }
    if (picked.createNew) {
      await _showCreateThreadDialog(targetPaneIndex: paneIndex);
      return;
    }
    final nextTid = picked.threadId;
    if (nextTid == null || nextTid.isEmpty) return;
    setState(() => _multiPane.swapPaneThread(paneIndex, nextTid));
    _multiPane.syncPinnedThreads(widget.controller);
    if (widget.controller.selectedThreadId != nextTid) {
      unawaited(widget.controller.selectThread(nextTid));
    }
  }

  void _addThreadToSplitPane(String threadId) {
    final ctrl = widget.controller;
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    final res = _multiPane.addThreadToSplitPane(
      threadId,
      currentSelectedThreadId: ctrl.selectedThreadId,
    );
    if (!res.changed) {
      if (res.selectThreadId != null) {
        unawaited(ctrl.selectThread(res.selectThreadId!));
      }
      return;
    }
    setState(() {
      if (res.closeInspectorAndDropdown) {
        _tabDropdownOpen = false;
        _inspector = null;
      }
      if (res.collapseSidebarIfFoldable && screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
      }
    });
    if (res.syncPins) {
      _multiPane.syncPinnedThreads(ctrl);
    }
    if (res.selectThreadId != null &&
        ctrl.selectedThreadId != res.selectThreadId) {
      unawaited(ctrl.selectThread(res.selectThreadId!));
    }
  }

  void _onSelectThreadFromList(String threadId) {
    _closeSearch();
    if (!_multiPane.isMultiPane) {
      unawaited(widget.controller.selectThread(threadId));
      return;
    }
    final res = _multiPane.selectThreadFromList(threadId);
    if (res.focusExisting) {
      if (res.dismissOverlayOrMaximize) {
        setState(() {});
      }
      _focusPane(res.existingIndex!);
      return;
    }
    setState(() {});
    if (res.syncPins) {
      _multiPane.syncPinnedThreads(widget.controller);
    }
    unawaited(widget.controller.selectThread(threadId));
  }

  void _inspectFromMultiPane(
    String threadId,
    CompanionInspectorState next,
  ) {
    _multiPane.prepareForInspector(threadId);
    if (widget.controller.selectedThreadId != threadId) {
      unawaited(widget.controller.selectThread(threadId));
    }
    _openInspector(next);
  }

  void _toggleGroupCollapsed(String groupKey) {
    final nextCollapsed = !_collapsedGroups.contains(groupKey);
    setState(() {
      if (nextCollapsed) {
        _collapsedGroups.add(groupKey);
      } else {
        _collapsedGroups.remove(groupKey);
      }
    });
    unawaited(widget.uiPrefs?.setHomeGroupCollapsed(groupKey, nextCollapsed));
  }

  Future<void> _showCreateThreadDialog({
    WorkspaceDescriptor? lockedWorkspace,
    int? targetPaneIndex,
  }) =>
      runCreateThreadFlow(
        context,
        controller: widget.controller,
        strings: widget.strings,
        onNotice: _showNotice,
        lockedWorkspace: lockedWorkspace,
        onBeforeCreate: targetPaneIndex != null
            ? () {
                if (_multiPane.isMultiPane &&
                    targetPaneIndex >= 0 &&
                    targetPaneIndex < _multiPane.paneSlots.length) {
                  setState(() => _multiPane.focusedPaneIndex = targetPaneIndex);
                }
              }
            : null,
      );

  Future<void> _showCreateWorkspaceDialog({String? preselectedProjectId}) =>
      runCreateWorkspaceFlow(
        context,
        controller: widget.controller,
        strings: widget.strings,
        onNotice: _showNotice,
        preselectedProjectId: preselectedProjectId,
      );

  Future<void> _renameWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) =>
      runRenameWorkspaceFlow(
        context,
        controller: ctrl,
        workspace: workspace,
        strings: s,
        onNotice: _showNotice,
      );

  Future<void> _archiveWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) =>
      runArchiveWorkspaceFlow(
        context,
        controller: ctrl,
        workspace: workspace,
        strings: s,
        onNotice: _showNotice,
      );

  Future<void> _showWorkspaceActionsSheet(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) =>
      runWorkspaceActionsFlow(
        context,
        controller: ctrl,
        workspace: workspace,
        strings: s,
        onNotice: _showNotice,
      );

  void _acknowledgeCapabilityBanner(
      String hostKey, BackendCapabilitiesSnapshot snapshot) {
    final sig = capabilityBannerSignature(snapshot);
    setState(() {
      _sessionDismissedCapSigs[hostKey] = sig;
    });
    unawaited(widget.uiPrefs?.acknowledgeBackendCapabilities(hostKey, sig));
  }

  void _openBackendCapabilities(
      String hostKey, BackendCapabilitiesSnapshot snapshot) {
    _acknowledgeCapabilityBanner(hostKey, snapshot);
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(
      showBackendCapabilitiesSheet(
        context: context,
        controller: widget.controller,
        strings: widget.strings,
      ),
    );
  }

  void _openHostSwitcher() {
    FocusManager.instance.primaryFocus?.unfocus();
    showHostSwitcherSheet(
      context: context,
      controller: widget.controller,
      strings: widget.strings,
      qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
    );
  }

  void _openUsageQuickView() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (widget.onOpenUsage != null) {
      widget.onOpenUsage!();
      return;
    }
    unawaited(
      showUsageQuickSheet(
        context: context,
        controller: widget.controller,
        strings: widget.strings,
      ),
    );
  }

  void _showNotice(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _showThreadActionsSheet(
    SessionController ctrl,
    ThreadSummary thread,
    KiteonStrings s,
  ) =>
      runThreadActionsFlow(
        context,
        controller: ctrl,
        thread: thread,
        strings: s,
        onNotice: _showNotice,
        onAddToSplitPane: _addThreadToSplitPane,
      );

  Future<void> _renameThreadById(
          SessionController ctrl, ThreadSummary thread, KiteonStrings s) =>
      runRenameThreadFlow(
        context,
        controller: ctrl,
        thread: thread,
        strings: s,
        onNotice: _showNotice,
      );

  Future<void> _deleteThreadById(
          SessionController ctrl, ThreadSummary thread, KiteonStrings s) =>
      runDeleteThreadFlow(
        context,
        controller: ctrl,
        thread: thread,
        strings: s,
        onNotice: _showNotice,
      );

  @override
  Widget build(BuildContext context) {
    final content = _buildShell(context);
    final prefs = widget.uiPrefs;
    if (prefs != null && !identical(KiteonUiPrefsScope.readOf(context), prefs)) {
      return KiteonUiPrefsScope(notifier: prefs, child: content);
    }
    return content;
  }

  Widget _buildShell(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller,
        widget.controller.draftStore,
        widget.controller.sendQueueStore,
        widget.controller.readStateStore,
        widget.uiPrefs,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final mediaSize = MediaQuery.sizeOf(context);
        final width = mediaSize.width;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final wide = isWideLayout(width);
        final isTopRoute = ModalRoute.of(context)?.isCurrent ?? true;
        // Intent-aware unfold transition (ADR 0009):
        // Unfolding directly from an active narrow conversation auto-collapses
        // the left sidebar so tables/code/diffs immediately receive full width;
        // unfolding from Task Home shows dual-pane.
        final wasWide = _lastWideLayout;
        if (wasWide == false && wide) {
          _paneCollapsed = ctrl.hasOpenConversationOrWorkspace;
          _hasUnfoldOverride = true;
          if (_searchOpen || _query.isNotEmpty) {
            _clearSearchState(deferControllerClear: true);
          }
        }
        _lastWideLayout = wide;
        final activeTidForInspector = ctrl.selectedThreadId;
        final activeTimelineForInspector = activeTidForInspector != null
            ? ctrl.timelineFor(activeTidForInspector)
            : null;
        final activeInspectables = (wide && activeTidForInspector != null)
            ? _viewCaches.inspectablesFor(activeTimelineForInspector)
            : null;
        final inspectorActive = wide &&
            _inspector != null &&
            activeTidForInspector != null &&
            _inspector!.threadId == activeTidForInspector;
        _inspectorVisibleNow = inspectorActive;
        final viewingEmptyWorkspace =
            ctrl.selectedThreadId == null && ctrl.selectedWorkspaceId != null;
        final multiPaneGridActive = wide &&
            _multiPane.isMultiPane &&
            !inspectorActive &&
            _multiPane.maximizedPaneIndex == null &&
            !viewingEmptyWorkspace;
        final multiPaneImeBottomInset =
            (multiPaneGridActive && _multiPane.replyExpanded)
                ? MediaQuery.viewInsetsOf(context).bottom
                : 0.0;
        _multiPane.visibleNow = multiPaneGridActive;
        if (multiPaneGridActive) {
          _inPaneOverlayActive = false;
        }
        // Enforce < 1080dp mutual exclusion reactively on viewport shrink so
        // resizing down from >= 1080dp never crushes 3 panes or multi-pane grids.
        final shrunkBelowDesktop = _lastLayoutWidth != null &&
            _lastLayoutWidth! >= 1080.0 &&
            width < 1080.0;
        if (wide && width < 1080.0 && !_paneCollapsed) {
          if (inspectorActive ||
              (multiPaneGridActive && (shrunkBelowDesktop || width < 740.0))) {
            _paneCollapsed = true;
            if (_searchOpen || _query.isNotEmpty) {
              _clearSearchState(deferControllerClear: true);
            }
          }
        }
        _lastLayoutWidth = width;
        final canQuickOpenInspector = wide &&
            !inspectorActive &&
            !multiPaneGridActive &&
            activeTidForInspector != null &&
            (activeInspectables?.hasAny ?? false);
        if (!wide) {
          _multiPane.replyExpanded = false;
          if (_multiPane.overlaySidebarOpen ||
              (wasWide == true && (_searchOpen || _query.isNotEmpty))) {
            _clearSearchState(deferControllerClear: true);
          }
          _multiPane.overlaySidebarOpen = false;
          if (!ctrl.hasOpenConversationOrWorkspace && _multiPane.isMultiPane) {
            _resetMultiPaneState();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                unawaited(
                    widget.controller.setPinnedPaneThreads(const <String>[]));
              }
            });
          }
        } else if (!multiPaneGridActive || width >= 1080.0) {
          if (_multiPane.overlaySidebarOpen) {
            _multiPane.overlaySidebarOpen = false;
            if (_searchOpen || _query.isNotEmpty) {
              _clearSearchState(deferControllerClear: true);
            }
          }
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final stillTopRoute = ModalRoute.of(context)?.isCurrent ?? true;
          if (wide && stillTopRoute) {
            unawaited(
              SystemGestureExclusionBridge.sync(
                logicalSize: mediaSize,
                devicePixelRatio: dpr,
                leftEdge: _paneCollapsed,
                rightEdge: canQuickOpenInspector,
              ),
            );
          } else {
            unawaited(SystemGestureExclusionBridge.clear());
          }
        });
        final inNarrowConversation =
            !wide && ctrl.hasOpenConversationOrWorkspace;
        final inHierarchyWorkspacesMode = _mode == TaskHomeMode.workspaces &&
            ctrl.workspaceHierarchySupported;
        // Touch isTopRoute so lint sees the reactive route dependency explicitly.
        assert(isTopRoute || !isTopRoute);
        final hostLabel = ctrl.isDemoMode
            ? s.demoModeBadge
            : (ctrl.activeHost?.daemonName ??
                (ctrl.savedHosts.isNotEmpty
                    ? ctrl.savedHosts.first.daemonName
                    : s.appTitle));
        final hasRelayConfigured = ctrl.activeHost?.relayUrl != null &&
            ctrl.activeHost!.relayUrl!.isNotEmpty;

        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final appBarHeight = math.max(52.0, 18.0 + 34.0 * textScale);

        return PopScope(
          canPop: !inNarrowConversation &&
              !_searchOpen &&
              !_tabDropdownOpen &&
              !_multiPane.overlaySidebarOpen &&
              !inspectorActive &&
              !(_multiPane.replyExpanded && multiPaneGridActive) &&
              !(_multiPane.maximizedPaneIndex != null && wide),
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_tabDropdownOpen) {
              setState(() => _tabDropdownOpen = false);
              return;
            }
            if (_multiPane.overlaySidebarOpen) {
              _dismissMultiPaneOverlaySidebar();
              return;
            }
            if (_multiPane.replyExpanded && multiPaneGridActive) {
              FocusManager.instance.primaryFocus?.unfocus();
              setState(() => _multiPane.replyExpanded = false);
              return;
            }
            if (inspectorActive) {
              _closeInspector();
              return;
            }
            if (_multiPane.maximizedPaneIndex != null && wide) {
              setState(() => _multiPane.maximizedPaneIndex = null);
              return;
            }
            if (inNarrowConversation) {
              ctrl.selectThread(null);
              return;
            }
            if (_searchOpen) {
              _closeSearch();
            }
          },
          child: Scaffold(
            key: ValueKey(inNarrowConversation
                ? 'narrow_conversation_scaffold'
                : 'task_home_scaffold'),
            appBar: inNarrowConversation
                ? null
                : AppBar(
                    toolbarHeight: appBarHeight,
                    titleSpacing: 8,
                    title: TaskHomeHeaderTitle(
                      label: hostLabel,
                      subtitle: s.taskHomeSubtitle,
                      semanticsLabel: s.hostSwitcherSemantics,
                      state: ctrl.connectionState,
                      isDemo: ctrl.isDemoMode,
                      transport: ctrl.activeTransport,
                      hasRelayConfigured: hasRelayConfigured,
                      lanLabel: s.transportLan,
                      relayLabel: s.transportRelay,
                      onTap: _openHostSwitcher,
                    ),
                    actions: [
                      if (wide)
                        MultiPaneLayoutPickerButton(
                          mode: _multiPane.mode,
                          strings: s,
                          suspendedByOverlay: inspectorActive ||
                              _multiPane.maximizedPaneIndex != null ||
                              viewingEmptyWorkspace,
                          onSelected: _setMultiPaneLayout,
                        ),
                      IconButton(
                        key: const Key('home_search_toggle_btn'),
                        tooltip: s.searchTasksTooltip,
                        onPressed: _toggleSearch,
                        icon: Icon(
                          Icons.search,
                          size: 21,
                          color:
                              _searchOpen ? c.brandAccentBright : c.foreground,
                        ),
                      ),
                      if (widget.onOpenSettings != null)
                        IconButton(
                          key: const Key('settings_btn'),
                          tooltip: s.settingsTitle,
                          onPressed: widget.onOpenSettings,
                          icon: const Icon(Icons.settings_outlined, size: 21),
                        ),
                      IconButton(
                        key: const Key('usage_quick_entry_btn'),
                        tooltip: s.usageQuickTooltip,
                        onPressed: _openUsageQuickView,
                        icon: const Icon(Icons.data_usage, size: 21),
                      ),
                      const SizedBox(width: 2),
                    ],
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(1),
                      child: Container(height: 1, color: c.border),
                    ),
                  ),
            floatingActionButton: (!wide &&
                    !inNarrowConversation &&
                    ctrl.isConnected &&
                    !_searchOpen)
                ? FloatingActionButton.extended(
                    key: Key(inHierarchyWorkspacesMode
                        ? 'create_workspace_btn'
                        : 'create_thread_btn'),
                    backgroundColor: c.brandAccent,
                    foregroundColor: c.onBrandAccent,
                    onPressed: ctrl.isBusy
                        ? null
                        : (inHierarchyWorkspacesMode
                            ? () => unawaited(_showCreateWorkspaceDialog())
                            : _showCreateThreadDialog),
                    icon: const Icon(Icons.add, size: 20),
                    label: Text(
                      inHierarchyWorkspacesMode
                          ? s.newWorkspaceAction
                          : s.newThreadShort,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  )
                : null,
            body: SafeArea(
              top: inNarrowConversation,
              bottom: false,
              child: Column(
                children: [
                  TaskHomeStatusBanners(
                    controller: ctrl,
                    strings: s,
                    uiPrefs: widget.uiPrefs,
                    sessionDismissedCapSigs: _sessionDismissedCapSigs,
                    onInspectCapabilities: _openBackendCapabilities,
                    onDismissCapabilities: _acknowledgeCapabilityBanner,
                  ),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: wide
                              ? WideTaskWorkspace(
                                  controller: ctrl,
                                  promptController: _promptController,
                                  conversationPaneKey: _conversationPaneKey,
                                  strings: s,
                                  hostLabel: hostLabel,
                                  width: width,
                                  paneCollapsed: _paneCollapsed,
                                  savedSidebarWidth: _savedSidebarWidth,
                                  multiPaneMode: _multiPane.mode,
                                  paneSlots: _multiPane.paneSlots,
                                  focusedPaneIndex: _multiPane.focusedPaneIndex,
                                  maximizedPaneIndex:
                                      _multiPane.maximizedPaneIndex,
                                  multiPaneGridActive: multiPaneGridActive,
                                  multiPaneReplyExpanded:
                                      _multiPane.replyExpanded,
                                  multiPaneImeBottomInset:
                                      multiPaneImeBottomInset,
                                  multiPaneOverlaySidebarOpen:
                                      _multiPane.overlaySidebarOpen,
                                  inspector: _inspector,
                                  inspectorActive: inspectorActive,
                                  canQuickOpenInspector: canQuickOpenInspector,
                                  activeInspectables: activeInspectables,
                                  activeThreadIdForInspector:
                                      activeTidForInspector,
                                  inspectorFraction: _inspectorFraction,
                                  tabDropdownOpen: _tabDropdownOpen,
                                  sidebarBuilder: (_) =>
                                      _buildTaskHomePane(ctrl, s, compact: true),
                                  codeHighlightEnabled:
                                      widget.codeHighlightEnabled,
                                  followStreamingOutput:
                                      widget.followStreamingOutput,
                                  toolDetailsDisplayMode:
                                      widget.toolDetailsDisplayMode,
                                  groupConsecutiveTools:
                                      widget.groupConsecutiveTools,
                                  groupFailedTools: widget.groupFailedTools,
                                  autoDrainQueue: widget.autoDrainQueue,
                                  onToggleAutoDrain: widget.onToggleAutoDrain,
                                  onPickImage: widget.onPickImage,
                                  homeNow: widget.homeNow,
                                  onSetPaneCollapsed: _setPaneCollapsed,
                                  onTogglePaneCollapsed: _togglePaneCollapsed,
                                  onSidebarWidthSaved: (clamped) {
                                    setState(() => _savedSidebarWidth = clamped);
                                    unawaited(widget.uiPrefs
                                        ?.setDualPaneSidebarWidth(clamped));
                                  },
                                  onDismissOverlaySidebar:
                                      _dismissMultiPaneOverlaySidebar,
                                  onMultiPaneReplyExpandedChanged: (expanded) {
                                    if (_multiPane.replyExpanded != expanded &&
                                        mounted) {
                                      setState(() =>
                                          _multiPane.replyExpanded = expanded);
                                    }
                                  },
                                  onFocusPane: _focusPane,
                                  onToggleMaximizePane: _toggleMaximizePane,
                                  onClosePane: _closePane,
                                  onSwapPaneThread: (idx) =>
                                      unawaited(_swapPaneThread(idx)),
                                  onCreateThreadForPane: (idx) => unawaited(
                                      _showCreateThreadDialog(
                                          targetPaneIndex: idx)),
                                  onInspectFromMultiPane: _inspectFromMultiPane,
                                  onOpenInspector: _openInspector,
                                  onInspectorStateChanged: (next) =>
                                      setState(() => _inspector = next),
                                  onCloseInspector: _closeInspector,
                                  onInspectorFractionChanged: (nextFraction) =>
                                      setState(() =>
                                          _inspectorFraction = nextFraction),
                                  onCreateThread: _showCreateThreadDialog,
                                  onCreateTabInWorkspace: (ws) => unawaited(
                                      _showCreateThreadDialog(
                                          lockedWorkspace: ws)),
                                  onRenameWorkspace: (ws) => unawaited(
                                      _renameWorkspace(ctrl, ws, s)),
                                  onArchiveWorkspace: (ws) => unawaited(
                                      _archiveWorkspace(ctrl, ws, s)),
                                  onRenameThread: (t) =>
                                      _renameThreadById(ctrl, t, s),
                                  onDeleteThread: (t) =>
                                      _deleteThreadById(ctrl, t, s),
                                  onTabDropdownOpenChanged: (open) {
                                    if (_tabDropdownOpen != open && mounted) {
                                      setState(() => _tabDropdownOpen = open);
                                    }
                                  },
                                  onInPaneOverlayChanged: (active) {
                                    _inPaneOverlayActive = active;
                                  },
                                  onRestoreMaximizedGrid: () => setState(
                                      () => _multiPane.maximizedPaneIndex = null),
                                )
                              : !ctrl.hasOpenConversationOrWorkspace
                                  ? KeyedSubtree(
                                      key: const Key('narrow_thread_list'),
                                      child: _buildTaskHomePane(ctrl, s,
                                          compact: false),
                                    )
                                  : KeyedSubtree(
                                      key: const Key('narrow_conversation_pane'),
                                      child: ConversationPane(
                                        key: _conversationPaneKey,
                                        controller: ctrl,
                                        promptController: _promptController,
                                        strings: s,
                                        showBackButton: true,
                                        hostLabel: hostLabel,
                                        codeHighlightEnabled:
                                            widget.codeHighlightEnabled,
                                        followStreamingOutput:
                                            widget.followStreamingOutput,
                                        toolDetailsDisplayMode:
                                            widget.toolDetailsDisplayMode,
                                        groupConsecutiveTools:
                                            widget.groupConsecutiveTools,
                                        groupFailedTools:
                                            widget.groupFailedTools,
                                        autoDrainQueue: widget.autoDrainQueue,
                                        onToggleAutoDrain:
                                            widget.onToggleAutoDrain,
                                        onPickImage: widget.onPickImage,
                                        onRenameThread: (t) =>
                                            _renameThreadById(ctrl, t, s),
                                        onDeleteThread: (t) =>
                                            _deleteThreadById(ctrl, t, s),
                                        onCreateTabInWorkspace: (ws) =>
                                            unawaited(_showCreateThreadDialog(
                                                lockedWorkspace: ws)),
                                        onRenameWorkspace: (ws) => unawaited(
                                            _renameWorkspace(ctrl, ws, s)),
                                        onArchiveWorkspace: (ws) => unawaited(
                                            _archiveWorkspace(ctrl, ws, s)),
                                        tabDropdownOpen: _tabDropdownOpen,
                                        onTabDropdownOpenChanged: (open) {
                                          if (_tabDropdownOpen != open &&
                                              mounted) {
                                            setState(
                                                () => _tabDropdownOpen = open);
                                          }
                                        },
                                        now: widget.homeNow,
                                      ),
                                    ),
                        ),
                        if (_activeCompletionAlert != null)
                          Positioned(
                            top: inNarrowConversation
                                ? (46.0 + 14.0 * textScale)
                                : 8.0,
                            left: 10,
                            right: 10,
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 480),
                                child: CompletionAlertBanner(
                                  alert: _activeCompletionAlert!,
                                  strings: s,
                                  onDismiss: _dismissCompletionAlert,
                                  onOpen: _activeCompletionAlert!.isActiveThread
                                      ? null
                                      : () {
                                          final tid =
                                              _activeCompletionAlert!.threadId;
                                          _dismissCompletionAlert();
                                          _closeSearch();
                                          unawaited(ctrl.selectThread(tid));
                                        },
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTaskHomePane(
    SessionController ctrl,
    KiteonStrings s, {
    required bool compact,
  }) {
    return TaskHomePane(
      controller: ctrl,
      strings: s,
      compact: compact,
      items: _viewCaches.buildItems(
        controller: ctrl,
        strings: s,
        mode: _mode,
        query: _query,
        collapsedGroups: _collapsedGroups,
        groupVisibleCounts: _groupVisibleCounts,
        fullyExpandedGroups: _fullyExpandedGroups,
        now: widget.homeNow,
      ),
      mode: _mode,
      searchOpen: _searchOpen,
      searchController: _searchController,
      query: _query,
      multiPaneMode: _multiPane.mode,
      paneSlots: _multiPane.paneSlots,
      homeNow: widget.homeNow,
      onSearchChanged: (v) => setState(() => _query = v),
      onCloseSearch: _closeSearch,
      onModeChanged: (next) => setState(() => _mode = next),
      onTogglePaneCollapsed: _togglePaneCollapsed,
      onCreateWorkspace: ({preselectedProjectId}) => unawaited(
        _showCreateWorkspaceDialog(preselectedProjectId: preselectedProjectId),
      ),
      onCreateThread: _showCreateThreadDialog,
      onToggleGroupCollapsed: _toggleGroupCollapsed,
      onShowMoreGroup: (gKey, remainingCount) {
        setState(() {
          final base =
              _groupVisibleCounts[gKey] ?? taskHomeGroupDefaultVisible(gKey);
          if (base < 0 || remainingCount <= 5) {
            _fullyExpandedGroups.add(gKey);
          } else {
            _groupVisibleCounts[gKey] = base + 5;
          }
        });
      },
      onExpandAllGroup: (gKey) =>
          setState(() => _fullyExpandedGroups.add(gKey)),
      onSelectWorkspace: (workspaceId) {
        _closeSearch();
        unawaited(ctrl.selectWorkspace(workspaceId));
      },
      onShowWorkspaceActions: (workspace) =>
          unawaited(_showWorkspaceActionsSheet(ctrl, workspace, s)),
      onSelectCompactThread: _onSelectThreadFromList,
      onSelectNarrowThread: (threadId) {
        _closeSearch();
        unawaited(ctrl.selectThread(threadId));
      },
      onShowThreadActions: (thread) =>
          unawaited(_showThreadActionsSheet(ctrl, thread, s)),
    );
  }
}
