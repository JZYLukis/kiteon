import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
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
import 'status_badge.dart';
import 'task_home_model.dart';
import 'usage_quick_sheet.dart';
import 'wide_layout_widgets.dart';
import 'workspace_dialogs.dart';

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
  double? _draggingSidebarWidth;
  double? _dividerDragOriginX;
  double? _dividerDragOriginWidth;
  double? _sidebarDragDownX;
  double _sidebarDragLastX = 0.0;
  double? _convDragDownX;
  double _convDragLastX = 0.0;
  final Map<int, Offset> _sidebarPointerDown = {};
  CompanionInspectorState? _inspector;
  bool _inspectorVisibleNow = false;
  bool _inPaneOverlayActive = false;
  double? _inspectorFraction;
  double? _draggingInspectorWidth;
  MultiPaneLayoutMode _multiPaneMode = MultiPaneLayoutMode.single;
  List<String?> _paneSlots = <String?>[null];
  int _focusedPaneIndex = 0;
  int? _maximizedPaneIndex;
  bool _multiPaneReplyExpanded = false;
  bool _multiPaneVisibleNow = false;
  bool _multiPaneOverlaySidebarOpen = false;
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

  ThreadTimelineState? _cachedInspectablesTimeline;
  int _cachedInspectablesRev = -1;
  ThreadInspectableSummary? _cachedInspectablesSummary;

  List<ThreadSummary>? _cachedHomeThreads;
  List<ProjectDescriptor>? _cachedHomeProjects;
  List<WorkspaceDescriptor>? _cachedHomeWorkspaces;
  TaskHomeMode? _cachedHomeMode;
  bool _cachedHomeHierarchy = false;
  String _cachedHomeQuery = '';
  Set<String> _cachedHomeCollapsed = const {};
  Map<String, int> _cachedHomeVisibleCounts = const {};
  Set<String> _cachedHomeFullyExpanded = const {};
  Set<String> _cachedHomeUnread = const {};
  DateTime? _cachedHomeNow;
  int _cachedHomeDayStamp = -1;
  bool _cachedHomeIsZh = false;
  List<TaskHomeItem> _cachedHomeItems = const [];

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
      _draggingInspectorWidth = null;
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
    final nextCollapsed =
        (prefCollapsedChanged && !_hasUnfoldOverride)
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
        _draggingInspectorWidth = null;
        needsRebuild = true;
      }
      if (_multiPaneMode.isMultiPane && nextThread != null) {
        final existingIdx = _paneSlots.indexOf(nextThread);
        if (existingIdx >= 0) {
          if (_focusedPaneIndex != existingIdx) {
            _focusedPaneIndex = existingIdx;
            needsRebuild = true;
          }
          if (_maximizedPaneIndex != null &&
              _maximizedPaneIndex != existingIdx) {
            _maximizedPaneIndex = existingIdx;
            needsRebuild = true;
          }
        } else if (_focusedPaneIndex >= 0 &&
            _focusedPaneIndex < _paneSlots.length) {
          _paneSlots[_focusedPaneIndex] = nextThread;
          if (_maximizedPaneIndex != null &&
              _maximizedPaneIndex != _focusedPaneIndex) {
            _maximizedPaneIndex = _focusedPaneIndex;
          }
          _syncPinnedPaneThreadsToController();
          needsRebuild = true;
        }
      } else if (_multiPaneMode.isMultiPane &&
          nextThread == null &&
          nextWs != null) {
        if (_multiPaneOverlaySidebarOpen || _multiPaneReplyExpanded) {
          _multiPaneOverlaySidebarOpen = false;
          _multiPaneReplyExpanded = false;
          _clearSearchState();
          needsRebuild = true;
        }
      } else if (_multiPaneMode.isMultiPane &&
          nextThread == null &&
          nextWs == null &&
          _lastWideLayout == false) {
        // Returning all the way back to narrow Task Home while folded exits
        // multi-pane cleanly so background subscriptions release and unfolding
        // later lands on Dual-Pane Task Home rather than forcing the old grid.
        _resetMultiPaneState(clearControllerPins: true);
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
      if (_multiPaneMode.isMultiPane) {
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
        _draggingInspectorWidth = null;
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
    } else if (_multiPaneMode.isMultiPane &&
        widget.controller.connectionState ==
            KiteonConnectionState.disconnected &&
        widget.controller.threads.isEmpty &&
        widget.controller.pinnedPaneThreadIds.isEmpty) {
      // Explicit disconnect() cleared threads & pins while keeping activeHost;
      // reset multi-pane slots cleanly so reconnect never faces unpinned ghosts.
      _resetMultiPaneState();
      needsRebuild = true;
    } else if (_multiPaneMode.isMultiPane &&
        (widget.controller.isConnected ||
            widget.controller.threads.isNotEmpty)) {
      final liveIds = {for (final t in widget.controller.threads) t.threadId};
      var pruned = false;
      for (var i = 0; i < _paneSlots.length; i++) {
        final tid = _paneSlots[i];
        if (tid != null && !liveIds.contains(tid)) {
          _paneSlots[i] = null;
          pruned = true;
        }
      }
      if (_maximizedPaneIndex != null &&
          (_maximizedPaneIndex! >= _paneSlots.length ||
              _paneSlots[_maximizedPaneIndex!] == null)) {
        _maximizedPaneIndex = null;
        pruned = true;
      }
      if (pruned) {
        _syncPinnedPaneThreadsToController();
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
    if (_multiPaneVisibleNow &&
        _multiPaneMode.isMultiPane &&
        !_inspectorVisibleNow &&
        _maximizedPaneIndex == null &&
        HardwareKeyboard.instance.isAltPressed) {
      final targetIdx = switch (event.logicalKey) {
        LogicalKeyboardKey.digit1 => 0,
        LogicalKeyboardKey.digit2 => 1,
        LogicalKeyboardKey.digit3 => 2,
        LogicalKeyboardKey.digit4 => 3,
        _ => -1,
      };
      if (targetIdx >= 0 && targetIdx < _multiPaneMode.slotCount) {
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
    if (_multiPaneOverlaySidebarOpen) {
      setState(() {
        _multiPaneOverlaySidebarOpen = false;
        if (_searchOpen) {
          _searchController.clear();
          _searchOpen = false;
          _query = '';
        }
      });
      return true;
    }
    if (_multiPaneReplyExpanded && _multiPaneVisibleNow) {
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() => _multiPaneReplyExpanded = false);
      return true;
    }
    // Let ConversationPane handle Escape for its own search/context overlay
    // before dismissing the docked Companion Inspector or sidebar search.
    if (_inPaneOverlayActive) {
      return false;
    }
    if (_inspector != null && _inspectorVisibleNow) {
      setState(() {
        _inspector = null;
        _draggingInspectorWidth = null;
      });
      return true;
    }
    if (_maximizedPaneIndex != null && _multiPaneMode.isMultiPane) {
      setState(() => _maximizedPaneIndex = null);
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
        if (_multiPaneVisibleNow && w > 0 && w < 1080.0) {
          _multiPaneOverlaySidebarOpen = true;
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

  void _setPaneCollapsed(bool collapsed, {bool persist = true}) {
    if (collapsed && _searchOpen) {
      _closeSearch();
    }
    _hasUnfoldOverride = false;
    if (persist) {
      _lastSyncedPrefCollapsed = collapsed;
    }
    if (_paneCollapsed == collapsed && _draggingSidebarWidth == null) {
      if (persist) {
        unawaited(widget.uiPrefs?.setDualPaneCollapsed(collapsed));
      }
      return;
    }
    setState(() {
      _paneCollapsed = collapsed;
      _draggingSidebarWidth = null;
      // On foldable widths (< 1080dp), keep left sidebar and right inspector
      // mutually exclusive so both active panes retain generous width.
      if (!collapsed && _inspector != null) {
        final w = MediaQuery.maybeSizeOf(context)?.width ?? 0;
        if (w < 1080.0) {
          _inspector = null;
          _draggingInspectorWidth = null;
        }
      }
    });
    if (persist) {
      unawaited(widget.uiPrefs?.setDualPaneCollapsed(collapsed));
    }
  }

  void _togglePaneCollapsed() {
    final w = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    if (_multiPaneVisibleNow && w > 0 && w < 1080.0 && _paneCollapsed) {
      setState(() {
        _multiPaneOverlaySidebarOpen = !_multiPaneOverlaySidebarOpen;
        if (!_multiPaneOverlaySidebarOpen && _searchOpen) {
          _searchController.clear();
          _searchOpen = false;
          _query = '';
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
      _draggingInspectorWidth = null;
      _maximizedPaneIndex = null;
      _tabDropdownOpen = false;
      if (_multiPaneOverlaySidebarOpen) {
        _multiPaneOverlaySidebarOpen = false;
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
    if (_inspector == null && _draggingInspectorWidth == null) return;
    setState(() {
      _inspector = null;
      _draggingInspectorWidth = null;
    });
  }

  void _resetMultiPaneState({bool clearControllerPins = false}) {
    _multiPaneMode = MultiPaneLayoutMode.single;
    _paneSlots = <String?>[null];
    _focusedPaneIndex = 0;
    _maximizedPaneIndex = null;
    _multiPaneReplyExpanded = false;
    _multiPaneVisibleNow = false;
    _multiPaneOverlaySidebarOpen = false;
    _inPaneOverlayActive = false;
    if (clearControllerPins) {
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
    }
  }

  void _syncPinnedPaneThreadsToController() {
    if (!_multiPaneMode.isMultiPane) {
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
      return;
    }
    final pinned = <String>[
      for (final tid in _paneSlots)
        if (tid != null && tid.isNotEmpty) tid,
    ];
    unawaited(widget.controller.setPinnedPaneThreads(pinned));
  }

  List<String> _prioritizedAutoFillThreadIds(Set<String> excludeIds) {
    final candidates = widget.controller.threads
        .where((t) => !excludeIds.contains(t.threadId))
        .toList();
    int statusRank(ThreadSummary t) {
      final st = widget.controller.displayStatusForThread(t);
      if (st == 'waiting_permission') return 0;
      if (st == 'running') return 1;
      return 2;
    }

    candidates.sort((a, b) {
      final r = statusRank(a).compareTo(statusRank(b));
      if (r != 0) return r;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    return candidates.map((t) => t.threadId).toList(growable: false);
  }

  void _setMultiPaneLayout(MultiPaneLayoutMode nextMode) {
    final ctrl = widget.controller;
    if (nextMode == _multiPaneMode && _maximizedPaneIndex == null) return;
    final currentFocusedTid =
        (_focusedPaneIndex >= 0 && _focusedPaneIndex < _paneSlots.length
                ? _paneSlots[_focusedPaneIndex]
                : null) ??
            ctrl.selectedThreadId;

    if (nextMode == MultiPaneLayoutMode.single) {
      setState(() {
        _multiPaneMode = MultiPaneLayoutMode.single;
        _paneSlots = <String?>[currentFocusedTid];
        _focusedPaneIndex = 0;
        _maximizedPaneIndex = null;
        _multiPaneReplyExpanded = false;
        if (_multiPaneOverlaySidebarOpen) {
          _multiPaneOverlaySidebarOpen = false;
          _clearSearchState();
        }
        _tabDropdownOpen = false;
      });
      unawaited(ctrl.setPinnedPaneThreads(const <String>[]));
      if (currentFocusedTid != null &&
          ctrl.selectedThreadId != currentFocusedTid) {
        unawaited(ctrl.selectThread(currentFocusedTid));
      }
      return;
    }

    final existing = <String>[];
    if (_multiPaneMode.isMultiPane) {
      for (final tid in _paneSlots) {
        if (tid != null && tid.isNotEmpty && !existing.contains(tid)) {
          existing.add(tid);
        }
      }
    } else if (currentFocusedTid != null && currentFocusedTid.isNotEmpty) {
      existing.add(currentFocusedTid);
    }

    final fillPool = _prioritizedAutoFillThreadIds(existing.toSet());
    final nextSlots = List<String?>.filled(nextMode.slotCount, null);
    var cursor = 0;
    for (final tid in existing) {
      if (cursor >= nextSlots.length) break;
      nextSlots[cursor++] = tid;
    }
    for (final tid in fillPool) {
      if (cursor >= nextSlots.length) break;
      nextSlots[cursor++] = tid;
    }

    var nextFocused = _focusedPaneIndex.clamp(0, nextMode.slotCount - 1);
    if (nextSlots[nextFocused] == null && nextSlots.first != null) {
      nextFocused = 0;
    }
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;

    setState(() {
      _multiPaneMode = nextMode;
      _paneSlots = nextSlots;
      _focusedPaneIndex = nextFocused;
      _maximizedPaneIndex = null;
      _multiPaneReplyExpanded = false;
      if (_multiPaneOverlaySidebarOpen) {
        _multiPaneOverlaySidebarOpen = false;
        _clearSearchState();
      }
      _tabDropdownOpen = false;
      _inPaneOverlayActive = false;
      _inspector = null;
      _draggingInspectorWidth = null;
      if (screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
        _draggingSidebarWidth = null;
        _clearSearchState();
      }
    });
    _syncPinnedPaneThreadsToController();
    final targetTid = nextSlots[nextFocused];
    if (targetTid != null && ctrl.selectedThreadId != targetTid) {
      unawaited(ctrl.selectThread(targetTid));
    }
  }

  void _focusPane(int index) {
    if (index < 0 || index >= _paneSlots.length) return;
    final tid = _paneSlots[index];
    if (_focusedPaneIndex != index) {
      setState(() => _focusedPaneIndex = index);
    }
    if (tid != null && widget.controller.selectedThreadId != tid) {
      unawaited(widget.controller.selectThread(tid));
    }
  }

  void _toggleMaximizePane(int index) {
    if (!_multiPaneMode.isMultiPane ||
        index < 0 ||
        index >= _paneSlots.length) {
      return;
    }
    if (_maximizedPaneIndex == index) {
      setState(() {
        _maximizedPaneIndex = null;
        _multiPaneReplyExpanded = false;
      });
      return;
    }
    final tid = _paneSlots[index];
    if (tid != null && widget.controller.selectedThreadId != tid) {
      unawaited(widget.controller.selectThread(tid));
    }
    setState(() {
      _focusedPaneIndex = index;
      _maximizedPaneIndex = index;
      _multiPaneReplyExpanded = false;
      _multiPaneOverlaySidebarOpen = false;
    });
  }

  void _closePane(int index) {
    if (!_multiPaneMode.isMultiPane ||
        index < 0 ||
        index >= _paneSlots.length) {
      return;
    }
    final remaining = List<String?>.of(_paneSlots)..removeAt(index);
    final nextMode = _multiPaneMode.shrunkModeAfterClose;
    if (nextMode == MultiPaneLayoutMode.single) {
      final keepTid = remaining.whereType<String>().firstOrNull ??
          widget.controller.selectedThreadId;
      setState(() {
        _multiPaneMode = MultiPaneLayoutMode.single;
        _paneSlots = <String?>[keepTid];
        _focusedPaneIndex = 0;
        _maximizedPaneIndex = null;
        _multiPaneReplyExpanded = false;
      });
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
      if (keepTid != null && widget.controller.selectedThreadId != keepTid) {
        unawaited(widget.controller.selectThread(keepTid));
      }
      return;
    }

    while (remaining.length < nextMode.slotCount) {
      remaining.add(null);
    }
    if (remaining.length > nextMode.slotCount) {
      remaining.removeRange(nextMode.slotCount, remaining.length);
    }
    var nextFocused = _focusedPaneIndex;
    if (index < nextFocused) {
      nextFocused -= 1;
    }
    nextFocused = nextFocused.clamp(0, nextMode.slotCount - 1);
    if (remaining[nextFocused] == null) {
      final firstFilled = remaining.indexWhere((t) => t != null);
      if (firstFilled >= 0) nextFocused = firstFilled;
    }
    setState(() {
      _multiPaneMode = nextMode;
      _paneSlots = remaining;
      _focusedPaneIndex = nextFocused;
      _maximizedPaneIndex = null;
      _multiPaneReplyExpanded = false;
    });
    _syncPinnedPaneThreadsToController();
    final targetTid = remaining[nextFocused];
    if (targetTid != null && widget.controller.selectedThreadId != targetTid) {
      unawaited(widget.controller.selectThread(targetTid));
    }
  }

  Future<void> _swapPaneThread(int paneIndex) async {
    if (!_multiPaneMode.isMultiPane ||
        paneIndex < 0 ||
        paneIndex >= _paneSlots.length) {
      return;
    }
    final origHostKey = widget.controller.activeHostKey;
    final picked = await showMultiPaneThreadPickerSheet(
      context: context,
      controller: widget.controller,
      currentSlots: _paneSlots,
      targetPaneIndex: paneIndex,
      strings: widget.strings,
      now: widget.homeNow,
    );
    if (!mounted ||
        picked == null ||
        widget.controller.activeHostKey != origHostKey ||
        !_multiPaneMode.isMultiPane ||
        paneIndex < 0 ||
        paneIndex >= _paneSlots.length) {
      return;
    }
    if (picked.createNew) {
      await _showCreateThreadDialog(targetPaneIndex: paneIndex);
      return;
    }
    final nextTid = picked.threadId;
    if (nextTid == null || nextTid.isEmpty) return;
    setState(() {
      final prevInTarget = _paneSlots[paneIndex];
      final existingIdx = _paneSlots.indexOf(nextTid);
      if (existingIdx >= 0 && existingIdx != paneIndex) {
        _paneSlots[existingIdx] = prevInTarget;
      }
      _paneSlots[paneIndex] = nextTid;
      _focusedPaneIndex = paneIndex;
    });
    _syncPinnedPaneThreadsToController();
    if (widget.controller.selectedThreadId != nextTid) {
      unawaited(widget.controller.selectThread(nextTid));
    }
  }

  void _addThreadToSplitPane(String threadId) {
    final ctrl = widget.controller;
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    if (_multiPaneMode.isMultiPane) {
      final existingIdx = _paneSlots.indexOf(threadId);
      if (existingIdx >= 0) {
        setState(() {
          _focusedPaneIndex = existingIdx;
          _maximizedPaneIndex = null;
          _multiPaneOverlaySidebarOpen = false;
          _tabDropdownOpen = false;
          _inspector = null;
          _draggingInspectorWidth = null;
        });
        if (ctrl.selectedThreadId != threadId) {
          unawaited(ctrl.selectThread(threadId));
        }
        return;
      }
      final emptyIdx = _paneSlots.indexOf(null);
      if (emptyIdx >= 0) {
        setState(() {
          _paneSlots[emptyIdx] = threadId;
          _focusedPaneIndex = emptyIdx;
          _maximizedPaneIndex = null;
          _multiPaneOverlaySidebarOpen = false;
          _tabDropdownOpen = false;
          _inspector = null;
          _draggingInspectorWidth = null;
        });
        _syncPinnedPaneThreadsToController();
        if (ctrl.selectedThreadId != threadId) {
          unawaited(ctrl.selectThread(threadId));
        }
        return;
      }
      if (_multiPaneMode != MultiPaneLayoutMode.grid4) {
        final nextMode = _multiPaneMode.nextExpandedMode;
        final nextSlots = List<String?>.of(_paneSlots);
        while (nextSlots.length < nextMode.slotCount) {
          nextSlots.add(null);
        }
        final targetIdx = nextSlots.length - 1;
        nextSlots[targetIdx] = threadId;
        setState(() {
          _multiPaneMode = nextMode;
          _paneSlots = nextSlots;
          _focusedPaneIndex = targetIdx;
          _maximizedPaneIndex = null;
          _multiPaneReplyExpanded = false;
          _multiPaneOverlaySidebarOpen = false;
          _tabDropdownOpen = false;
          _inspector = null;
          _draggingInspectorWidth = null;
          if (screenW > 0 && screenW < 1080.0) {
            _paneCollapsed = true;
            _hasUnfoldOverride = true;
            _draggingSidebarWidth = null;
          }
        });
        _syncPinnedPaneThreadsToController();
        if (ctrl.selectedThreadId != threadId) {
          unawaited(ctrl.selectThread(threadId));
        }
        return;
      }
      // Already in full 2x2 grid: replace focused slot.
      setState(() {
        _paneSlots[_focusedPaneIndex] = threadId;
        _maximizedPaneIndex = null;
        _multiPaneOverlaySidebarOpen = false;
        _tabDropdownOpen = false;
        _inspector = null;
        _draggingInspectorWidth = null;
      });
      _syncPinnedPaneThreadsToController();
      if (ctrl.selectedThreadId != threadId) {
        unawaited(ctrl.selectThread(threadId));
      }
      return;
    }

    final currentTid = ctrl.selectedThreadId;
    if (currentTid == null || currentTid == threadId) {
      unawaited(ctrl.selectThread(threadId));
      return;
    }
    setState(() {
      _multiPaneMode = MultiPaneLayoutMode.split2;
      _paneSlots = <String?>[currentTid, threadId];
      _focusedPaneIndex = 1;
      _maximizedPaneIndex = null;
      _multiPaneReplyExpanded = false;
      _multiPaneOverlaySidebarOpen = false;
      _tabDropdownOpen = false;
      _inspector = null;
      _draggingInspectorWidth = null;
      if (screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
        _draggingSidebarWidth = null;
      }
    });
    _syncPinnedPaneThreadsToController();
    unawaited(ctrl.selectThread(threadId));
  }

  void _onSelectThreadFromList(String threadId) {
    _closeSearch();
    if (!_multiPaneMode.isMultiPane) {
      unawaited(widget.controller.selectThread(threadId));
      return;
    }
    final existingIdx = _paneSlots.indexOf(threadId);
    if (existingIdx >= 0) {
      if (_maximizedPaneIndex != null || _multiPaneOverlaySidebarOpen) {
        setState(() {
          _maximizedPaneIndex = null;
          _multiPaneOverlaySidebarOpen = false;
        });
      }
      _focusPane(existingIdx);
      return;
    }
    setState(() {
      _maximizedPaneIndex = null;
      _multiPaneOverlaySidebarOpen = false;
      if (_focusedPaneIndex >= 0 && _focusedPaneIndex < _paneSlots.length) {
        _paneSlots[_focusedPaneIndex] = threadId;
      }
    });
    _syncPinnedPaneThreadsToController();
    unawaited(widget.controller.selectThread(threadId));
  }

  void _inspectFromMultiPane(
    String threadId,
    CompanionInspectorState next,
  ) {
    final idx = _paneSlots.indexOf(threadId);
    if (idx >= 0) {
      _focusedPaneIndex = idx;
    }
    _multiPaneReplyExpanded = false;
    _maximizedPaneIndex = null;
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
  }) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final result = await showDialog<
        ({String cwd, String? engineId, String? modelId, String? workspaceId})>(
      context: context,
      builder: (_) => _CreateThreadDialog(
        controller: widget.controller,
        strings: widget.strings,
        recentWorkspaces: widget.controller.recentWorkspaces,
        lockedWorkspace: lockedWorkspace,
      ),
    );
    if (!mounted) return;
    if (result != null && result.cwd.isNotEmpty) {
      if (targetPaneIndex != null &&
          _multiPaneMode.isMultiPane &&
          targetPaneIndex >= 0 &&
          targetPaneIndex < _paneSlots.length) {
        setState(() => _focusedPaneIndex = targetPaneIndex);
      }
      final ok = await widget.controller.createThread(
        result.cwd,
        engineId: result.engineId,
        modelId: result.modelId,
        workspaceId: result.workspaceId,
      );
      if (ok && mounted) {
        ScaffoldMessenger.maybeOf(context)?.removeCurrentSnackBar();
      } else if (!ok && mounted) {
        final err = widget.controller.lastError?.trim();
        _showNotice(
          (err != null && err.isNotEmpty)
              ? formatUserFriendlyError(err, widget.strings)
              : widget.strings.createThreadFailedError,
        );
      }
    }
  }

  Future<void> _showCreateWorkspaceDialog(
      {String? preselectedProjectId}) async {
    final ctrl = widget.controller;
    final s = widget.strings;
    if (!ctrl.isConnected || ctrl.isBusy) return;
    final res = await showCreateWorkspaceDialog(
      context,
      projects: ctrl.projects,
      recentPaths: ctrl.recentWorkspaces,
      strings: s,
      preselectedProjectId: preselectedProjectId,
    );
    if (!mounted || res == null) return;
    final created = await ctrl.createWorkspace(
      kind: res.kind,
      path: res.path,
      projectId: res.projectId,
      title: res.title,
      mode: res.mode,
      branchName: res.branchName,
      baseBranch: res.baseBranch,
    );
    if (created != null && mounted) {
      _showNotice(s.workspaceCreatedNotice);
    }
  }

  Future<void> _renameWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final newTitle = await showRenameWorkspaceDialog(
      context,
      initialTitle: workspace.title,
      strings: s,
    );
    if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
    final ok =
        await ctrl.renameWorkspace(workspace.workspaceId, newTitle.trim());
    if (ok && mounted) {
      _showNotice(s.workspaceRenamedNotice);
    }
  }

  Future<void> _archiveWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final tabCount = ctrl.threadsForWorkspace(workspace.workspaceId).length;
    final confirmed = await showArchiveWorkspaceConfirmDialog(
      context,
      workspace: workspace,
      tabCount: tabCount,
      strings: s,
    );
    if (!mounted || confirmed != true) return;
    final ok = await ctrl.archiveWorkspace(workspace.workspaceId);
    if (ok && mounted) {
      _showNotice(s.workspaceArchivedNotice);
    }
  }

  Future<void> _showWorkspaceActionsSheet(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final action = await showWorkspaceActionsSheet(
      context,
      controller: ctrl,
      workspace: workspace,
      strings: s,
    );
    if (!mounted || action == null) return;
    final liveWorkspace = ctrl.workspaces
            .where((w) => w.workspaceId == workspace.workspaceId)
            .firstOrNull ??
        workspace;
    if (action == 'copy_path') {
      unawaited(
        Clipboard.setData(ClipboardData(text: liveWorkspace.cwd))
            .catchError((Object _) {}),
      );
      _showNotice(s.workspacePathCopied);
      return;
    }
    if (action == 'new_tab') {
      await _showCreateThreadDialog(lockedWorkspace: liveWorkspace);
    } else if (action == 'rename') {
      await _renameWorkspace(ctrl, liveWorkspace, s);
    } else if (action == 'archive') {
      await _archiveWorkspace(ctrl, liveWorkspace, s);
    }
  }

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
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (sheetCtx) {
        return ListenableBuilder(
          listenable: ctrl,
          builder: (listCtx, _) {
            final c = listCtx.colors;
            final maxSheetHeight = MediaQuery.sizeOf(listCtx).height * 0.85;
            final liveThread = ctrl.threads
                .where((t) => t.threadId == thread.threadId)
                .firstOrNull;
            final liveTitle = liveThread != null
                ? threadDisplayTitle(liveThread, fallback: s.otherWorkspace)
                : displayTitle;
            final canModify =
                ctrl.isConnected && !ctrl.isBusy && liveThread != null;
            final effectiveStatus = liveThread?.status ?? thread.status;
            final isUnread = effectiveStatus == 'idle' &&
                ctrl.isThreadUnread(thread.threadId);
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxSheetHeight),
                child: SingleChildScrollView(
                  child: Column(
                    key: const Key('thread_actions_sheet'),
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        child: Text(
                          liveTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: AppType.uiBase,
                              fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (!ctrl.isConnected)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                          child: Text(
                            s.offlineThreadActionHint,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle),
                          ),
                        )
                      else if (liveThread == null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                          child: Text(
                            s.errThreadNotFound,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle),
                          ),
                        ),
                      if (isWideLayout(MediaQuery.sizeOf(listCtx).width))
                        ListTile(
                          key: const Key('thread_action_add_split'),
                          dense: true,
                          leading: const Icon(Icons.vertical_split_outlined,
                              size: 19),
                          title: Text(s.multiPaneAddToSplitAction),
                          onTap: () => Navigator.of(sheetCtx).pop('add_split'),
                        ),
                      if (isUnread)
                        ListTile(
                          key: const Key('thread_action_mark_read'),
                          dense: true,
                          leading: Icon(Icons.mark_chat_read_outlined,
                              size: 19, color: c.success),
                          title: Text(s.markAsReadAction),
                          onTap: () => Navigator.of(sheetCtx).pop('mark_read'),
                        ),
                      ListTile(
                        key: const Key('thread_action_rename'),
                        dense: true,
                        enabled: canModify,
                        leading: const Icon(Icons.drive_file_rename_outline,
                            size: 19),
                        title: Text(s.renameThreadAction),
                        onTap: canModify
                            ? () => Navigator.of(sheetCtx).pop('rename')
                            : null,
                      ),
                      ListTile(
                        key: const Key('thread_action_copy_id'),
                        dense: true,
                        leading: const Icon(Icons.copy_outlined, size: 19),
                        title: Text(s.copyThreadIdAction),
                        onTap: () => Navigator.of(sheetCtx).pop('copy_id'),
                      ),
                      ListTile(
                        key: const Key('thread_action_delete'),
                        dense: true,
                        enabled: canModify,
                        leading: Icon(
                            ctrl.usesArchiveDeleteSemanticsFor(thread)
                                ? Icons.archive_outlined
                                : Icons.delete_outline,
                            size: 19,
                            color: canModify
                                ? (ctrl.usesArchiveDeleteSemanticsFor(thread)
                                    ? c.foregroundSubtle
                                    : c.destructive)
                                : null),
                        title: Text(
                          ctrl.usesArchiveDeleteSemanticsFor(thread)
                              ? s.archiveThreadAction
                              : s.deleteThreadAction,
                          style: TextStyle(
                              color: canModify
                                  ? (ctrl.usesArchiveDeleteSemanticsFor(thread)
                                      ? c.foreground
                                      : c.destructive)
                                  : null),
                        ),
                        onTap: canModify
                            ? () => Navigator.of(sheetCtx).pop('delete')
                            : null,
                      ),
                      const SizedBox(height: 6),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    if (!mounted || action == null) return;

    if (action == 'add_split') {
      _addThreadToSplitPane(thread.threadId);
      return;
    }

    if (action == 'mark_read') {
      ctrl.markThreadRead(thread.threadId);
      _showNotice(s.threadMarkedReadNotice);
      return;
    }

    if (action == 'copy_id') {
      unawaited(Clipboard.setData(ClipboardData(text: thread.threadId))
          .catchError((Object _) {}));
      _showNotice(s.threadIdCopied);
      return;
    }

    if (action == 'rename') {
      final newTitle = await showDialog<String>(
        context: context,
        builder: (_) =>
            _RenameThreadDialog(initialTitle: displayTitle, strings: s),
      );
      if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
      final ok = await ctrl.renameThread(thread.threadId, newTitle.trim());
      if (ok && mounted) {
        _showNotice(s.threadRenamedNotice);
      }
    } else if (action == 'delete') {
      final isActive =
          thread.status == 'running' || thread.status == 'waiting_permission';
      final isArchive = ctrl.usesArchiveDeleteSemanticsFor(thread);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dlgCtx) {
          final dc = dlgCtx.colors;
          return AlertDialog(
            title: Text(isArchive
                ? s.archiveThreadConfirmTitle
                : s.deleteThreadConfirmTitle),
            content: Text(isArchive
                ? s.archiveThreadConfirmBody(displayTitle, isActive: isActive)
                : s.deleteThreadConfirmBody(displayTitle, isActive: isActive)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dlgCtx).pop(false),
                child: Text(s.cancel),
              ),
              FilledButton(
                key: const Key('confirm_delete_thread_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: isArchive ? dc.brandAccent : dc.destructive,
                  foregroundColor: isArchive
                      ? dc.onBrandAccent
                      : (Theme.of(dlgCtx).brightness == Brightness.dark
                          ? dc.onBrand
                          : Colors.white),
                ),
                onPressed: () => Navigator.of(dlgCtx).pop(true),
                child: Text(isArchive ? s.archiveAction : s.deleteAction),
              ),
            ],
          );
        },
      );
      if (!mounted || confirmed != true) return;
      final ok = await ctrl.deleteThread(thread.threadId);
      if (ok && mounted) {
        _showNotice(isArchive ? s.threadArchivedNotice : s.threadDeletedNotice);
      }
    }
  }

  Future<void> _renameThreadById(
      SessionController ctrl, ThreadSummary thread, KiteonStrings s) async {
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final newTitle = await showDialog<String>(
      context: context,
      builder: (_) =>
          _RenameThreadDialog(initialTitle: displayTitle, strings: s),
    );
    if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
    final ok = await ctrl.renameThread(thread.threadId, newTitle.trim());
    if (ok && mounted) {
      _showNotice(s.threadRenamedNotice);
    }
  }

  Future<void> _deleteThreadById(
      SessionController ctrl, ThreadSummary thread, KiteonStrings s) async {
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final isActive =
        thread.status == 'running' || thread.status == 'waiting_permission';
    final isArchive = ctrl.usesArchiveDeleteSemanticsFor(thread);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) {
        final dc = dlgCtx.colors;
        return AlertDialog(
          title: Text(isArchive
              ? s.archiveThreadConfirmTitle
              : s.deleteThreadConfirmTitle),
          content: Text(isArchive
              ? s.archiveThreadConfirmBody(displayTitle, isActive: isActive)
              : s.deleteThreadConfirmBody(displayTitle, isActive: isActive)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dlgCtx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              key: const Key('confirm_delete_thread_btn'),
              style: FilledButton.styleFrom(
                backgroundColor: isArchive ? dc.brandAccent : dc.destructive,
                foregroundColor: isArchive
                    ? dc.onBrandAccent
                    : (Theme.of(dlgCtx).brightness == Brightness.dark
                        ? dc.onBrand
                        : Colors.white),
              ),
              onPressed: () => Navigator.of(dlgCtx).pop(true),
              child: Text(isArchive ? s.archiveAction : s.deleteAction),
            ),
          ],
        );
      },
    );
    if (!mounted || confirmed != true) return;
    final ok = await ctrl.deleteThread(thread.threadId);
    if (ok && mounted) {
      _showNotice(isArchive ? s.threadArchivedNotice : s.threadDeletedNotice);
    }
  }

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
          _draggingSidebarWidth = null;
          if (_searchOpen || _query.isNotEmpty) {
            _clearSearchState(deferControllerClear: true);
          }
        } else if (!wide) {
          _draggingSidebarWidth = null;
        }
        _lastWideLayout = wide;
        final activeTidForInspector = ctrl.selectedThreadId;
        final activeTimelineForInspector = activeTidForInspector != null
            ? ctrl.timelineFor(activeTidForInspector)
            : null;
        final activeInspectables = (wide && activeTidForInspector != null)
            ? _memoizedInspectables(activeTimelineForInspector)
            : null;
        final inspectorActive = wide &&
            _inspector != null &&
            activeTidForInspector != null &&
            _inspector!.threadId == activeTidForInspector;
        _inspectorVisibleNow = inspectorActive;
        final viewingEmptyWorkspace =
            ctrl.selectedThreadId == null && ctrl.selectedWorkspaceId != null;
        final multiPaneGridActive = wide &&
            _multiPaneMode.isMultiPane &&
            !inspectorActive &&
            _maximizedPaneIndex == null &&
            !viewingEmptyWorkspace;
        final multiPaneImeBottomInset =
            (multiPaneGridActive && _multiPaneReplyExpanded)
                ? MediaQuery.viewInsetsOf(context).bottom
                : 0.0;
        _multiPaneVisibleNow = multiPaneGridActive;
        if (multiPaneGridActive) {
          _inPaneOverlayActive = false;
        }
        // Enforce < 1080dp mutual exclusion reactively on viewport shrink so
        // resizing down from >= 1080dp never crushes 3 panes or multi-pane grids.
        final shrunkBelowDesktop =
            _lastLayoutWidth != null && _lastLayoutWidth! >= 1080.0 && width < 1080.0;
        if (wide && width < 1080.0 && !_paneCollapsed) {
          if (inspectorActive ||
              (multiPaneGridActive && (shrunkBelowDesktop || width < 740.0))) {
            _paneCollapsed = true;
            _draggingSidebarWidth = null;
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
          _draggingInspectorWidth = null;
          _multiPaneReplyExpanded = false;
          if (_multiPaneOverlaySidebarOpen ||
              (wasWide == true && (_searchOpen || _query.isNotEmpty))) {
            _clearSearchState(deferControllerClear: true);
          }
          _multiPaneOverlaySidebarOpen = false;
          if (!ctrl.hasOpenConversationOrWorkspace &&
              _multiPaneMode.isMultiPane) {
            _resetMultiPaneState();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                unawaited(
                    widget.controller.setPinnedPaneThreads(const <String>[]));
              }
            });
          }
        } else if (!multiPaneGridActive || width >= 1080.0) {
          if (_multiPaneOverlaySidebarOpen) {
            _multiPaneOverlaySidebarOpen = false;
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
        final resolvedSidebarWidth =
            resolveWideSidebarWidth(width, _savedSidebarWidth);
        final maxSidebarDragWidth = math.max(
          kiteonSidebarMinWidth,
          math.min(kiteonSidebarMaxWidth, width - kiteonConversationMinWidth),
        );
        // Keep rendered sidebar width strictly >= kiteonSidebarMinWidth during
        // live drag so the header SegmentedButton never overflows while dragging
        // left past the snap-collapse threshold.
        final paneWidth = (_draggingSidebarWidth ?? resolvedSidebarWidth)
            .clamp(kiteonSidebarMinWidth, maxSidebarDragWidth);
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
              !_multiPaneOverlaySidebarOpen &&
              !inspectorActive &&
              !(_multiPaneReplyExpanded && multiPaneGridActive) &&
              !(_maximizedPaneIndex != null && wide),
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_tabDropdownOpen) {
              setState(() => _tabDropdownOpen = false);
              return;
            }
            if (_multiPaneOverlaySidebarOpen) {
              setState(() {
                _multiPaneOverlaySidebarOpen = false;
                if (_searchOpen) {
                  _searchController.clear();
                  _searchOpen = false;
                  _query = '';
                }
              });
              return;
            }
            if (_multiPaneReplyExpanded && multiPaneGridActive) {
              FocusManager.instance.primaryFocus?.unfocus();
              setState(() => _multiPaneReplyExpanded = false);
              return;
            }
            if (inspectorActive) {
              _closeInspector();
              return;
            }
            if (_maximizedPaneIndex != null && wide) {
              setState(() => _maximizedPaneIndex = null);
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
                    title: _HomeHeaderTitle(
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
                          mode: _multiPaneMode,
                          strings: s,
                          suspendedByOverlay: inspectorActive ||
                              _maximizedPaneIndex != null ||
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
                  if (ctrl.isDemoMode)
                    Container(
                      key: const Key('demo_mode_banner'),
                      width: double.infinity,
                      color: c.brandAccent.withValues(alpha: AppAlpha.faint),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Icon(Icons.science_outlined,
                              size: 15, color: c.brandAccentBright),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              s.demoBannerText,
                              style: TextStyle(
                                  fontSize: AppType.uiXs, color: c.foreground),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          TextButton(
                            key: const Key('exit_demo_btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 28),
                            ),
                            onPressed: () => ctrl.exitDemoMode(),
                            child: Text(
                              s.exitDemo,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.brandAccentBright),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!ctrl.isDemoMode &&
                      ctrl.isConnected &&
                      ctrl.backendCapabilities != null &&
                      ctrl.activeHostKey != null &&
                      (widget.uiPrefs?.isLoaded ?? true) &&
                      !(widget.uiPrefs?.isBackendCapabilitiesAcknowledged(
                              ctrl.activeHostKey!,
                              capabilityBannerSignature(
                                  ctrl.backendCapabilities!)) ??
                          false) &&
                      _sessionDismissedCapSigs[ctrl.activeHostKey!] !=
                          capabilityBannerSignature(ctrl.backendCapabilities!))
                    BackendCapabilitiesBanner(
                      snapshot: ctrl.backendCapabilities!,
                      strings: s,
                      onInspect: () => _openBackendCapabilities(
                        ctrl.activeHostKey!,
                        ctrl.backendCapabilities!,
                      ),
                      onDismiss: () => _acknowledgeCapabilityBanner(
                        ctrl.activeHostKey!,
                        ctrl.backendCapabilities!,
                      ),
                    ),
                  if (!ctrl.isConnected &&
                      !ctrl.isDemoMode &&
                      ctrl.savedHosts.isNotEmpty)
                    Container(
                      key: const Key('offline_reconnect_strip'),
                      width: double.infinity,
                      color: c.surface,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Icon(Icons.cloud_off_outlined,
                              size: 15, color: c.foregroundSubtle),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              ctrl.isBusy
                                  ? s.connecting
                                  : (ctrl.isAutoReconnecting
                                      ? s.reconnectingAttempt(
                                          ctrl.autoReconnectAttempt,
                                          ctrl.maxAutoReconnectAttempts,
                                        )
                                      : s.offlineStripText),
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtle),
                            ),
                          ),
                          TextButton(
                            key: const Key('offline_reconnect_btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 28),
                            ),
                            onPressed: ctrl.isBusy
                                ? null
                                : () {
                                    if (ctrl.activeHost != null) {
                                      ctrl.reconnectAndSync();
                                    } else if (ctrl.savedHosts.isNotEmpty) {
                                      ctrl.connectSavedHost(
                                          ctrl.savedHosts.first);
                                    }
                                  },
                            child: Text(
                              s.reconnectNow,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.brandAccentBright),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (ctrl.lastError != null)
                    Container(
                      key: const Key('connected_error_banner'),
                      width: double.infinity,
                      color: c.destructive.withValues(alpha: AppAlpha.faint),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              formatUserFriendlyError(ctrl.lastError!, s),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: AppType.uiSm, color: c.destructive),
                            ),
                          ),
                          IconButton(
                            key: const Key('dismiss_error_btn'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 28, minHeight: 28),
                            tooltip: s.close,
                            icon: Icon(Icons.close,
                                size: 16, color: c.destructive),
                            onPressed: ctrl.clearError,
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: wide
                              ? Stack(
                                  children: [
                                    Positioned.fill(
                                      child: Row(
                                        key: const Key('wide_dual_pane_shell'),
                                        children: [
                                if (!_paneCollapsed) ...[
                                  Listener(
                                    behavior: HitTestBehavior.translucent,
                                    onPointerDown: (ev) {
                                      _sidebarPointerDown[ev.pointer] =
                                          ev.position;
                                    },
                                    onPointerUp: (ev) {
                                      final start =
                                          _sidebarPointerDown.remove(ev.pointer);
                                      if (start == null || _paneCollapsed) {
                                        return;
                                      }
                                      final dx = ev.position.dx - start.dx;
                                      final dy = ev.position.dy - start.dy;
                                      if (dx < -56.0 &&
                                          dx.abs() > dy.abs() * 1.4) {
                                        unawaited(HapticFeedback.selectionClick()
                                            .catchError((Object _) {}));
                                        _setPaneCollapsed(true);
                                      }
                                    },
                                    onPointerCancel: (ev) {
                                      _sidebarPointerDown.remove(ev.pointer);
                                    },
                                    child: GestureDetector(
                                      key:
                                          const Key('wide_sidebar_swipe_region'),
                                      behavior: HitTestBehavior.translucent,
                                      onHorizontalDragDown: (d) {
                                        _sidebarDragDownX = d.globalPosition.dx;
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragStart: (d) {
                                        _sidebarDragDownX ??=
                                            d.globalPosition.dx;
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragUpdate: (d) {
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragEnd: (d) {
                                        final vx = d.primaryVelocity ?? 0.0;
                                        final totalDx =
                                            _sidebarDragDownX != null
                                                ? (_sidebarDragLastX -
                                                    _sidebarDragDownX!)
                                                : 0.0;
                                        if (!_paneCollapsed &&
                                            (vx < -220.0 || totalDx < -52.0)) {
                                          unawaited(HapticFeedback
                                                  .selectionClick()
                                              .catchError((Object _) {}));
                                          _setPaneCollapsed(true);
                                        }
                                        _sidebarDragDownX = null;
                                        _sidebarDragLastX = 0.0;
                                      },
                                      onHorizontalDragCancel: () {
                                        _sidebarDragDownX = null;
                                        _sidebarDragLastX = 0.0;
                                      },
                                      child: SizedBox(
                                        width: paneWidth,
                                        child: ColoredBox(
                                          color: c.sidebar,
                                          child: _buildTaskHomePane(ctrl, s,
                                              compact: true),
                                        ),
                                      ),
                                    ),
                                  ),
                                  _DraggableSidebarDivider(
                                    tooltip: s.resizeSidebarTooltip,
                                    dragging: _draggingSidebarWidth != null,
                                    onDragDown: (globalX) {
                                      _dividerDragOriginX = globalX;
                                      _dividerDragOriginWidth =
                                          resolvedSidebarWidth;
                                    },
                                    onDragStart: (globalX) {
                                      setState(() {
                                        final originX =
                                            _dividerDragOriginX ?? globalX;
                                        final originW =
                                            _dividerDragOriginWidth ??
                                                resolvedSidebarWidth;
                                        _dividerDragOriginX = originX;
                                        _dividerDragOriginWidth = originW;
                                        _draggingSidebarWidth =
                                            (originW + (globalX - originX))
                                                .clamp(
                                                    120.0, maxSidebarDragWidth);
                                      });
                                    },
                                    onDragUpdate: (globalX) {
                                      setState(() {
                                        final originX =
                                            _dividerDragOriginX ?? globalX;
                                        final originW =
                                            _dividerDragOriginWidth ??
                                                resolvedSidebarWidth;
                                        _draggingSidebarWidth =
                                            (originW + (globalX - originX))
                                                .clamp(
                                                    120.0, maxSidebarDragWidth);
                                      });
                                    },
                                    onDragEnd: (velocityX) {
                                      final current = _draggingSidebarWidth ??
                                          resolvedSidebarWidth;
                                      _dividerDragOriginX = null;
                                      _dividerDragOriginWidth = null;
                                      if (velocityX < -280.0 ||
                                          current <
                                              kiteonSidebarSnapCollapseThreshold) {
                                        unawaited(HapticFeedback.lightImpact()
                                            .catchError((Object _) {}));
                                        _setPaneCollapsed(true);
                                        return;
                                      }
                                      final clamped = current.clamp(
                                        kiteonSidebarMinWidth,
                                        maxSidebarDragWidth,
                                      );
                                      setState(() {
                                        _savedSidebarWidth = clamped;
                                        _draggingSidebarWidth = null;
                                      });
                                      unawaited(widget.uiPrefs
                                          ?.setDualPaneSidebarWidth(clamped));
                                    },
                                    onDragCancel: () {
                                      _dividerDragOriginX = null;
                                      _dividerDragOriginWidth = null;
                                      if (_draggingSidebarWidth != null) {
                                        setState(() =>
                                            _draggingSidebarWidth = null);
                                      }
                                    },
                                    onDoubleTapReset: () {
                                      unawaited(HapticFeedback.selectionClick()
                                          .catchError((Object _) {}));
                                      setState(() {
                                        _savedSidebarWidth = null;
                                        _draggingSidebarWidth = null;
                                      });
                                      unawaited(widget.uiPrefs
                                          ?.setDualPaneSidebarWidth(null));
                                    },
                                  ),
                                ] else
                                  _CollapsedSidebarHandle(
                                    tooltip: s.swipeExpandSidebarTooltip,
                                    onExpand: _togglePaneCollapsed,
                                  ),
                                Expanded(
                                  child: Builder(
                                    builder: (context) {
                                      final leftUsedWidth = _paneCollapsed
                                          ? 30.0
                                          : (paneWidth + 16.0);
                                      if (multiPaneGridActive) {
                                        return MultiPaneCockpitWorkspace(
                                          controller: ctrl,
                                          promptController: _promptController,
                                          strings: s,
                                          mode: _multiPaneMode,
                                          paneSlots: _paneSlots,
                                          focusedPaneIndex: _focusedPaneIndex,
                                          replyExpanded:
                                              _multiPaneReplyExpanded,
                                          imeBottomInset:
                                              multiPaneImeBottomInset,
                                          onReplyExpandedChanged: (expanded) {
                                            if (_multiPaneReplyExpanded !=
                                                    expanded &&
                                                mounted) {
                                              setState(() =>
                                                  _multiPaneReplyExpanded =
                                                      expanded);
                                            }
                                          },
                                          leftOffsetPx: leftUsedWidth,
                                          onFocusPane: _focusPane,
                                          onToggleMaximize: _toggleMaximizePane,
                                          onClosePane: _closePane,
                                          onSwapPaneThread: (idx) =>
                                              unawaited(_swapPaneThread(idx)),
                                          onCreateThreadForPane: (idx) =>
                                              unawaited(_showCreateThreadDialog(
                                                  targetPaneIndex: idx)),
                                          onInspectDiff: (tid, diffs,
                                              {initialPath}) {
                                            _inspectFromMultiPane(
                                              tid,
                                              CompanionInspectorState(
                                                threadId: tid,
                                                tab: CompanionInspectorTab.diff,
                                                selectedDiffPath: initialPath,
                                              ),
                                            );
                                          },
                                          onInspectSubagent: (tid, entry) {
                                            _inspectFromMultiPane(
                                              tid,
                                              CompanionInspectorState(
                                                threadId: tid,
                                                tab: CompanionInspectorTab
                                                    .subagent,
                                                selectedSubagentEntryId:
                                                    entry.id,
                                              ),
                                            );
                                          },
                                          onInspectPlan:
                                              (tid, title, markdown) {
                                            _inspectFromMultiPane(
                                              tid,
                                              CompanionInspectorState(
                                                threadId: tid,
                                                tab: CompanionInspectorTab.plan,
                                                planTitle: title,
                                                planMarkdown: markdown,
                                              ),
                                            );
                                          },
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
                                          now: widget.homeNow,
                                        );
                                      }
                                      final mainAreaWidth =
                                          math.max(320.0, width - leftUsedWidth);
                                      final hinge =
                                          resolveVerticalHinge(context);
                                      final useHingeSnap = inspectorActive &&
                                          hinge != null &&
                                          _paneCollapsed &&
                                          _draggingInspectorWidth == null &&
                                          _inspectorFraction == null &&
                                          (hinge.leftPaneWidth -
                                                  leftUsedWidth) >=
                                              260.0 &&
                                          (width - hinge.rightPaneStart) >=
                                              260.0;
                                      final maxInspectorW = math.max(
                                        240.0,
                                        math.min(
                                            mainAreaWidth - 280.0 - 12.0,
                                            540.0),
                                      );
                                      final defaultInspectorW =
                                          (mainAreaWidth *
                                                  (_inspectorFraction ?? 0.48))
                                              .clamp(240.0, maxInspectorW);
                                      final effectiveInspectorW =
                                          (_draggingInspectorWidth ??
                                                  defaultInspectorW)
                                              .clamp(240.0, maxInspectorW);

                                      final convWidget = GestureDetector(
                                        key: const Key(
                                            'wide_conversation_swipe_region'),
                                        behavior: HitTestBehavior.translucent,
                                        onHorizontalDragDown: (d) {
                                          _convDragDownX = d.globalPosition.dx;
                                          _convDragLastX = d.globalPosition.dx;
                                        },
                                        onHorizontalDragStart: (d) {
                                          _convDragDownX ??=
                                              d.globalPosition.dx;
                                          _convDragLastX = d.globalPosition.dx;
                                        },
                                        onHorizontalDragUpdate: (d) {
                                          _convDragLastX = d.globalPosition.dx;
                                        },
                                        onHorizontalDragEnd: (d) {
                                          final vx = d.primaryVelocity ?? 0.0;
                                          final totalDx = _convDragDownX != null
                                              ? (_convDragLastX -
                                                  _convDragDownX!)
                                              : 0.0;
                                          if (_paneCollapsed &&
                                              !_tabDropdownOpen &&
                                              (vx > 240.0 || totalDx > 60.0)) {
                                            unawaited(HapticFeedback
                                                    .selectionClick()
                                                .catchError((Object _) {}));
                                            _setPaneCollapsed(false);
                                          } else if (canQuickOpenInspector &&
                                              !_tabDropdownOpen &&
                                              (vx < -240.0 ||
                                                  totalDx < -60.0)) {
                                            unawaited(HapticFeedback
                                                    .selectionClick()
                                                .catchError((Object _) {}));
                                            _openInspector(
                                              CompanionInspectorState(
                                                threadId: activeTidForInspector,
                                                tab: activeInspectables!
                                                    .defaultTab,
                                              ),
                                            );
                                          }
                                          _convDragDownX = null;
                                          _convDragLastX = 0.0;
                                        },
                                        onHorizontalDragCancel: () {
                                          _convDragDownX = null;
                                          _convDragLastX = 0.0;
                                        },
                                        child: !ctrl
                                                .hasOpenConversationOrWorkspace
                                            ? _DualPaneEmptyView(
                                                strings: s,
                                                collapsed: _paneCollapsed,
                                                canCreate: ctrl.isConnected &&
                                                    !ctrl.isBusy,
                                                onExpand: _paneCollapsed
                                                    ? _togglePaneCollapsed
                                                    : null,
                                                onCreateThread:
                                                    _showCreateThreadDialog,
                                              )
                                            : ConversationPane(
                                                key: _conversationPaneKey,
                                                controller: ctrl,
                                                promptController:
                                                    _promptController,
                                                strings: s,
                                                showBackButton: false,
                                                hostLabel: hostLabel,
                                                codeHighlightEnabled: widget
                                                    .codeHighlightEnabled,
                                                followStreamingOutput: widget
                                                    .followStreamingOutput,
                                                toolDetailsDisplayMode: widget
                                                    .toolDetailsDisplayMode,
                                                groupConsecutiveTools: widget
                                                    .groupConsecutiveTools,
                                                groupFailedTools:
                                                    widget.groupFailedTools,
                                                autoDrainQueue:
                                                    widget.autoDrainQueue,
                                                onToggleAutoDrain:
                                                    widget.onToggleAutoDrain,
                                                onPickImage: widget.onPickImage,
                                                onRenameThread: (t) =>
                                                    _renameThreadById(
                                                        ctrl, t, s),
                                                onDeleteThread: (t) =>
                                                    _deleteThreadById(
                                                        ctrl, t, s),
                                                onCreateTabInWorkspace: (ws) =>
                                                    unawaited(
                                                        _showCreateThreadDialog(
                                                            lockedWorkspace:
                                                                ws)),
                                                onRenameWorkspace: (ws) =>
                                                    unawaited(_renameWorkspace(
                                                        ctrl, ws, s)),
                                                onArchiveWorkspace: (ws) =>
                                                    unawaited(_archiveWorkspace(
                                                        ctrl, ws, s)),
                                                tabDropdownOpen:
                                                    _tabDropdownOpen,
                                                onTabDropdownOpenChanged:
                                                    (open) {
                                                  if (_tabDropdownOpen !=
                                                          open &&
                                                      mounted) {
                                                    setState(() =>
                                                        _tabDropdownOpen =
                                                            open);
                                                  }
                                                },
                                                onInspectDiff:
                                                    (diffs, {initialPath}) {
                                                  final tid =
                                                      ctrl.selectedThreadId;
                                                  if (tid == null) return;
                                                  _openInspector(
                                                    CompanionInspectorState(
                                                      threadId: tid,
                                                      tab: CompanionInspectorTab
                                                          .diff,
                                                      selectedDiffPath:
                                                          initialPath,
                                                    ),
                                                  );
                                                },
                                                onInspectSubagent: (entry) {
                                                  final tid =
                                                      ctrl.selectedThreadId;
                                                  if (tid == null) return;
                                                  _openInspector(
                                                    CompanionInspectorState(
                                                      threadId: tid,
                                                      tab: CompanionInspectorTab
                                                          .subagent,
                                                      selectedSubagentEntryId:
                                                          entry.id,
                                                    ),
                                                  );
                                                },
                                                onInspectPlan:
                                                    (title, markdown) {
                                                  final tid =
                                                      ctrl.selectedThreadId;
                                                  if (tid == null) return;
                                                  _openInspector(
                                                    CompanionInspectorState(
                                                      threadId: tid,
                                                      tab: CompanionInspectorTab
                                                          .plan,
                                                      planTitle: title,
                                                      planMarkdown: markdown,
                                                    ),
                                                  );
                                                },
                                                onInPaneOverlayChanged:
                                                    (active) {
                                                  _inPaneOverlayActive = active;
                                                },
                                                showRestoreGridButton:
                                                    _multiPaneMode
                                                            .isMultiPane &&
                                                        _maximizedPaneIndex !=
                                                            null,
                                                onToggleMaximize:
                                                    (_multiPaneMode
                                                                .isMultiPane &&
                                                            _maximizedPaneIndex !=
                                                                null)
                                                        ? () => setState(() =>
                                                            _maximizedPaneIndex =
                                                                null)
                                                        : null,
                                                now: widget.homeNow,
                                              ),
                                      );

                                      if (!inspectorActive) {
                                        if (!canQuickOpenInspector) {
                                          return convWidget;
                                        }
                                        return Stack(
                                          children: [
                                            Positioned.fill(child: convWidget),
                                            Align(
                                              alignment:
                                                  const Alignment(1.0, 0.22),
                                              child: _CollapsedInspectorHandle(
                                                tooltip: s.inspectorOpenTooltip,
                                                onOpen: () => _openInspector(
                                                  CompanionInspectorState(
                                                    threadId:
                                                        activeTidForInspector,
                                                    tab: activeInspectables!
                                                        .defaultTab,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        );
                                      }

                                      final inspectorWidget =
                                          CompanionInspectorPane(
                                        controller: ctrl,
                                        state: _inspector!,
                                        strings: s,
                                        codeHighlightEnabled:
                                            widget.codeHighlightEnabled,
                                        onStateChanged: (next) =>
                                            setState(() => _inspector = next),
                                        onClose: _closeInspector,
                                      );

                                      final hingeDividerW = useHingeSnap
                                          ? math.max(12.0, hinge.gapWidth)
                                          : 12.0;
                                      final hingeLeftConvW = useHingeSnap
                                          ? math.max(
                                              260.0,
                                              hinge.leftPaneWidth -
                                                  leftUsedWidth,
                                            )
                                          : 0.0;
                                      final actualHingeInspectorW = useHingeSnap
                                          ? math.max(
                                              240.0,
                                              mainAreaWidth -
                                                  hingeLeftConvW -
                                                  hingeDividerW,
                                            )
                                          : effectiveInspectorW;

                                      final dividerWidget =
                                          _DraggableInspectorDivider(
                                        key: useHingeSnap
                                            ? const Key(
                                                'hinge_aligned_inspector_divider')
                                            : const Key(
                                                'wide_inspector_resize_divider'),
                                        tooltip: s.resizeInspectorTooltip,
                                        width: hingeDividerW,
                                        dragging:
                                            _draggingInspectorWidth != null,
                                        onDragStart: () {
                                          setState(() {
                                            _draggingInspectorWidth =
                                                actualHingeInspectorW;
                                          });
                                        },
                                        onDragUpdate: (deltaDx) {
                                          setState(() {
                                            final base =
                                                _draggingInspectorWidth ??
                                                    effectiveInspectorW;
                                            _draggingInspectorWidth =
                                                (base - deltaDx)
                                                    .clamp(120.0, maxInspectorW);
                                          });
                                        },
                                        onDragEnd: (velocityX) {
                                          final current =
                                              _draggingInspectorWidth ??
                                                  effectiveInspectorW;
                                          if (velocityX > 450.0 ||
                                              current < 190.0) {
                                            unawaited(
                                                HapticFeedback.lightImpact()
                                                    .catchError((Object _) {}));
                                            _closeInspector();
                                            return;
                                          }
                                          final clamped = current.clamp(
                                              240.0, maxInspectorW);
                                          setState(() {
                                            _inspectorFraction =
                                                (clamped / mainAreaWidth)
                                                    .clamp(0.32, 0.64);
                                            _draggingInspectorWidth = null;
                                          });
                                        },
                                        onDragCancel: () {
                                          if (_draggingInspectorWidth != null) {
                                            setState(() =>
                                                _draggingInspectorWidth = null);
                                          }
                                        },
                                        onDoubleTapReset: () {
                                          unawaited(
                                              HapticFeedback.selectionClick()
                                                  .catchError((Object _) {}));
                                          setState(() {
                                            _inspectorFraction = null;
                                            _draggingInspectorWidth = null;
                                          });
                                        },
                                      );

                                      if (useHingeSnap) {
                                        return Row(
                                          key: const Key(
                                              'hinge_aligned_inspector_split'),
                                          children: [
                                            SizedBox(
                                                width: hingeLeftConvW,
                                                child: convWidget),
                                            dividerWidget,
                                            Expanded(child: inspectorWidget),
                                          ],
                                        );
                                      }

                                      return Row(
                                        key: const Key(
                                            'wide_inspector_split'),
                                        children: [
                                          Expanded(child: convWidget),
                                          dividerWidget,
                                          SizedBox(
                                            width: effectiveInspectorW,
                                            child: inspectorWidget,
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
                              if (_multiPaneOverlaySidebarOpen &&
                                  multiPaneGridActive &&
                                  width < 1080.0) ...[
                                Positioned.fill(
                                  child: ExcludeSemantics(
                                    child: GestureDetector(
                                      key: const Key(
                                          'multi_pane_sidebar_overlay_scrim'),
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () {
                                        setState(() {
                                          _multiPaneOverlaySidebarOpen = false;
                                          if (_searchOpen) {
                                            _searchController.clear();
                                            _searchOpen = false;
                                            _query = '';
                                          }
                                        });
                                      },
                                      child: ColoredBox(
                                        color:
                                            Colors.black.withValues(alpha: 0.24),
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: 0,
                                  top: 0,
                                  bottom: 0,
                                  width: math.min(
                                    280.0,
                                    math.max(220.0, width * 0.72),
                                  ),
                                  child: Listener(
                                    behavior: HitTestBehavior.translucent,
                                    onPointerDown: (ev) {
                                      _sidebarPointerDown[ev.pointer] =
                                          ev.position;
                                    },
                                    onPointerUp: (ev) {
                                      final start =
                                          _sidebarPointerDown.remove(ev.pointer);
                                      if (start == null ||
                                          !_multiPaneOverlaySidebarOpen) {
                                        return;
                                      }
                                      final dx = ev.position.dx - start.dx;
                                      final dy = ev.position.dy - start.dy;
                                      if (dx < -56.0 &&
                                          dx.abs() > dy.abs() * 1.4) {
                                        setState(() {
                                          _multiPaneOverlaySidebarOpen = false;
                                          _clearSearchState();
                                        });
                                      }
                                    },
                                    onPointerCancel: (ev) {
                                      _sidebarPointerDown.remove(ev.pointer);
                                    },
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.translucent,
                                      onHorizontalDragDown: (d) {
                                        _sidebarDragDownX = d.globalPosition.dx;
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragStart: (d) {
                                        _sidebarDragDownX ??=
                                            d.globalPosition.dx;
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragUpdate: (d) {
                                        _sidebarDragLastX = d.globalPosition.dx;
                                      },
                                      onHorizontalDragEnd: (d) {
                                        final vx = d.primaryVelocity ?? 0.0;
                                        final totalDx =
                                            _sidebarDragDownX != null
                                                ? (_sidebarDragLastX -
                                                    _sidebarDragDownX!)
                                                : 0.0;
                                        if (_multiPaneOverlaySidebarOpen &&
                                            (vx < -220.0 || totalDx < -52.0)) {
                                          setState(() {
                                            _multiPaneOverlaySidebarOpen =
                                                false;
                                            _clearSearchState();
                                          });
                                        }
                                        _sidebarDragDownX = null;
                                        _sidebarDragLastX = 0.0;
                                      },
                                      onHorizontalDragCancel: () {
                                        _sidebarDragDownX = null;
                                        _sidebarDragLastX = 0.0;
                                      },
                                      child: Material(
                                        key: const Key(
                                            'multi_pane_sidebar_overlay_drawer'),
                                        elevation: 10,
                                        color: c.sidebar,
                                        shape: Border(
                                            right: BorderSide(color: c.border)),
                                        child: _buildTaskHomePane(ctrl, s,
                                            compact: true),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          )
                        : !ctrl.hasOpenConversationOrWorkspace
                            ? KeyedSubtree(
                                key: const Key('narrow_thread_list'),
                                child:
                                    _buildTaskHomePane(ctrl, s, compact: false),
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
                                  groupFailedTools: widget.groupFailedTools,
                                  autoDrainQueue: widget.autoDrainQueue,
                                  onToggleAutoDrain: widget.onToggleAutoDrain,
                                  onPickImage: widget.onPickImage,
                                  onRenameThread: (t) =>
                                      _renameThreadById(ctrl, t, s),
                                  onDeleteThread: (t) =>
                                      _deleteThreadById(ctrl, t, s),
                                  onCreateTabInWorkspace: (ws) => unawaited(
                                      _showCreateThreadDialog(
                                          lockedWorkspace: ws)),
                                  onRenameWorkspace: (ws) =>
                                      unawaited(_renameWorkspace(ctrl, ws, s)),
                                  onArchiveWorkspace: (ws) =>
                                      unawaited(_archiveWorkspace(ctrl, ws, s)),
                                  tabDropdownOpen: _tabDropdownOpen,
                                  onTabDropdownOpenChanged: (open) {
                                    if (_tabDropdownOpen != open && mounted) {
                                      setState(() => _tabDropdownOpen = open);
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
                                child: _CompletionAlertBanner(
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

  ThreadInspectableSummary _memoizedInspectables(
    ThreadTimelineState? timeline,
  ) {
    final rev = timeline?.revision ?? -1;
    if (_cachedInspectablesSummary != null &&
        identical(_cachedInspectablesTimeline, timeline) &&
        _cachedInspectablesRev == rev) {
      return _cachedInspectablesSummary!;
    }
    final summary = summarizeThreadInspectables(timeline);
    _cachedInspectablesTimeline = timeline;
    _cachedInspectablesRev = rev;
    _cachedInspectablesSummary = summary;
    return summary;
  }

  List<TaskHomeItem> _memoizedBuildTaskHomeItems(
    SessionController ctrl,
    KiteonStrings s,
  ) {
    final threads = ctrl.threads;
    final projects = ctrl.projects;
    final workspaces = ctrl.workspaces;
    final hierarchy = ctrl.workspaceHierarchySupported;
    final unread = ctrl.unreadThreadIds;
    final now = widget.homeNow;
    final ref = (now ?? DateTime.now()).toLocal();
    final dayStamp = ref.year * 10000 + ref.month * 100 + ref.day;

    if (identical(_cachedHomeThreads, threads) &&
        identical(_cachedHomeProjects, projects) &&
        identical(_cachedHomeWorkspaces, workspaces) &&
        _cachedHomeMode == _mode &&
        _cachedHomeHierarchy == hierarchy &&
        _cachedHomeQuery == _query &&
        _cachedHomeNow == now &&
        _cachedHomeDayStamp == dayStamp &&
        _cachedHomeIsZh == s.isZh &&
        setEquals(_cachedHomeCollapsed, _collapsedGroups) &&
        mapEquals(_cachedHomeVisibleCounts, _groupVisibleCounts) &&
        setEquals(_cachedHomeFullyExpanded, _fullyExpandedGroups) &&
        setEquals(_cachedHomeUnread, unread)) {
      return _cachedHomeItems;
    }

    final items = buildTaskHomeItems(
      threads: threads,
      mode: _mode,
      otherWorkspaceLabel: s.otherWorkspace,
      todayLabel: s.bucketToday,
      yesterdayLabel: s.bucketYesterday,
      thisWeekLabel: s.bucketThisWeek,
      earlierLabel: s.bucketEarlier,
      workspaceHierarchySupported: hierarchy,
      projects: projects,
      workspaces: workspaces,
      otherProjectLabel: s.otherProject,
      unassignedWorkspaceLabel: s.unassignedWorkspaceGroup,
      collapsedGroups: _collapsedGroups,
      groupVisibleCounts: _groupVisibleCounts,
      fullyExpandedGroups: _fullyExpandedGroups,
      unreadThreadIds: unread,
      query: _query,
      now: now,
    );
    _cachedHomeThreads = threads;
    _cachedHomeProjects = projects;
    _cachedHomeWorkspaces = workspaces;
    _cachedHomeMode = _mode;
    _cachedHomeHierarchy = hierarchy;
    _cachedHomeQuery = _query;
    _cachedHomeCollapsed = Set<String>.of(_collapsedGroups);
    _cachedHomeVisibleCounts = Map<String, int>.of(_groupVisibleCounts);
    _cachedHomeFullyExpanded = Set<String>.of(_fullyExpandedGroups);
    _cachedHomeUnread = Set<String>.of(unread);
    _cachedHomeNow = now;
    _cachedHomeDayStamp = dayStamp;
    _cachedHomeIsZh = s.isZh;
    _cachedHomeItems = items;
    return items;
  }

  Widget _buildTaskHomePane(
    SessionController ctrl,
    KiteonStrings s, {
    required bool compact,
  }) {
    final c = context.colors;
    final inHierarchyWorkspacesMode =
        _mode == TaskHomeMode.workspaces && ctrl.workspaceHierarchySupported;
    final items = _memoizedBuildTaskHomeItems(ctrl, s);
    final hasAnyData = ctrl.threads.isNotEmpty ||
        (inHierarchyWorkspacesMode &&
            (ctrl.workspaces.isNotEmpty || ctrl.projects.isNotEmpty));
    final showWideNewRow =
        compact && ctrl.isConnected && _query.trim().isEmpty && !_searchOpen;
    final fabScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final bottomInset = compact
        ? (24.0 + MediaQuery.viewPaddingOf(context).bottom)
        : ((88.0 * fabScale) + MediaQuery.viewPaddingOf(context).bottom);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragEnd: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      child: Column(
        children: [
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              child: TextField(
                key: const Key('task_search_field'),
                controller: _searchController,
                autofocus: true,
                onChanged: (v) => setState(() => _query = v),
                style: const TextStyle(fontSize: AppType.uiCaption),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: s.searchTasksHint,
                  prefixIcon:
                      Icon(Icons.search, size: 18, color: c.foregroundSubtlest),
                  prefixIconConstraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  suffixIcon: IconButton(
                    key: const Key('close_search_btn'),
                    tooltip: s.close,
                    icon: Icon(Icons.close,
                        size: 18, color: c.foregroundSubtlest),
                    onPressed: _closeSearch,
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                ),
              ),
            ),
          Padding(
            padding:
                EdgeInsets.fromLTRB(compact ? 10 : 14, 8, compact ? 4 : 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: SegmentedButton<TaskHomeMode>(
                    key: const Key('task_home_mode_segmented'),
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      minimumSize: const Size(0, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      selectedBackgroundColor:
                          c.brandAccent.withValues(alpha: AppAlpha.faint),
                      selectedForegroundColor: c.brandAccentBright,
                      side: BorderSide(color: c.border),
                    ),
                    segments: [
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.recent,
                        label: KeyedSubtree(
                          key: const Key('task_mode_recent'),
                          child: Text(
                            s.recentTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.workspaces,
                        label: KeyedSubtree(
                          key: const Key('task_mode_workspaces'),
                          child: Text(
                            s.byWorkspaceTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                    selected: {_mode},
                    onSelectionChanged: (sel) {
                      if (sel.isNotEmpty) setState(() => _mode = sel.first);
                    },
                  ),
                ),
                if (compact) ...[
                  const SizedBox(width: 2),
                  IconButton(
                    key: const Key('toggle_pane_collapsed_btn'),
                    tooltip: s.collapseSidebarTooltip,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.keyboard_double_arrow_left,
                        size: 19, color: c.foregroundSubtle),
                    onPressed: _togglePaneCollapsed,
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator.adaptive(
              key: const Key('thread_list_refresh'),
              onRefresh: ctrl.refreshThreads,
              child: _MinuteTicker(
                builder: (context) => !hasAnyData
                    ? ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                        children: [
                          Icon(Icons.chat_bubble_outline,
                              size: 36, color: c.foregroundSubtlest),
                          const SizedBox(height: 12),
                          Text(
                            s.noThreadsYet,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: c.foregroundSubtle,
                                fontSize: AppType.uiCaption,
                                height: 1.5),
                          ),
                          if (showWideNewRow) ...[
                            const SizedBox(height: 16),
                            _WideNewThreadRow(
                              buttonKey: Key(inHierarchyWorkspacesMode
                                  ? 'create_workspace_btn'
                                  : 'create_thread_btn'),
                              label: inHierarchyWorkspacesMode
                                  ? s.newWorkspaceAction
                                  : s.newThread,
                              enabled: !ctrl.isBusy,
                              onTap: inHierarchyWorkspacesMode
                                  ? () =>
                                      unawaited(_showCreateWorkspaceDialog())
                                  : _showCreateThreadDialog,
                            ),
                          ],
                        ],
                      )
                    : items.isEmpty
                        ? ListView(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding:
                                EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                            children: [
                              Icon(Icons.search_off,
                                  size: 36, color: c.foregroundSubtlest),
                              const SizedBox(height: 12),
                              Text(
                                s.noMatchingThreads,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: c.foregroundSubtle,
                                    fontSize: AppType.uiCaption),
                              ),
                            ],
                          )
                        : ListView.builder(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: EdgeInsets.fromLTRB(
                              compact ? 0 : 12,
                              2,
                              compact ? 0 : 12,
                              bottomInset,
                            ),
                            itemCount: items.length + (showWideNewRow ? 1 : 0),
                            itemBuilder: (context, idx) {
                              if (showWideNewRow && idx == items.length) {
                                return Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(8, 10, 8, 0),
                                  child: _WideNewThreadRow(
                                    buttonKey: Key(inHierarchyWorkspacesMode
                                        ? 'create_workspace_btn'
                                        : 'create_thread_btn'),
                                    label: inHierarchyWorkspacesMode
                                        ? s.newWorkspaceAction
                                        : s.newThread,
                                    enabled: !ctrl.isBusy,
                                    onTap: inHierarchyWorkspacesMode
                                        ? () => unawaited(
                                            _showCreateWorkspaceDialog())
                                        : _showCreateThreadDialog,
                                  ),
                                );
                              }
                              final item = items[idx];
                              return switch (item.kind) {
                                TaskHomeItemKind.section => Padding(
                                    padding: EdgeInsets.fromLTRB(
                                        compact ? 14 : 4,
                                        10,
                                        compact ? 14 : 4,
                                        4),
                                    child: Text(
                                      '${item.title} ${item.count}',
                                      style: TextStyle(
                                        fontSize: AppType.uiCaption,
                                        fontWeight: FontWeight.w500,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                TaskHomeItemKind.group => _HomeGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        _toggleGroupCollapsed(gKey);
                                      }
                                    },
                                  ),
                                TaskHomeItemKind.project => _ProjectGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    canCreateWorkspace:
                                        ctrl.isConnected && !ctrl.isBusy,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        _toggleGroupCollapsed(gKey);
                                      }
                                    },
                                    onCreateWorkspace: item.project != null &&
                                            ctrl.projects.any(
                                              (p) =>
                                                  p.projectId ==
                                                  item.project!.projectId,
                                            )
                                        ? () => unawaited(
                                              _showCreateWorkspaceDialog(
                                                preselectedProjectId:
                                                    item.project!.projectId,
                                              ),
                                            )
                                        : null,
                                  ),
                                TaskHomeItemKind.workspace => compact
                                    ? _CompactWorkspaceRow(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        onTap: () {
                                          _closeSearch();
                                          unawaited(ctrl.selectWorkspace(
                                              item.workspace!.workspaceId));
                                        },
                                        onLongPress: () => unawaited(
                                          _showWorkspaceActionsSheet(
                                              ctrl, item.workspace!, s),
                                        ),
                                      )
                                    : _WorkspaceRowCard(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? item.workspaceThreads.fold<int>(
                                                0,
                                                (sum, t) =>
                                                    sum +
                                                    (ctrl.sendQueueStore
                                                            ?.itemsFor(
                                                              ctrl.activeHostKey!,
                                                              t.threadId,
                                                            )
                                                            .length ??
                                                        0),
                                              )
                                            : 0,
                                        onTap: () {
                                          _closeSearch();
                                          unawaited(ctrl.selectWorkspace(
                                              item.workspace!.workspaceId));
                                        },
                                        onLongPress: () => unawaited(
                                          _showWorkspaceActionsSheet(
                                              ctrl, item.workspace!, s),
                                        ),
                                      ),
                                TaskHomeItemKind.thread => compact
                                    ? _CompactThreadRow(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        paneBadgeNumber: _multiPaneMode
                                                .isMultiPane
                                            ? (() {
                                                final i = _paneSlots.indexOf(
                                                    item.thread!.threadId);
                                                return i >= 0 ? i + 1 : null;
                                              })()
                                            : null,
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        onTap: () => _onSelectThreadFromList(
                                            item.thread!.threadId),
                                        onLongPress: () => unawaited(
                                            _showThreadActionsSheet(
                                                ctrl, item.thread!, s)),
                                      )
                                    : _ThreadRowCard(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        showWorkspaceTag:
                                            _mode == TaskHomeMode.recent ||
                                                (item.thread!.workspaceId ==
                                                        null ||
                                                    item.thread!.workspaceId!
                                                        .isEmpty),
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? (ctrl.sendQueueStore
                                                    ?.itemsFor(
                                                        ctrl.activeHostKey!,
                                                        item.thread!.threadId)
                                                    .length ??
                                                0)
                                            : 0,
                                        onTap: () {
                                          _closeSearch();
                                          ctrl.selectThread(
                                              item.thread!.threadId);
                                        },
                                        onLongPress: () => unawaited(
                                            _showThreadActionsSheet(
                                                ctrl, item.thread!, s)),
                                      ),
                                TaskHomeItemKind.more => _GroupMoreRow(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onShowMore: () {
                                      final gKey = item.groupKey;
                                      if (gKey == null) return;
                                      setState(() {
                                        final base = _groupVisibleCounts[
                                                gKey] ??
                                            taskHomeGroupDefaultVisible(gKey);
                                        if (base < 0 || item.count <= 5) {
                                          _fullyExpandedGroups.add(gKey);
                                        } else {
                                          _groupVisibleCounts[gKey] = base + 5;
                                        }
                                      });
                                    },
                                    onExpandAll: () {
                                      final gKey = item.groupKey;
                                      if (gKey == null) return;
                                      setState(
                                          () => _fullyExpandedGroups.add(gKey));
                                    },
                                  ),
                              };
                            },
                          ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Foreground-only 1-minute ticker refreshing relative time labels on visible cards.
class _MinuteTicker extends StatefulWidget {
  const _MinuteTicker({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_MinuteTicker> createState() => _MinuteTickerState();
}

class _MinuteTickerState extends State<_MinuteTicker>
    with WidgetsBindingObserver {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted) return;
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      final route = ModalRoute.of(context);
      if (route == null || route.isCurrent) {
        setState(() {});
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class _HomeHeaderTitle extends StatelessWidget {
  const _HomeHeaderTitle({
    required this.label,
    required this.subtitle,
    required this.semanticsLabel,
    required this.state,
    required this.isDemo,
    required this.transport,
    required this.hasRelayConfigured,
    required this.lanLabel,
    required this.relayLabel,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final String semanticsLabel;
  final KiteonConnectionState state;
  final bool isDemo;
  final ActiveTransportKind transport;
  final bool hasRelayConfigured;
  final String lanLabel;
  final String relayLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dot = connectionDotColor(c, state, isDemo: isDemo);
    final showRelayBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.relay;
    final showLanBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.lan &&
        hasRelayConfigured;

    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Semantics(
          container: true,
          button: true,
          label: '$semanticsLabel: $label',
          child: InkWell(
            key: const Key('host_switcher_btn'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 46),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration:
                            BoxDecoration(color: dot, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiLg,
                            fontWeight: FontWeight.w600,
                            color: c.foreground,
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.expand_more,
                          size: 18, color: c.foregroundSubtle),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
                        ),
                      ),
                      if (showRelayBadge || showLanBadge) ...[
                        const SizedBox(width: 6),
                        Container(
                          key: Key(showRelayBadge
                              ? 'transport_badge_relay'
                              : 'transport_badge_lan'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 0.5),
                          decoration: BoxDecoration(
                            color: showRelayBadge
                                ? c.brandAccent
                                    .withValues(alpha: AppAlpha.light)
                                : c.accent,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            showRelayBadge ? relayLabel : lanLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: showRelayBadge
                                  ? c.brandAccentBright
                                  : c.foregroundSubtle,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DraggableSidebarDivider extends StatelessWidget {
  const _DraggableSidebarDivider({
    required this.tooltip,
    required this.dragging,
    required this.onDragDown,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDragCancel,
    required this.onDoubleTapReset,
  });

  final String tooltip;
  final bool dragging;
  final ValueChanged<double> onDragDown;
  final ValueChanged<double> onDragStart;
  final ValueChanged<double> onDragUpdate;
  final ValueChanged<double> onDragEnd;
  final VoidCallback onDragCancel;
  final VoidCallback onDoubleTapReset;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          slider: true,
          label: tooltip,
          child: GestureDetector(
            key: const Key('wide_sidebar_resize_divider'),
            behavior: HitTestBehavior.opaque,
            onHorizontalDragDown: (d) => onDragDown(d.globalPosition.dx),
            onHorizontalDragStart: (d) => onDragStart(d.globalPosition.dx),
            onHorizontalDragUpdate: (d) => onDragUpdate(d.globalPosition.dx),
            onHorizontalDragEnd: (d) => onDragEnd(d.primaryVelocity ?? 0.0),
            onHorizontalDragCancel: onDragCancel,
            onDoubleTap: onDoubleTapReset,
            child: SizedBox(
              width: 16,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  VerticalDivider(
                    width: 1,
                    thickness: dragging ? 2 : 1,
                    color: dragging ? c.brandAccent : c.border,
                  ),
                  Container(
                    width: 3,
                    height: 32,
                    decoration: BoxDecoration(
                      color: dragging
                          ? c.brandAccent
                          : c.foregroundSubtlest.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DraggableInspectorDivider extends StatelessWidget {
  const _DraggableInspectorDivider({
    super.key,
    required this.tooltip,
    required this.width,
    required this.dragging,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDragCancel,
    required this.onDoubleTapReset,
  });

  final String tooltip;
  final double width;
  final bool dragging;
  final VoidCallback onDragStart;
  final ValueChanged<double> onDragUpdate;
  final ValueChanged<double> onDragEnd;
  final VoidCallback onDragCancel;
  final VoidCallback onDoubleTapReset;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          slider: true,
          label: tooltip,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: (_) => onDragStart(),
            onHorizontalDragUpdate: (d) => onDragUpdate(d.delta.dx),
            onHorizontalDragEnd: (d) => onDragEnd(d.primaryVelocity ?? 0.0),
            onHorizontalDragCancel: onDragCancel,
            onDoubleTap: onDoubleTapReset,
            child: SizedBox(
              width: width,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  VerticalDivider(
                    width: 1,
                    thickness: dragging ? 2 : 1,
                    color: dragging ? c.brandAccent : c.border,
                  ),
                  Container(
                    width: 3,
                    height: 32,
                    decoration: BoxDecoration(
                      color: dragging
                          ? c.brandAccent
                          : c.foregroundSubtlest.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapsedInspectorHandle extends StatefulWidget {
  const _CollapsedInspectorHandle({
    required this.tooltip,
    required this.onOpen,
  });

  final String tooltip;
  final VoidCallback onOpen;

  @override
  State<_CollapsedInspectorHandle> createState() =>
      _CollapsedInspectorHandleState();
}

class _CollapsedInspectorHandleState extends State<_CollapsedInspectorHandle> {
  double? _dragDownX;
  double _lastDragX = 0.0;
  bool _triggered = false;

  void _triggerOpen() {
    if (_triggered) return;
    _triggered = true;
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    widget.onOpen();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: 14,
      height: 112,
      child: Material(
        color: Colors.transparent,
        child: Tooltip(
          message: widget.tooltip,
          child: Semantics(
            button: true,
            label: widget.tooltip,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragDown: (d) {
                _dragDownX = d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                _triggered = false;
              },
              onHorizontalDragStart: (d) {
                _dragDownX ??= d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                if (_lastDragX - _dragDownX! <= -20.0) {
                  _triggerOpen();
                }
              },
              onHorizontalDragUpdate: (d) {
                _lastDragX = d.globalPosition.dx;
                if (_dragDownX != null && _lastDragX - _dragDownX! <= -20.0) {
                  _triggerOpen();
                }
              },
              onHorizontalDragEnd: (d) {
                final vx = d.primaryVelocity ?? 0.0;
                final totalDx =
                    _dragDownX != null ? (_lastDragX - _dragDownX!) : 0.0;
                if (!_triggered && (totalDx < 0.0 || vx < -120.0)) {
                  _triggerOpen();
                }
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              onHorizontalDragCancel: () {
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              child: InkWell(
                key: const Key('open_inspector_edge_handle'),
                borderRadius: const BorderRadius.horizontal(
                  left: Radius.circular(8),
                ),
                onTap: widget.onOpen,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 2),
                    child: Container(
                      width: 4,
                      height: 44,
                      decoration: BoxDecoration(
                        color: c.brandAccent.withValues(alpha: 0.48),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapsedSidebarHandle extends StatefulWidget {
  const _CollapsedSidebarHandle({
    required this.tooltip,
    required this.onExpand,
  });

  final String tooltip;
  final VoidCallback onExpand;

  @override
  State<_CollapsedSidebarHandle> createState() =>
      _CollapsedSidebarHandleState();
}

class _CollapsedSidebarHandleState extends State<_CollapsedSidebarHandle> {
  double? _dragDownX;
  double _lastDragX = 0.0;
  bool _triggered = false;

  void _triggerExpand() {
    if (_triggered) return;
    _triggered = true;
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    widget.onExpand();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: 30,
      child: Material(
        color: Colors.transparent,
        child: Tooltip(
          message: widget.tooltip,
          child: Semantics(
            button: true,
            label: widget.tooltip,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragDown: (d) {
                _dragDownX = d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                _triggered = false;
              },
              onHorizontalDragStart: (d) {
                _dragDownX ??= d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                if (_lastDragX - _dragDownX! >= 20.0) {
                  _triggerExpand();
                }
              },
              onHorizontalDragUpdate: (d) {
                _lastDragX = d.globalPosition.dx;
                if (_dragDownX != null && _lastDragX - _dragDownX! >= 20.0) {
                  _triggerExpand();
                }
              },
              onHorizontalDragEnd: (d) {
                final vx = d.primaryVelocity ?? 0.0;
                final totalDx =
                    _dragDownX != null ? (_lastDragX - _dragDownX!) : 0.0;
                if (!_triggered && (totalDx > 0.0 || vx > 120.0)) {
                  _triggerExpand();
                }
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              onHorizontalDragCancel: () {
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              child: InkWell(
                key: const Key('toggle_pane_expanded_btn'),
                onTap: widget.onExpand,
                child: Container(
                  decoration: BoxDecoration(
                    border: Border(right: BorderSide(color: c.borderFaint)),
                  ),
                  child: Stack(
                    children: [
                      Positioned(
                        top: 14,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Icon(Icons.keyboard_double_arrow_right,
                              size: 16, color: c.foregroundSubtle),
                        ),
                      ),
                      // Thumb-zone pill aligned with Android gesture exclusion zone
                      // and matching the exact 112dp vertical anchor of the right handle.
                      Align(
                        alignment: const Alignment(0, 0.22),
                        child: SizedBox(
                          height: 112,
                          child: Center(
                            child: Container(
                              width: 4,
                              height: 44,
                              decoration: BoxDecoration(
                                color: c.foregroundSubtlest.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DualPaneEmptyView extends StatelessWidget {
  const _DualPaneEmptyView({
    required this.strings,
    required this.collapsed,
    required this.canCreate,
    this.onExpand,
    required this.onCreateThread,
  });

  final KiteonStrings strings;
  final bool collapsed;
  final bool canCreate;
  final VoidCallback? onExpand;
  final VoidCallback onCreateThread;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              collapsed ? Icons.menu_open : Icons.chat_bubble_outline,
              size: 40,
              color: c.foregroundSubtlest,
            ),
            const SizedBox(height: 12),
            Text(
              collapsed
                  ? strings.sidebarCollapsedHint
                  : strings.selectThreadHint,
              textAlign: TextAlign.center,
              style:
                  TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
            ),
            if (collapsed) ...[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                key: const Key('empty_expand_pane_btn'),
                onPressed: onExpand,
                icon: const Icon(Icons.keyboard_double_arrow_right, size: 18),
                label: Text(strings.expandSidebarTooltip),
              ),
              if (canCreate) ...[
                const SizedBox(height: 8),
                TextButton(
                  key: const Key('create_thread_btn'),
                  onPressed: onCreateThread,
                  child: Text(strings.newThread),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _WideNewThreadRow extends StatelessWidget {
  const _WideNewThreadRow({
    this.buttonKey = const Key('create_thread_btn'),
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final Key buttonKey;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: buttonKey,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.add, size: 18, color: c.foregroundSubtle),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiBase,
                    fontWeight: FontWeight.w500,
                    color: enabled ? c.foreground : c.foregroundSubtlest,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProjectGroupHeader extends StatelessWidget {
  const _ProjectGroupHeader({
    required this.item,
    required this.strings,
    required this.compact,
    required this.canCreateWorkspace,
    required this.onToggle,
    this.onCreateWorkspace,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final bool canCreateWorkspace;
  final VoidCallback onToggle;
  final VoidCallback? onCreateWorkspace;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final project = item.project;
    final projectId = project?.projectId ?? item.groupKey ?? item.key;

    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 10 : 2, 10, compact ? 4 : 2, 4),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              expanded: !item.collapsed,
              label: '${item.title} (${item.count})',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: Key('project_group_$projectId'),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: onToggle,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                    child: Row(
                      children: [
                        Icon(
                          project?.isGit == true
                              ? Icons.source_outlined
                              : Icons.folder_special_outlined,
                          size: 15,
                          color: c.foregroundSubtle,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiCaption,
                              fontWeight: FontWeight.w600,
                              color: c.foreground,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          flex: 0,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: compact ? 96 : 168,
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (item.running > 0) ...[
                                    Icon(Icons.play_circle_outline,
                                        size: 13, color: c.running),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.running}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.running,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  if (item.waiting > 0) ...[
                                    Icon(
                                      Icons.front_hand_outlined,
                                      size: 12,
                                      color: c.interactionAskForeground,
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.waiting}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.interactionAskForeground,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  if (item.unread > 0) ...[
                                    Container(
                                      key: Key(
                                          'group_unread_badge_${item.groupKey}'),
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: c.success,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.unread}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.success,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Text(
                                    compact
                                        ? '${item.count}'
                                        : strings
                                            .workspaceCountLabel(item.count),
                                    maxLines: 1,
                                    softWrap: false,
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          item.collapsed
                              ? Icons.expand_more
                              : Icons.expand_less,
                          size: 18,
                          color: c.foregroundSubtle,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (onCreateWorkspace != null &&
              project != null &&
              !project.projectId.startsWith('__kiteon_'))
            IconButton(
              key: Key('project_add_ws_${project.projectId}'),
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              padding: EdgeInsets.zero,
              tooltip: strings.newWorkspaceAction,
              icon: Icon(
                Icons.add,
                size: 17,
                color: canCreateWorkspace
                    ? c.foregroundSubtle
                    : c.foregroundSubtlest,
              ),
              onPressed: canCreateWorkspace ? onCreateWorkspace : null,
            ),
        ],
      ),
    );
  }
}

class _CompactWorkspaceRow extends StatelessWidget {
  const _CompactWorkspaceRow({
    required this.item,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.onLongPress,
  });

  final TaskHomeItem item;
  final bool selected;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ws = item.workspace!;
    final relTime =
        formatRelativeTime(item.latestActivityAt, strings, now: now);
    final hasUnread = item.unread > 0;
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: hasUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, ws.title, searchQuery, baseStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: ws.title,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Material(
          color: selected ? c.selected : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: InkWell(
            key: Key('workspace_row_${ws.workspaceId}'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            onLongPress: onLongPress,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 42),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: Center(
                        child: item.waiting > 0
                            ? Icon(
                                Icons.front_hand_outlined,
                                size: 13,
                                color: c.interactionAskForeground,
                              )
                            : item.running > 0
                                ? SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.6,
                                      color: c.running,
                                    ),
                                  )
                                : Icon(
                                    ws.isWorktree
                                        ? Icons.account_tree_outlined
                                        : Icons.folder_outlined,
                                    size: 14,
                                    color: hasDraft
                                        ? c.brandAccent
                                        : c.foregroundSubtle,
                                  ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: spans != null
                                    ? Text.rich(
                                        TextSpan(children: spans),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      )
                                    : Text(
                                        ws.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: baseStyle,
                                      ),
                              ),
                              if (hasUnread) ...[
                                const SizedBox(width: 5),
                                Container(
                                  key: Key(
                                      'workspace_unread_dot_${ws.workspaceId}'),
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: c.success,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ],
                              if (ws.pinned) ...[
                                const SizedBox(width: 4),
                                Icon(Icons.push_pin_outlined,
                                    size: 11, color: c.foregroundSubtlest),
                              ],
                            ],
                          ),
                          Text(
                            strings.workspaceTabCountLabel(item.count),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10, color: c.foregroundSubtlest),
                          ),
                        ],
                      ),
                    ),
                    if (relTime.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        relTime,
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceRowCard extends StatelessWidget {
  const _WorkspaceRowCard({
    required this.item,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final TaskHomeItem item;
  final bool selected;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ws = item.workspace!;
    final relTime =
        formatRelativeTime(item.latestActivityAt, strings, now: now);
    final hasUnread = item.unread > 0;
    final titleStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: hasUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, ws.title, searchQuery, titleStyle);
    final branch = ws.branch?.trim();
    final showBranch =
        branch != null && branch.isNotEmpty && branch != ws.title;
    final primaryTab =
        item.workspaceThreads.isNotEmpty ? item.workspaceThreads.first : null;
    final primaryTabTitle = primaryTab != null
        ? threadDisplayTitle(primaryTab, fallback: strings.otherWorkspace)
        : null;

    return Semantics(
      selected: selected,
      button: true,
      label: ws.title,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        decoration: BoxDecoration(
          color: selected ? c.selected : c.card,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: selected ? c.brandAccent : c.borderFaint),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: Key('workspace_row_${ws.workspaceId}'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            onLongPress: onLongPress,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        ws.isWorktree
                            ? Icons.account_tree_outlined
                            : Icons.folder_outlined,
                        size: 16,
                        color: c.foregroundSubtle,
                      ),
                      const SizedBox(width: 7),
                      if (hasUnread) ...[
                        Container(
                          key: Key('workspace_unread_dot_${ws.workspaceId}'),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: c.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Expanded(
                        child: spans != null
                            ? Text.rich(
                                TextSpan(children: spans),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              )
                            : Text(
                                ws.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                      ),
                      if (ws.pinned) ...[
                        const SizedBox(width: 4),
                        Icon(Icons.push_pin_outlined,
                            size: 12, color: c.foregroundSubtlest),
                      ],
                      const SizedBox(width: 8),
                      if (item.waiting > 0)
                        ThreadStatusPill(
                            status: 'waiting_permission', strings: strings)
                      else if (item.running > 0)
                        ThreadStatusPill(status: 'running', strings: strings)
                      else if (hasUnread)
                        ThreadStatusPill(
                            status: 'completed_unread', strings: strings)
                      else
                        Flexible(
                          flex: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.idleTaskSurface,
                              borderRadius:
                                  BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              strings.workspaceTabCountLabel(item.count),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w500,
                                color: c.idleTask,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            if (item.waiting > 0 ||
                                item.running > 0 ||
                                hasUnread) ...[
                              Flexible(
                                flex: 0,
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 110),
                                  child: Text(
                                    strings.workspaceTabCountLabel(item.count),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                ),
                              ),
                              if (showBranch || primaryTabTitle != null)
                                Text(
                                  ' · ',
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                            ],
                            if (showBranch) ...[
                              Icon(Icons.call_split,
                                  size: 11, color: c.foregroundSubtlest),
                              const SizedBox(width: 3),
                              Flexible(
                                child: Text(
                                  branch,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ),
                            ] else if (primaryTabTitle != null) ...[
                              Flexible(
                                child: Text(
                                  primaryTabTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                              ),
                            ] else ...[
                              Flexible(
                                child: Text(
                                  ws.cwd,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (relTime.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Text(
                          relTime,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
                        ),
                      ],
                    ],
                  ),
                  if (hasDraft || queuedCount > 0) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (hasDraft)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color:
                                  c.warning.withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.warning
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.edit_note_outlined,
                                    size: 12, color: c.warning),
                                const SizedBox(width: 3),
                                Text(
                                  strings.draftBadge,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: c.warning,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (queuedCount > 0)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.brandAccent
                                  .withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.brandAccent
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.schedule_send_outlined,
                                  size: 11,
                                  color: c.brandAccentBright,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  strings.queuedBadge(queuedCount),
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: c.brandAccentBright,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HomeGroupHeader extends StatelessWidget {
  const _HomeGroupHeader({
    required this.item,
    required this.strings,
    required this.compact,
    required this.onToggle,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final keyStr = item.isRecentBucket
        ? 'home_group_${item.groupKey}'
        : 'ws_group_${item.workspaceKey ?? item.groupKey}';

    return Semantics(
      button: true,
      expanded: !item.collapsed,
      label: '${item.title} (${item.count})',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key(keyStr),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onToggle,
          child: Padding(
            padding:
                EdgeInsets.fromLTRB(compact ? 12 : 4, 12, compact ? 8 : 4, 8),
            child: Row(
              children: [
                Icon(
                  item.isRecentBucket ? Icons.schedule : Icons.folder_outlined,
                  size: 16,
                  color: c.foregroundSubtle,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: AppType.uiCaption,
                        fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  flex: 0,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: compact ? 112 : 168,
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (item.running > 0) ...[
                            Icon(Icons.play_circle_outline,
                                size: 14, color: c.running),
                            const SizedBox(width: 2),
                            Text(
                              '${item.running}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.running,
                                  fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (item.waiting > 0) ...[
                            Icon(Icons.front_hand_outlined,
                                size: 13, color: c.interactionAskForeground),
                            const SizedBox(width: 2),
                            Text(
                              '${item.waiting}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.interactionAskForeground,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (item.unread > 0) ...[
                            Container(
                              key: Key('group_unread_badge_${item.groupKey}'),
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: c.success,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 3),
                            Text(
                              '${item.unread}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.success,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Text(
                            compact
                                ? '${item.count}'
                                : strings.itemCountLabel(item.count),
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  item.collapsed ? Icons.expand_more : Icons.expand_less,
                  size: 19,
                  color: c.foregroundSubtle,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GroupMoreRow extends StatelessWidget {
  const _GroupMoreRow({
    required this.item,
    required this.strings,
    required this.compact,
    required this.onShowMore,
    required this.onExpandAll,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final VoidCallback onShowMore;
  final VoidCallback onExpandAll;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final moreKey = item.workspaceKey != null
        ? 'ws_more_${item.workspaceKey}'
        : 'group_more_${item.groupKey}';
    final showFiveStep = item.count > 5;

    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 12 : 4, 0, compact ? 12 : 4, 8),
      child: Row(
        children: [
          Expanded(
            child: TextButton.icon(
              key: Key(moreKey),
              onPressed: onShowMore,
              icon: Icon(
                showFiveStep ? Icons.expand_more : Icons.unfold_more,
                size: 16,
                color: c.foregroundSubtle,
              ),
              label: Text(
                showFiveStep
                    ? strings.showMoreFive
                    : strings.showMoreTasks(item.count),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: AppType.uiCaption, color: c.foregroundSubtle),
              ),
              style: TextButton.styleFrom(
                alignment: Alignment.centerLeft,
                minimumSize: const Size(0, 40),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
            ),
          ),
          if (showFiveStep) ...[
            const SizedBox(width: 6),
            TextButton(
              key: Key('group_expand_all_${item.groupKey}'),
              onPressed: onExpandAll,
              style: TextButton.styleFrom(
                foregroundColor: c.foregroundSubtle,
                minimumSize: const Size(0, 40),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(
                strings.expandAllGroup,
                style: const TextStyle(fontSize: AppType.uiCaption),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Builds highlighted [TextSpan]s when [query] terms match substrings in [text].
List<InlineSpan>? _buildQueryHighlightSpans(
  BuildContext context,
  String text,
  String query,
  TextStyle base,
) {
  final terms = taskQueryTerms(query);
  if (terms.isEmpty || text.isEmpty) return null;
  final lower = text.toLowerCase();
  if (lower.length != text.length) return null;
  final intervals = <({int start, int end})>[];
  for (final t in terms) {
    var from = 0;
    while (from < lower.length) {
      final idx = lower.indexOf(t, from);
      if (idx < 0) break;
      intervals.add((start: idx, end: idx + t.length));
      from = idx + t.length;
    }
  }
  if (intervals.isEmpty) return null;
  intervals.sort((a, b) => a.start.compareTo(b.start));
  final merged = <({int start, int end})>[intervals.first];
  for (var i = 1; i < intervals.length; i++) {
    final cur = intervals[i];
    final prev = merged.last;
    if (cur.start <= prev.end) {
      merged[merged.length - 1] =
          (start: prev.start, end: math.max(prev.end, cur.end));
    } else {
      merged.add(cur);
    }
  }
  final hitStyle = base.copyWith(
    backgroundColor: context.colors.brandAccent.withValues(alpha: AppAlpha.mid),
  );
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final r in merged) {
    if (r.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, r.start), style: base));
    }
    spans.add(TextSpan(text: text.substring(r.start, r.end), style: hitStyle));
    cursor = r.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: base));
  }
  return spans;
}

/// Compact single-line task row used inside the wide (`>= 600dp`) dual-pane
/// left sidebar: icon slot + single-line title + right-aligned relative time.
class _CompactThreadRow extends StatelessWidget {
  const _CompactThreadRow({
    required this.thread,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.paneBadgeNumber,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final bool showConnectorTag;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int? paneBadgeNumber;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final isRunning = effectiveStatus == 'running';
    final isWaiting = effectiveStatus == 'waiting_permission';
    final isError = effectiveStatus == 'error';
    final showUnread = isUnread && thread.status == 'idle';
    final isCompleted = effectiveStatus == 'completed' ||
        effectiveStatus == 'completed_unread';
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, title, searchQuery, baseStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Material(
        color: selected ? c.selected : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: Key('thread_row_${thread.threadId}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          onLongPress: onLongPress,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 42),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              child: Row(
                children: [
                  SizedBox(
                    width: 20,
                    height: 20,
                    child: Center(
                      child: isRunning
                          ? SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.6,
                                color: c.running,
                              ),
                            )
                          : isWaiting
                              ? Icon(Icons.front_hand_outlined,
                                  size: 13, color: c.interactionAskForeground)
                              : isError
                                  ? Icon(Icons.error_outline,
                                      size: 13, color: c.destructive)
                                  : showUnread
                                      ? Semantics(
                                          label: strings.unreadBadgeLabel,
                                          child: Container(
                                            key: Key(
                                                'thread_unread_dot_${thread.threadId}'),
                                            width: 8,
                                            height: 8,
                                            decoration: BoxDecoration(
                                              color: c.success,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                        )
                                      : hasDraft
                                          ? Container(
                                              width: 6,
                                              height: 6,
                                              decoration: BoxDecoration(
                                                  color: c.brandAccent,
                                                  shape: BoxShape.circle),
                                            )
                                          : isCompleted
                                              ? Icon(
                                                  Icons.check_circle_outline,
                                                  size: 13,
                                                  color: c.foregroundSubtlest,
                                                )
                                              : null,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: spans != null
                        ? Text.rich(
                            TextSpan(children: spans),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: baseStyle,
                          ),
                  ),
                  if (showConnectorTag &&
                      (thread.connectorId?.isNotEmpty == true ||
                          thread.connectorName?.isNotEmpty == true)) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: paneBadgeNumber != null ? 44 : 68,
                      ),
                      child: Container(
                        key: Key(
                            'compact_thread_connector_tag_${thread.threadId}'),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                          border: Border.all(color: c.borderFaint),
                        ),
                        child: Text(
                          thread.connectorId ?? thread.connectorName!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textScaler: MediaQuery.textScalerOf(context)
                              .clamp(maxScaleFactor: 1.3),
                          style: TextStyle(
                            fontSize: 10,
                            fontFamily: 'monospace',
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (paneBadgeNumber != null) ...[
                    const SizedBox(width: 5),
                    Container(
                      key: Key('compact_thread_pane_badge_${thread.threadId}'),
                      width: 16,
                      height: 16,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: selected ? c.brandAccent : c.surface,
                        borderRadius: BorderRadius.circular(4),
                        border: selected ? null : Border.all(color: c.border),
                      ),
                      child: Text(
                        '$paneBadgeNumber',
                        textScaler: const TextScaler.linear(1.0),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: selected ? c.onBrandAccent : c.foregroundSubtle,
                        ),
                      ),
                    ),
                  ],
                  if (relTime.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      flex: 0,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 88),
                        child: Text(
                          relTime,
                          key: Key('thread_time_${thread.threadId}'),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          textScaler: MediaQuery.textScalerOf(context)
                              .clamp(maxScaleFactor: 1.3),
                          style: TextStyle(
                              fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}

String _displayEngineLabel(ThreadSummary thread) =>
    formatDisplayEngineId(thread.activeEngineId,
        connectorId: thread.connectorId);

class _ThreadRowCard extends StatelessWidget {
  const _ThreadRowCard({
    required this.thread,
    required this.selected,
    required this.strings,
    required this.showWorkspaceTag,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final KiteonStrings strings;
  final bool showWorkspaceTag;
  final bool showConnectorTag;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rawWsTitle = thread.workspaceTitle?.trim();
    final rawProjName = thread.projectName?.trim();
    final wsLabel = (rawWsTitle != null && rawWsTitle.isNotEmpty)
        ? ((rawProjName != null &&
                rawProjName.isNotEmpty &&
                rawProjName != rawWsTitle)
            ? '$rawProjName / $rawWsTitle'
            : rawWsTitle)
        : workspaceLabelForCwd(thread.cwd, fallback: strings.otherWorkspace);
    final isWorktree = thread.workspaceKind == 'worktree';
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final showUnread = isUnread && thread.status == 'idle';
    final titleStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, title, searchQuery, titleStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: selected ? c.selected : c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: selected ? c.brandAccent : c.borderFaint),
        boxShadow: context.shadows.xs,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key('thread_row_${thread.threadId}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (showUnread) ...[
                      Semantics(
                        label: strings.unreadBadgeLabel,
                        child: Container(
                          key: Key('thread_unread_dot_${thread.threadId}'),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: c.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    Expanded(
                      child: spans != null
                          ? Text.rich(
                              TextSpan(children: spans),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            )
                          : Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                    ),
                    const SizedBox(width: 8),
                    ThreadStatusPill(status: effectiveStatus, strings: strings),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          if (showWorkspaceTag) ...[
                            Icon(
                              isWorktree
                                  ? Icons.account_tree_outlined
                                  : Icons.folder_outlined,
                              size: 12,
                              color: c.foregroundSubtlest,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                wsLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest),
                              ),
                            ),
                            Text(' · ',
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest)),
                          ],
                          if (showConnectorTag &&
                              (thread.connectorName?.isNotEmpty == true ||
                                  thread.connectorId?.isNotEmpty == true)) ...[
                            Flexible(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 112),
                                child: Container(
                                  key: Key('thread_connector_tag_${thread.threadId}'),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 5, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: c.surface,
                                    borderRadius:
                                        BorderRadius.circular(AppRadius.pill),
                                    border: Border.all(color: c.borderFaint),
                                  ),
                                  child: Text(
                                    thread.connectorName ?? thread.connectorId!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textScaler: MediaQuery.textScalerOf(context)
                                        .clamp(maxScaleFactor: 1.3),
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtle,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              _displayEngineLabel(thread),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (relTime.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        flex: 0,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 96),
                          child: Text(
                            relTime,
                            key: Key('thread_time_${thread.threadId}'),
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            textScaler: MediaQuery.textScalerOf(context)
                                .clamp(maxScaleFactor: 1.3),
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (hasDraft || queuedCount > 0) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (hasDraft)
                        Container(
                          key: Key('thread_draft_badge_${thread.threadId}'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.warning.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color:
                                    c.warning.withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.edit_note_outlined,
                                  size: 12, color: c.warning),
                              const SizedBox(width: 3),
                              Text(
                                strings.draftBadge,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: FontWeight.w600,
                                  color: c.warning,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (queuedCount > 0)
                        Container(
                          key: Key('thread_queue_badge_${thread.threadId}'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color:
                                c.brandAccent.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.brandAccent
                                    .withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.schedule_send_outlined,
                                  size: 11, color: c.brandAccentBright),
                              const SizedBox(width: 3),
                              Text(
                                strings.queuedBadge(queuedCount),
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: FontWeight.w600,
                                  color: c.brandAccentBright,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}

class _CompletionAlertBanner extends StatelessWidget {
  const _CompletionAlertBanner({
    required this.alert,
    required this.strings,
    required this.onDismiss,
    this.onOpen,
  });

  final ThreadCompletionAlert alert;
  final KiteonStrings strings;
  final VoidCallback onDismiss;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final primaryText = alert.isActiveThread
        ? strings.completionAlertActiveTurn
        : strings.completionAlertTitle(alert.threadTitle);
    final subtitleText =
        alert.isActiveThread ? null : alert.workspaceTitle;

    return Semantics(
      liveRegion: true,
      label: primaryText,
      child: GestureDetector(
        onVerticalDragEnd: (d) {
          if ((d.primaryVelocity ?? 0.0) < -180.0) {
            onDismiss();
          }
        },
        child: Container(
          key: const Key('completion_alert_banner'),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: c.success.withValues(alpha: AppAlpha.mid)),
            boxShadow: context.shadows.md,
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.card),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Row(
                  children: [
                    Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        color: c.success.withValues(alpha: AppAlpha.light),
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.check_circle_outline,
                        size: 16,
                        color: c.success,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            primaryText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiSm,
                              fontWeight: FontWeight.w600,
                              color: c.foreground,
                            ),
                          ),
                          if (subtitleText != null &&
                              subtitleText.isNotEmpty) ...[
                            const SizedBox(height: 1),
                            Text(
                              subtitleText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (onOpen != null) ...[
                      const SizedBox(width: 6),
                      TextButton(
                        key: const Key('completion_alert_open_btn'),
                        style: TextButton.styleFrom(
                          foregroundColor: c.success,
                          backgroundColor:
                              c.success.withValues(alpha: AppAlpha.faint),
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                        ),
                        onPressed: onOpen,
                        child: Text(
                          strings.completionAlertOpenAction,
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    IconButton(
                      key: const Key('completion_alert_dismiss_btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      tooltip: strings.close,
                      icon: Icon(Icons.close,
                          size: 16, color: c.foregroundSubtle),
                      onPressed: onDismiss,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RenameThreadDialog extends StatefulWidget {
  const _RenameThreadDialog(
      {required this.initialTitle, required this.strings});

  final String initialTitle;
  final KiteonStrings strings;

  @override
  State<_RenameThreadDialog> createState() => _RenameThreadDialogState();
}

class _RenameThreadDialogState extends State<_RenameThreadDialog> {
  late final TextEditingController _ctrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty ||
        text.length > 160 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      setState(() => _error = widget.strings.errInvalidThreadTitle);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.renameThreadTitle),
      content: TextField(
        key: const Key('rename_thread_field'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 160,
        decoration: InputDecoration(
          labelText: s.threadTitleLabel,
          errorText: _error,
          counterText: '',
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s.cancel)),
        FilledButton(
          key: const Key('confirm_rename_thread_btn'),
          onPressed: _submit,
          child: Text(s.saveAction),
        ),
      ],
    );
  }
}

class _CreateThreadDialog extends StatefulWidget {
  const _CreateThreadDialog({
    required this.controller,
    required this.strings,
    this.recentWorkspaces = const [],
    this.lockedWorkspace,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final List<String> recentWorkspaces;
  final WorkspaceDescriptor? lockedWorkspace;

  @override
  State<_CreateThreadDialog> createState() => _CreateThreadDialogState();
}

class _CreateThreadDialogState extends State<_CreateThreadDialog> {
  final TextEditingController _cwdController = TextEditingController();
  final TextEditingController _modelFilterController = TextEditingController();
  String _modelFilter = '';
  String? _selectedEngineId;
  final Map<String, String?> _selectedModelByEngine = {};
  bool _refreshingModels = false;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    if (widget.lockedWorkspace != null) {
      _cwdController.text = widget.lockedWorkspace!.cwd;
    }
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = widget.lockedWorkspace?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    if (engines.isNotEmpty) {
      final preferredDefault = widget.controller.defaultEngineId;
      _selectedEngineId = (preferredDefault != null &&
              engines.any((e) => e.id == preferredDefault))
          ? preferredDefault
          : (engines.where((e) => e.isDefault).firstOrNull?.id ??
              engines.first.id);
      for (final eng in engines) {
        _selectedModelByEngine[eng.id] = eng.preferredModelId;
      }
    }
  }

  @override
  void dispose() {
    _cwdController.dispose();
    _modelFilterController.dispose();
    super.dispose();
  }

  EngineDescriptor? _resolveActiveEngine(List<EngineDescriptor> engines) {
    if (engines.isEmpty) return null;
    if (_selectedEngineId != null) {
      final exact = engines.where((e) => e.id == _selectedEngineId).firstOrNull;
      if (exact != null) return exact;
    }
    final defaultId = widget.controller.defaultEngineId;
    if (defaultId != null) {
      final byDefault = engines.where((e) => e.id == defaultId).firstOrNull;
      if (byDefault != null) return byDefault;
    }
    return engines.where((e) => e.isDefault).firstOrNull ?? engines.first;
  }

  String? _effectiveModelFor(EngineDescriptor? eng) {
    if (eng == null) return null;
    final chosen = _selectedModelByEngine[eng.id];
    if (chosen != null &&
        (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller
          .probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines
          .where((e) => e.id == engineId)
          .firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null ||
            (refreshed.models.isNotEmpty &&
                !refreshed.models.any((m) => m.value == cur))) {
          _selectedModelByEngine[engineId] = refreshed.preferredModelId;
        }
      }
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  void _submit() {
    final s = widget.strings;
    if (widget.controller.isBusy) {
      setState(() => _validationError = s.operationInProgressError);
      return;
    }
    final locked = widget.lockedWorkspace;
    final cwd = locked != null ? locked.cwd.trim() : _cwdController.text.trim();
    if (cwd.isEmpty) {
      setState(() => _validationError = s.emptyWorkspacePathError);
      return;
    }
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = locked?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    final activeEng = _resolveActiveEngine(engines);
    Navigator.pop<
        ({String cwd, String? engineId, String? modelId, String? workspaceId})>(
      context,
      (
        cwd: cwd,
        engineId: activeEng?.id ?? _selectedEngineId,
        modelId: _effectiveModelFor(activeEng),
        workspaceId: locked?.workspaceId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final locked = widget.lockedWorkspace;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final allEngines = widget.controller.availableEngines;
        final lockedConnectorId = locked?.connectorId;
        final engines = (lockedConnectorId != null &&
                lockedConnectorId.isNotEmpty)
            ? allEngines
                .where((e) => e.connectorId == lockedConnectorId)
                .toList(growable: false)
            : allEngines;
        final isMultiConnector = widget.controller.isMultiConnector;
        final activeEng = _resolveActiveEngine(engines);
        final effectiveModelId = _effectiveModelFor(activeEng);
        final dialogWidth = math.min(
            480.0, math.max(240.0, MediaQuery.sizeOf(context).width - 80.0));
        final activeModels = activeEng?.models ?? const <ConfigOptionValue>[];
        final showModelFilter = activeModels.length > 8;
        final filterNeedle =
            showModelFilter ? _modelFilter.trim().toLowerCase() : '';
        final filteredModels = filterNeedle.isEmpty
            ? activeModels
            : activeModels
                .where(
                  (m) =>
                      m.name.toLowerCase().contains(filterNeedle) ||
                      m.value.toLowerCase().contains(filterNeedle),
                )
                .toList(growable: false);

        return AlertDialog(
          title: Text(locked != null ? s.newTabAction : s.newThread),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (locked != null)
                    Container(
                      key: const Key('locked_workspace_banner'),
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: c.border),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            locked.isWorktree
                                ? Icons.account_tree_outlined
                                : Icons.folder_outlined,
                            size: 16,
                            color: c.foregroundSubtle,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  locked.projectName != null &&
                                          locked.projectName!.isNotEmpty
                                      ? '${locked.projectName} / ${locked.title}'
                                      : locked.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600,
                                    color: c.foreground,
                                  ),
                                ),
                                Text(
                                  locked.cwd,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    TextField(
                      key: const Key('new_thread_cwd_field'),
                      controller: _cwdController,
                      decoration: InputDecoration(
                        labelText: s.workspacePathLabel,
                        hintText: s.workspacePathHint,
                        errorText: _validationError,
                      ),
                      autofocus: false,
                      onChanged: (_) {
                        if (_validationError != null) {
                          setState(() => _validationError = null);
                        }
                      },
                      onSubmitted: (_) => _submit(),
                    ),
                    if (widget.recentWorkspaces.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        s.recentWorkspacesLabel,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtle,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (var i = 0;
                              i < widget.recentWorkspaces.length;
                              i++)
                            Tooltip(
                              message: widget.recentWorkspaces[i],
                              child: ActionChip(
                                key: Key('recent_ws_chip_$i'),
                                visualDensity: VisualDensity.compact,
                                avatar: Icon(Icons.folder_outlined,
                                    size: 14, color: c.foregroundSubtle),
                                label: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 160),
                                  child: Text(
                                    workspaceLabelForCwd(
                                      widget.recentWorkspaces[i],
                                      fallback: widget.recentWorkspaces[i],
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        const TextStyle(fontSize: AppType.uiXs),
                                  ),
                                ),
                                onPressed: () {
                                  final ws = widget.recentWorkspaces[i];
                                  if (_validationError != null) {
                                    setState(() => _validationError = null);
                                  }
                                  _cwdController.value = TextEditingValue(
                                    text: ws,
                                    selection: TextSelection.collapsed(
                                        offset: ws.length),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
                  ],
                  if (locked != null && _validationError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _validationError!,
                      key: const Key('new_thread_validation_error'),
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.destructive,
                      ),
                    ),
                  ],
                  if (engines.length >= 2) ...[
                    const SizedBox(height: 14),
                    Text(
                      s.engineLabel,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.foregroundSubtle,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: engines.map((eng) {
                        final selected = activeEng?.id == eng.id;
                        return ChoiceChip(
                          key: Key('new_thread_engine_${eng.id}'),
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 210),
                            child: Text(
                              isMultiConnector &&
                                      (eng.connectorName?.isNotEmpty == true ||
                                          eng.connectorId?.isNotEmpty == true)
                                  ? '${eng.name} · ${eng.connectorName ?? eng.connectorId}'
                                  : (eng.isDefault
                                      ? '${eng.id} (${s.defaultEngineTag})'
                                      : eng.id),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontFamily: 'monospace',
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          selected: selected,
                          onSelected: (_) {
                            _modelFilterController.clear();
                            setState(() {
                              _selectedEngineId = eng.id;
                              _modelFilter = '';
                              _selectedModelByEngine.putIfAbsent(
                                  eng.id, () => eng.preferredModelId);
                            });
                          },
                        );
                      }).toList(growable: false),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeEng.verificationTier != null ||
                          activeEng.capabilities?.supportsImages == false)) ...[
                    SizedBox(height: engines.length >= 2 ? 6 : 10),
                    Text(
                      [
                        if (activeEng.verificationTier != null)
                          s.verificationTierLabel(activeEng.verificationTier!),
                        if (activeEng.capabilities?.supportsImages == false)
                          s.engineTextOnlyTag,
                      ].join(' · '),
                      key: const Key('new_thread_engine_meta_hint'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foregroundSubtlest,
                      ),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeModels.isNotEmpty || engines.length >= 2)) ...[
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            s.modelLabel,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w600,
                              color: c.foregroundSubtle,
                            ),
                          ),
                        ),
                        if (widget.controller.isConnected)
                          SizedBox(
                            width: 28,
                            height: 28,
                            child: _refreshingModels
                                ? Padding(
                                    padding: const EdgeInsets.all(6),
                                    child: CircularProgressIndicator(
                                        strokeWidth: 1.5,
                                        color: c.brandAccentBright),
                                  )
                                : IconButton(
                                    key: const Key(
                                        'new_thread_refresh_models_btn'),
                                    padding: EdgeInsets.zero,
                                    visualDensity: VisualDensity.compact,
                                    tooltip: s.refreshModelsTooltip,
                                    icon: Icon(Icons.refresh,
                                        size: 15, color: c.foregroundSubtle),
                                    onPressed: () => unawaited(
                                        _refreshModelsFor(activeEng.id)),
                                  ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (showModelFilter) ...[
                      TextField(
                        key: const Key('new_thread_model_filter_field'),
                        controller: _modelFilterController,
                        onChanged: (v) => setState(() => _modelFilter = v),
                        style: const TextStyle(fontSize: AppType.uiCaption),
                        decoration: InputDecoration(
                          hintText: s.filterModelsHint,
                          isDense: true,
                          prefixIcon: Icon(Icons.search,
                              size: 16, color: c.foregroundSubtlest),
                          prefixIconConstraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          suffixIcon: _modelFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: s.close,
                                  icon: Icon(Icons.close,
                                      size: 15, color: c.foregroundSubtlest),
                                  onPressed: () {
                                    _modelFilterController.clear();
                                    setState(() => _modelFilter = '');
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (activeModels.isNotEmpty)
                      filteredModels.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Text(
                                s.noMatchingModels,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest),
                              ),
                            )
                          : ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 180),
                              child: SingleChildScrollView(
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: filteredModels.map((m) {
                                    final selected =
                                        effectiveModelId == m.value;
                                    final isLast =
                                        activeEng.lastModelId == m.value;
                                    return ChoiceChip(
                                      key: Key('new_thread_model_${m.value}'),
                                      visualDensity: VisualDensity.compact,
                                      label: ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 220),
                                        child: Text(
                                          isLast
                                              ? '${m.name} · ${s.lastUsedModelTag}'
                                              : m.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontWeight: selected
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      selected: selected,
                                      onSelected: (_) {
                                        setState(() => _selectedModelByEngine[
                                            activeEng.id] = m.value);
                                      },
                                    );
                                  }).toList(growable: false),
                                ),
                              ),
                            )
                    else
                      Text(
                        s.engineDefaultModelFallback,
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
                      ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context), child: Text(s.cancel)),
            FilledButton(
              key: const Key('confirm_create_thread_btn'),
              onPressed: _submit,
              child: Text(s.create),
            ),
          ],
        );
      },
    );
  }
}
