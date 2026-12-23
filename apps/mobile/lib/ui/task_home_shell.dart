import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/system_gestures.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import '../state/work_item_controller.dart';
import 'assistant_workspace_section.dart';
import 'backend_capability_card.dart';
import 'companion_inspector_pane.dart';
import 'conversation_pane.dart';
import 'home_needs_attention_strip.dart';
import 'host_switcher_sheet.dart';
import 'multi_pane_cockpit.dart';
import 'qr_scan_page.dart';
import 'task_home_chrome.dart';
import 'task_home_dialogs.dart';
import 'task_home_list_items.dart';
import 'task_home_model.dart';
import 'usage_quick_sheet.dart';
import 'work_item_detail_sheet.dart';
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

  final _TaskHomeViewCaches _viewCaches = _TaskHomeViewCaches();

  MultiPaneLayoutMode _multiPaneMode = MultiPaneLayoutMode.single;
  List<String?> _paneSlots = <String?>[null];
  int _focusedPaneIndex = 0;
  int? _maximizedPaneIndex;
  bool _multiPaneReplyExpanded = false;
  bool _multiPaneVisibleNow = false;
  bool _multiPaneOverlaySidebarOpen = false;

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
  double? _convDragDownX;
  double _convDragLastX = 0.0;
  double? _draggingInspectorWidth;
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

  bool get _isMultiPane => _multiPaneMode.isMultiPane;

  String? get _focusedPaneThreadId =>
      (_focusedPaneIndex >= 0 && _focusedPaneIndex < _paneSlots.length)
          ? _paneSlots[_focusedPaneIndex]
          : null;

  List<String> get _pinnedPaneThreadIds {
    if (!_isMultiPane) return const <String>[];
    return <String>[
      for (final tid in _paneSlots)
        if (tid != null && tid.isNotEmpty) tid,
    ];
  }

  void _syncPinnedPaneThreads() {
    unawaited(widget.controller.setPinnedPaneThreads(_pinnedPaneThreadIds));
  }

  void _clearSidebarDragState() {
    _draggingSidebarWidth = null;
    _dividerDragOriginX = null;
    _dividerDragOriginWidth = null;
  }

  void _clearConvDragState() {
    _convDragDownX = null;
    _convDragLastX = 0.0;
  }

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
      _clearSidebarDragState();
      _draggingInspectorWidth = null;
      _clearConvDragState();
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
    _clearSidebarDragState();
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
      if (nextCollapsed != _paneCollapsed || nextWidth != _savedSidebarWidth) {
        _clearSidebarDragState();
      }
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
      if (_isMultiPane) {
        if (nextThread != null) {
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
            _syncPinnedPaneThreads();
            needsRebuild = true;
          }
        } else if (nextWs != null) {
          if (_multiPaneOverlaySidebarOpen || _multiPaneReplyExpanded) {
            _multiPaneOverlaySidebarOpen = false;
            _multiPaneReplyExpanded = false;
            _clearSearchState();
            needsRebuild = true;
          }
        } else if (_lastWideLayout == false) {
          // Returning all the way back to narrow Task Home while folded exits
          // multi-pane cleanly so background subscriptions release and
          // unfolding later lands on Dual-Pane Task Home rather than forcing
          // the old grid.
          _resetMultiPaneState(clearControllerPins: true);
          needsRebuild = true;
        }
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
      if (_isMultiPane) {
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
    } else if (_isMultiPane &&
        widget.controller.connectionState ==
            KiteonConnectionState.disconnected &&
        widget.controller.threads.isEmpty &&
        widget.controller.pinnedPaneThreadIds.isEmpty) {
      // Explicit disconnect() cleared threads & pins while keeping activeHost;
      // reset multi-pane slots cleanly so reconnect never faces unpinned ghosts.
      _resetMultiPaneState();
      needsRebuild = true;
    } else if (_isMultiPane &&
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
        _syncPinnedPaneThreads();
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
        _isMultiPane &&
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
      _dismissMultiPaneOverlaySidebar();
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
    if (_maximizedPaneIndex != null && _isMultiPane) {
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
          _clearSidebarDragState();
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
    if (!_searchOpen && _query.isEmpty && _searchController.text.isEmpty) {
      return;
    }
    _searchController.clear();
    setState(() {
      _searchOpen = false;
      _query = '';
    });
  }

  void _dismissMultiPaneOverlaySidebar() {
    setState(() {
      _multiPaneOverlaySidebarOpen = false;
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
    if (_paneCollapsed == collapsed && _draggingSidebarWidth == null) {
      if (persist) {
        unawaited(widget.uiPrefs?.setDualPaneCollapsed(collapsed));
      }
      return;
    }
    setState(() {
      _paneCollapsed = collapsed;
      _clearSidebarDragState();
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
        _clearSidebarDragState();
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
    _clearSidebarDragState();
    _clearConvDragState();
    if (clearControllerPins) {
      unawaited(widget.controller.setPinnedPaneThreads(const <String>[]));
    }
  }

  List<String> _prioritizedAutoFillThreadIds(Set<String> excludeIds) {
    final ctrl = widget.controller;
    final candidates =
        ctrl.threads.where((t) => !excludeIds.contains(t.threadId)).toList();
    int statusRank(ThreadSummary t) {
      final st = ctrl.displayStatusForThread(t);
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
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    final currentFocusedTid = _focusedPaneThreadId ?? ctrl.selectedThreadId;

    if (nextMode == MultiPaneLayoutMode.single) {
      final hadOverlay = _multiPaneOverlaySidebarOpen;
      setState(() {
        _multiPaneMode = MultiPaneLayoutMode.single;
        _paneSlots = <String?>[currentFocusedTid];
        _focusedPaneIndex = 0;
        _maximizedPaneIndex = null;
        _multiPaneReplyExpanded = false;
        _multiPaneOverlaySidebarOpen = false;
        _clearSidebarDragState();
        _clearConvDragState();
        if (hadOverlay) {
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
    if (_isMultiPane) {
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

    final hadOverlay = _multiPaneOverlaySidebarOpen;
    setState(() {
      _multiPaneMode = nextMode;
      _paneSlots = nextSlots;
      _focusedPaneIndex = nextFocused;
      _maximizedPaneIndex = null;
      _multiPaneReplyExpanded = false;
      _multiPaneOverlaySidebarOpen = false;
      _clearSidebarDragState();
      _clearConvDragState();
      if (hadOverlay) {
        _clearSearchState();
      }
      _tabDropdownOpen = false;
      _inPaneOverlayActive = false;
      _inspector = null;
      _draggingInspectorWidth = null;
      if (screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
        _clearSearchState();
      }
    });

    _syncPinnedPaneThreads();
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
    if (!_isMultiPane || index < 0 || index >= _paneSlots.length) return;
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
    if (!_isMultiPane || index < 0 || index >= _paneSlots.length) return;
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
        _clearSidebarDragState();
        _clearConvDragState();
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
      _clearSidebarDragState();
    });
    _syncPinnedPaneThreads();
    final targetTid = remaining[nextFocused];
    if (targetTid != null && widget.controller.selectedThreadId != targetTid) {
      unawaited(widget.controller.selectThread(targetTid));
    }
  }

  Future<void> _swapPaneThread(int paneIndex) async {
    if (!_isMultiPane || paneIndex < 0 || paneIndex >= _paneSlots.length) {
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
        !_isMultiPane ||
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
    _syncPinnedPaneThreads();
    if (widget.controller.selectedThreadId != nextTid) {
      unawaited(widget.controller.selectThread(nextTid));
    }
  }

  void _addThreadToSplitPane(String threadId) {
    final ctrl = widget.controller;
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 0;

    if (_isMultiPane) {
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
        _syncPinnedPaneThreads();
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
          _clearSidebarDragState();
          _clearConvDragState();
          if (screenW > 0 && screenW < 1080.0) {
            _paneCollapsed = true;
            _hasUnfoldOverride = true;
          }
        });
        _syncPinnedPaneThreads();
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
      _syncPinnedPaneThreads();
      if (ctrl.selectedThreadId != threadId) {
        unawaited(ctrl.selectThread(threadId));
      }
      return;
    }

    final currentSelected = ctrl.selectedThreadId;
    if (currentSelected == null || currentSelected == threadId) {
      unawaited(ctrl.selectThread(threadId));
      return;
    }
    setState(() {
      _multiPaneMode = MultiPaneLayoutMode.split2;
      _paneSlots = <String?>[currentSelected, threadId];
      _focusedPaneIndex = 1;
      _maximizedPaneIndex = null;
      _multiPaneReplyExpanded = false;
      _multiPaneOverlaySidebarOpen = false;
      _tabDropdownOpen = false;
      _inspector = null;
      _draggingInspectorWidth = null;
      _clearSidebarDragState();
      _clearConvDragState();
      if (screenW > 0 && screenW < 1080.0) {
        _paneCollapsed = true;
        _hasUnfoldOverride = true;
      }
    });
    _syncPinnedPaneThreads();
    if (ctrl.selectedThreadId != threadId) {
      unawaited(ctrl.selectThread(threadId));
    }
  }

  void _onSelectThreadFromList(String threadId) {
    _closeSearch();
    if (!_isMultiPane) {
      unawaited(widget.controller.selectThread(threadId));
      return;
    }
    final existingIdx = _paneSlots.indexOf(threadId);
    if (existingIdx >= 0) {
      final hadOverlayOrMax =
          _maximizedPaneIndex != null || _multiPaneOverlaySidebarOpen;
      _maximizedPaneIndex = null;
      _multiPaneOverlaySidebarOpen = false;
      if (hadOverlayOrMax) {
        setState(() {});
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
    _syncPinnedPaneThreads();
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
  }) =>
      runCreateThreadFlow(
        context,
        controller: widget.controller,
        strings: widget.strings,
        onNotice: _showNotice,
        lockedWorkspace: lockedWorkspace,
        onBeforeCreate: targetPaneIndex != null
            ? () {
                if (_isMultiPane &&
                    targetPaneIndex >= 0 &&
                    targetPaneIndex < _paneSlots.length) {
                  setState(() => _focusedPaneIndex = targetPaneIndex);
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
        onCreateTabInWorkspace: (ws) =>
            _showCreateThreadDialog(lockedWorkspace: ws),
        codeHighlightEnabled: widget.codeHighlightEnabled,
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
    if (prefs != null &&
        !identical(KiteonUiPrefsScope.readOf(context), prefs)) {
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
          _clearSidebarDragState();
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
        if (!inspectorActive) {
          _draggingInspectorWidth = null;
        }
        final viewingEmptyWorkspace =
            ctrl.selectedThreadId == null && ctrl.selectedWorkspaceId != null;
        final multiPaneGridActive = wide &&
            _isMultiPane &&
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
          _clearConvDragState();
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
            _clearSidebarDragState();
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
          _multiPaneReplyExpanded = false;
          _clearSidebarDragState();
          _draggingInspectorWidth = null;
          _clearConvDragState();
          if (_multiPaneOverlaySidebarOpen ||
              (wasWide == true && (_searchOpen || _query.isNotEmpty))) {
            _clearSearchState(deferControllerClear: true);
          }
          _multiPaneOverlaySidebarOpen = false;
          if (!ctrl.hasOpenConversationOrWorkspace && _isMultiPane) {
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
              _dismissMultiPaneOverlaySidebar();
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
                              ? _buildWideWorkspace(
                                  context,
                                  ctrl: ctrl,
                                  s: s,
                                  hostLabel: hostLabel,
                                  width: width,
                                  multiPaneGridActive: multiPaneGridActive,
                                  multiPaneImeBottomInset:
                                      multiPaneImeBottomInset,
                                  inspectorActive: inspectorActive,
                                  canQuickOpenInspector: canQuickOpenInspector,
                                  activeInspectables: activeInspectables,
                                  activeThreadIdForInspector:
                                      activeTidForInspector,
                                )
                              : !ctrl.hasOpenConversationOrWorkspace
                                  ? KeyedSubtree(
                                      key: const Key('narrow_thread_list'),
                                      child: _buildTaskHomePane(
                                        context,
                                        ctrl,
                                        s,
                                        compact: false,
                                      ),
                                    )
                                  : KeyedSubtree(
                                      key:
                                          const Key('narrow_conversation_pane'),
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

  Widget _buildWideWorkspace(
    BuildContext context, {
    required SessionController ctrl,
    required KiteonStrings s,
    required String hostLabel,
    required double width,
    required bool multiPaneGridActive,
    required double multiPaneImeBottomInset,
    required bool inspectorActive,
    required bool canQuickOpenInspector,
    required ThreadInspectableSummary? activeInspectables,
    required String? activeThreadIdForInspector,
  }) {
    final c = context.colors;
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
    final leftUsedWidth = _paneCollapsed ? 30.0 : (paneWidth + 16.0);

    return Stack(
      children: [
        Positioned.fill(
          child: Row(
            key: const Key('wide_dual_pane_shell'),
            children: [
              if (!_paneCollapsed) ...[
                _SidebarSwipeLeftDetector(
                  gestureKey: const Key('wide_sidebar_swipe_region'),
                  enabled: !_paneCollapsed,
                  haptic: true,
                  onSwipeCollapse: () {
                    _clearSidebarDragState();
                    _setPaneCollapsed(true);
                  },
                  child: SizedBox(
                    width: paneWidth,
                    child: ColoredBox(
                      color: c.sidebar,
                      child:
                          _buildTaskHomePane(context, ctrl, s, compact: true),
                    ),
                  ),
                ),
                DraggablePaneDivider(
                  gestureKey: const Key('wide_sidebar_resize_divider'),
                  tooltip: s.resizeSidebarTooltip,
                  dragging: _draggingSidebarWidth != null,
                  onDragDown: (d) {
                    _dividerDragOriginX = d.globalPosition.dx;
                    _dividerDragOriginWidth = resolvedSidebarWidth;
                  },
                  onDragStart: (d) {
                    final globalX = d.globalPosition.dx;
                    setState(() {
                      final originX = _dividerDragOriginX ?? globalX;
                      final originW =
                          _dividerDragOriginWidth ?? resolvedSidebarWidth;
                      _dividerDragOriginX = originX;
                      _dividerDragOriginWidth = originW;
                      _draggingSidebarWidth = (originW + (globalX - originX))
                          .clamp(120.0, maxSidebarDragWidth);
                    });
                  },
                  onDragUpdate: (d) {
                    final globalX = d.globalPosition.dx;
                    setState(() {
                      final originX = _dividerDragOriginX ?? globalX;
                      final originW =
                          _dividerDragOriginWidth ?? resolvedSidebarWidth;
                      _draggingSidebarWidth = (originW + (globalX - originX))
                          .clamp(120.0, maxSidebarDragWidth);
                    });
                  },
                  onDragEnd: (velocityX) {
                    final current =
                        _draggingSidebarWidth ?? resolvedSidebarWidth;
                    _dividerDragOriginX = null;
                    _dividerDragOriginWidth = null;
                    if (velocityX < -280.0 ||
                        current < kiteonSidebarSnapCollapseThreshold) {
                      unawaited(HapticFeedback.lightImpact()
                          .catchError((Object _) {}));
                      setState(() => _draggingSidebarWidth = null);
                      _setPaneCollapsed(true);
                      return;
                    }
                    final clamped = current.clamp(
                      kiteonSidebarMinWidth,
                      maxSidebarDragWidth,
                    );
                    setState(() {
                      _draggingSidebarWidth = null;
                      _savedSidebarWidth = clamped;
                    });
                    unawaited(widget.uiPrefs?.setDualPaneSidebarWidth(clamped));
                  },
                  onDragCancel: () {
                    _dividerDragOriginX = null;
                    _dividerDragOriginWidth = null;
                    if (_draggingSidebarWidth != null) {
                      setState(() => _draggingSidebarWidth = null);
                    }
                  },
                  onDoubleTapReset: () {
                    unawaited(HapticFeedback.selectionClick()
                        .catchError((Object _) {}));
                    setState(() {
                      _clearSidebarDragState();
                      _savedSidebarWidth = null;
                    });
                    unawaited(widget.uiPrefs?.setDualPaneSidebarWidth(null));
                  },
                ),
              ] else
                CollapsedSidebarHandle(
                  tooltip: s.swipeExpandSidebarTooltip,
                  onExpand: _togglePaneCollapsed,
                ),
              Expanded(
                child: Builder(
                  builder: (context) {
                    if (multiPaneGridActive) {
                      return MultiPaneCockpitWorkspace(
                        controller: ctrl,
                        promptController: _promptController,
                        strings: s,
                        mode: _multiPaneMode,
                        paneSlots: _paneSlots,
                        focusedPaneIndex: _focusedPaneIndex,
                        replyExpanded: _multiPaneReplyExpanded,
                        imeBottomInset: multiPaneImeBottomInset,
                        onReplyExpandedChanged: (expanded) {
                          if (_multiPaneReplyExpanded != expanded && mounted) {
                            setState(() => _multiPaneReplyExpanded = expanded);
                          }
                        },
                        leftOffsetPx: leftUsedWidth,
                        onFocusPane: _focusPane,
                        onToggleMaximize: _toggleMaximizePane,
                        onClosePane: _closePane,
                        onSwapPaneThread: (idx) =>
                            unawaited(_swapPaneThread(idx)),
                        onCreateThreadForPane: (idx) => unawaited(
                            _showCreateThreadDialog(targetPaneIndex: idx)),
                        onInspectDiff: (tid, diffs, {initialPath}) {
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
                              tab: CompanionInspectorTab.subagent,
                              selectedSubagentEntryId: entry.id,
                            ),
                          );
                        },
                        onInspectPlan: (tid, title, markdown) {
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
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                        followStreamingOutput: widget.followStreamingOutput,
                        toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
                        groupConsecutiveTools: widget.groupConsecutiveTools,
                        groupFailedTools: widget.groupFailedTools,
                        autoDrainQueue: widget.autoDrainQueue,
                        onToggleAutoDrain: widget.onToggleAutoDrain,
                        onPickImage: widget.onPickImage,
                        onRenameThread: (t) => _renameThreadById(ctrl, t, s),
                        onDeleteThread: (t) => _deleteThreadById(ctrl, t, s),
                        now: widget.homeNow,
                      );
                    }
                    return _buildSingleOrInspectorArea(
                      context,
                      ctrl: ctrl,
                      s: s,
                      hostLabel: hostLabel,
                      width: width,
                      leftUsedWidth: leftUsedWidth,
                      inspectorActive: inspectorActive,
                      canQuickOpenInspector: canQuickOpenInspector,
                      activeInspectables: activeInspectables,
                      activeThreadIdForInspector: activeThreadIdForInspector,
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
                key: const Key('multi_pane_sidebar_overlay_scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: _dismissMultiPaneOverlaySidebar,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.24),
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
            child: _SidebarSwipeLeftDetector(
              enabled: _multiPaneOverlaySidebarOpen,
              onSwipeCollapse: _dismissMultiPaneOverlaySidebar,
              child: Material(
                key: const Key('multi_pane_sidebar_overlay_drawer'),
                elevation: 10,
                color: c.sidebar,
                shape: Border(right: BorderSide(color: c.border)),
                child: _buildTaskHomePane(context, ctrl, s, compact: true),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSingleOrInspectorArea(
    BuildContext context, {
    required SessionController ctrl,
    required KiteonStrings s,
    required String hostLabel,
    required double width,
    required double leftUsedWidth,
    required bool inspectorActive,
    required bool canQuickOpenInspector,
    required ThreadInspectableSummary? activeInspectables,
    required String? activeThreadIdForInspector,
  }) {
    final mainAreaWidth = math.max(320.0, width - leftUsedWidth);
    final hinge = resolveVerticalHinge(context);
    final useHingeSnap = inspectorActive &&
        hinge != null &&
        _paneCollapsed &&
        _draggingInspectorWidth == null &&
        _inspectorFraction == null &&
        (hinge.leftPaneWidth - leftUsedWidth) >= 260.0 &&
        (width - hinge.rightPaneStart) >= 260.0;
    final maxInspectorW = math.max(
      240.0,
      math.min(mainAreaWidth - 280.0 - 12.0, 540.0),
    );
    final defaultInspectorW = (mainAreaWidth * (_inspectorFraction ?? 0.48))
        .clamp(240.0, maxInspectorW);
    final effectiveInspectorW = (_draggingInspectorWidth ?? defaultInspectorW)
        .clamp(240.0, maxInspectorW);

    final convWidget = GestureDetector(
      key: const Key('wide_conversation_swipe_region'),
      behavior: HitTestBehavior.translucent,
      onHorizontalDragDown: (d) {
        _convDragDownX = d.globalPosition.dx;
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragStart: (d) {
        _convDragDownX ??= d.globalPosition.dx;
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragUpdate: (d) {
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragEnd: (d) {
        final vx = d.primaryVelocity ?? 0.0;
        final totalDx =
            _convDragDownX != null ? (_convDragLastX - _convDragDownX!) : 0.0;
        if (_paneCollapsed &&
            !_tabDropdownOpen &&
            (vx > 240.0 || totalDx > 60.0)) {
          unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
          _setPaneCollapsed(false);
        } else if (canQuickOpenInspector &&
            !_tabDropdownOpen &&
            activeThreadIdForInspector != null &&
            activeInspectables != null &&
            (vx < -240.0 || totalDx < -60.0)) {
          unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
          _openInspector(
            CompanionInspectorState(
              threadId: activeThreadIdForInspector,
              tab: activeInspectables.defaultTab,
            ),
          );
        }
        _clearConvDragState();
      },
      onHorizontalDragCancel: _clearConvDragState,
      child: !ctrl.hasOpenConversationOrWorkspace
          ? DualPaneEmptyView(
              strings: s,
              collapsed: _paneCollapsed,
              canCreate: ctrl.isConnected && !ctrl.isBusy,
              onExpand: _paneCollapsed ? _togglePaneCollapsed : null,
              onCreateThread: _showCreateThreadDialog,
            )
          : ConversationPane(
              key: _conversationPaneKey,
              controller: ctrl,
              promptController: _promptController,
              strings: s,
              showBackButton: false,
              hostLabel: hostLabel,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              followStreamingOutput: widget.followStreamingOutput,
              toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
              groupConsecutiveTools: widget.groupConsecutiveTools,
              groupFailedTools: widget.groupFailedTools,
              autoDrainQueue: widget.autoDrainQueue,
              onToggleAutoDrain: widget.onToggleAutoDrain,
              onPickImage: widget.onPickImage,
              onRenameThread: (t) => _renameThreadById(ctrl, t, s),
              onDeleteThread: (t) => _deleteThreadById(ctrl, t, s),
              onCreateTabInWorkspace: (ws) =>
                  unawaited(_showCreateThreadDialog(lockedWorkspace: ws)),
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
              onInspectDiff: (diffs, {initialPath}) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                _openInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.diff,
                    selectedDiffPath: initialPath,
                  ),
                );
              },
              onInspectSubagent: (entry) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                _openInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.subagent,
                    selectedSubagentEntryId: entry.id,
                  ),
                );
              },
              onInspectPlan: (title, markdown) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                _openInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.plan,
                    planTitle: title,
                    planMarkdown: markdown,
                  ),
                );
              },
              onInspectWorkItem: (itemRef) {
                final tid = ctrl.selectedThreadId;
                final th = tid != null ? ctrl.threadById(tid) : null;
                final wsId = th?.workspaceId;
                if (tid == null || wsId == null || wsId.isEmpty) return;
                if (itemRef != null && itemRef.isNotEmpty) {
                  unawaited(ctrl.workItemController.openItem(
                    itemRef: itemRef,
                    workspaceId: wsId,
                    threadId: tid,
                    force: true,
                  ));
                }
                unawaited(ctrl.workItemController.markOpened(workspaceId: wsId));
                _openInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.items,
                    selectedWorkItemRef: itemRef,
                  ),
                );
              },
              onInPaneOverlayChanged: (active) {
                _inPaneOverlayActive = active;
              },
              showRestoreGridButton:
                  _isMultiPane && _maximizedPaneIndex != null,
              onToggleMaximize: (_isMultiPane && _maximizedPaneIndex != null)
                  ? () => setState(() => _maximizedPaneIndex = null)
                  : null,
              now: widget.homeNow,
            ),
    );

    if (!inspectorActive) {
      if (!canQuickOpenInspector ||
          activeThreadIdForInspector == null ||
          activeInspectables == null) {
        return convWidget;
      }
      return Stack(
        children: [
          Positioned.fill(child: convWidget),
          Align(
            alignment: const Alignment(1.0, 0.22),
            child: CollapsedInspectorHandle(
              tooltip: s.inspectorOpenTooltip,
              onOpen: () => _openInspector(
                CompanionInspectorState(
                  threadId: activeThreadIdForInspector,
                  tab: activeInspectables.defaultTab,
                ),
              ),
            ),
          ),
        ],
      );
    }

    final inspectorWidget = CompanionInspectorPane(
      controller: ctrl,
      state: _inspector!,
      strings: s,
      codeHighlightEnabled: widget.codeHighlightEnabled,
      onStateChanged: (next) => setState(() {
        _inspector = next;
        _draggingInspectorWidth = null;
      }),
      onClose: _closeInspector,
    );

    final hingeDividerW = useHingeSnap ? math.max(12.0, hinge.gapWidth) : 12.0;
    final hingeLeftConvW = useHingeSnap
        ? math.max(260.0, hinge.leftPaneWidth - leftUsedWidth)
        : 0.0;
    final actualHingeInspectorW = useHingeSnap
        ? math.max(
            240.0,
            mainAreaWidth - hingeLeftConvW - hingeDividerW,
          )
        : effectiveInspectorW;

    final dividerWidget = DraggablePaneDivider(
      key: useHingeSnap
          ? const Key('hinge_aligned_inspector_divider')
          : const Key('wide_inspector_resize_divider'),
      tooltip: s.resizeInspectorTooltip,
      width: hingeDividerW,
      dragging: _draggingInspectorWidth != null,
      onDragStart: (_) {
        setState(() {
          _draggingInspectorWidth = actualHingeInspectorW;
        });
      },
      onDragUpdate: (d) {
        setState(() {
          final base = _draggingInspectorWidth ?? effectiveInspectorW;
          _draggingInspectorWidth =
              (base - d.delta.dx).clamp(120.0, maxInspectorW);
        });
      },
      onDragEnd: (velocityX) {
        final current = _draggingInspectorWidth ?? effectiveInspectorW;
        if (velocityX > 450.0 || current < 190.0) {
          unawaited(HapticFeedback.lightImpact().catchError((Object _) {}));
          _closeInspector();
          return;
        }
        final clamped = current.clamp(240.0, maxInspectorW);
        setState(() {
          _draggingInspectorWidth = null;
          _inspectorFraction = (clamped / mainAreaWidth).clamp(0.32, 0.64);
        });
      },
      onDragCancel: () {
        if (_draggingInspectorWidth != null) {
          setState(() => _draggingInspectorWidth = null);
        }
      },
      onDoubleTapReset: () {
        unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
        setState(() {
          _draggingInspectorWidth = null;
          _inspectorFraction = null;
        });
      },
    );

    if (useHingeSnap) {
      return Row(
        key: const Key('hinge_aligned_inspector_split'),
        children: [
          SizedBox(width: hingeLeftConvW, child: convWidget),
          dividerWidget,
          Expanded(child: inspectorWidget),
        ],
      );
    }

    return Row(
      key: const Key('wide_inspector_split'),
      children: [
        Expanded(child: convWidget),
        dividerWidget,
        SizedBox(
          width: effectiveInspectorW,
          child: inspectorWidget,
        ),
      ],
    );
  }

  Widget _buildTaskHomePane(
    BuildContext context,
    SessionController ctrl,
    KiteonStrings s, {
    required bool compact,
  }) {
    final c = context.colors;
    final items = _viewCaches.buildItems(
      controller: ctrl,
      strings: s,
      mode: _mode,
      query: _query,
      collapsedGroups: _collapsedGroups,
      groupVisibleCounts: _groupVisibleCounts,
      fullyExpandedGroups: _fullyExpandedGroups,
      now: widget.homeNow,
    );
    final inHierarchyWorkspacesMode =
        _mode == TaskHomeMode.workspaces && ctrl.workspaceHierarchySupported;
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
          HomeNeedsAttentionStrip(
            controller: ctrl,
            strings: s,
            now: widget.homeNow,
            onOpenThread: (t) {
              _closeSearch();
              unawaited(ctrl.selectThread(t.threadId));
            },
            onOpenWorkItem: (item) {
              _closeSearch();
              final wsId = item.workspaceId ?? '';
              final isWide = MediaQuery.sizeOf(context).width >= 600;
              if (isWide && !_isMultiPane && wsId.isNotEmpty) {
                unawaited(ctrl.selectWorkspace(wsId));
                final tid = ctrl.selectedThreadId ??
                    ctrl.threads
                        .where((t) => t.workspaceId == wsId)
                        .firstOrNull
                        ?.threadId;
                if (tid != null) {
                  unawaited(ctrl.workItemController.openItem(
                    itemRef: item.itemId,
                    workspaceId: wsId,
                    threadId: tid,
                    force: true,
                  ));
                  unawaited(
                    ctrl.workItemController.markOpened(workspaceId: wsId),
                  );
                  _openInspector(
                    CompanionInspectorState(
                      threadId: tid,
                      tab: CompanionInspectorTab.items,
                      selectedWorkItemRef: item.itemId,
                    ),
                  );
                  return;
                }
              }
              if (wsId.isEmpty) return;
              unawaited(ctrl.workItemController.openItem(
                itemRef: item.itemId,
                workspaceId: wsId,
                threadId: item.originThreadId,
                force: true,
              ));
              unawaited(showWorkItemDetailSheet(
                context: context,
                controller: ctrl.workItemController,
                workspaceId: wsId,
                threadId: item.originThreadId,
                strings: s,
                initialItemRef: item.itemId,
                onOpenThread: (tid) => unawaited(ctrl.selectThread(tid)),
                codeHighlightEnabled: widget.codeHighlightEnabled,
              ));
            },
          ),
          Expanded(
            child: RefreshIndicator.adaptive(
              key: const Key('thread_list_refresh'),
              onRefresh: ctrl.refreshThreads,
              child: _TaskHomeMinuteTicker(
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
                            WideNewThreadRow(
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
                                  child: WideNewThreadRow(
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
                                TaskHomeItemKind.group => TaskHomeGroupHeader(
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
                                TaskHomeItemKind.project =>
                                  TaskHomeProjectGroupHeader(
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
                                TaskHomeItemKind.assistantsHeader =>
                                  AssistantSectionHeader(
                                    strings: s,
                                    count: item.count,
                                    running: item.running,
                                    waiting: item.waiting,
                                    collapsed: item.collapsed,
                                    compact: compact,
                                    onToggle: () => _toggleGroupCollapsed(
                                        kAssistantsSectionGroupKey),
                                  ),
                                TaskHomeItemKind.workspace =>
                                  item.workspace!.isAssistant
                                      ? AssistantWorkspaceRow(
                                          workspace: item.workspace!,
                                          threads: item.workspaceThreads,
                                          strings: s,
                                          running: item.running,
                                          waiting: item.waiting,
                                          unread: item.unread,
                                          needsAttention: ctrl.workItemController
                                              .needsAttentionForWorkspace(
                                                item.workspace!.workspaceId,
                                              ),
                                          compact: compact,
                                          selected: item.workspace!.workspaceId ==
                                              (ctrl.selectedWorkspaceId ??
                                                  ctrl.activeWorkspace
                                                      ?.workspaceId),
                                          onTap: () {
                                            _closeSearch();
                                            unawaited(ctrl.selectWorkspace(
                                                item.workspace!.workspaceId));
                                          },
                                          onLongPress: () => unawaited(
                                              _showWorkspaceActionsSheet(
                                                  ctrl, item.workspace!, s)),
                                        )
                                      : compact
                                    ? TaskHomeCompactWorkspaceRow(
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
                                                ctrl, item.workspace!, s)),
                                      )
                                    : TaskHomeWorkspaceRowCard(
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
                                                ctrl, item.workspace!, s)),
                                      ),
                                TaskHomeItemKind.thread => compact
                                    ? TaskHomeCompactThreadRow(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        paneBadgeNumber: _isMultiPane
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
                                    : TaskHomeThreadRowCard(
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
                                        showWorkspaceTag: _mode ==
                                                TaskHomeMode.recent ||
                                            (item.thread!.workspaceId == null ||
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
                                          unawaited(ctrl.selectThread(
                                              item.thread!.threadId));
                                        },
                                        onLongPress: () => unawaited(
                                            _showThreadActionsSheet(
                                                ctrl, item.thread!, s)),
                                      ),
                                TaskHomeItemKind.more => TaskHomeGroupMoreRow(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onShowMore: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        setState(() {
                                          final base = _groupVisibleCounts[
                                                  gKey] ??
                                              taskHomeGroupDefaultVisible(gKey);
                                          if (base < 0 || item.count <= 5) {
                                            _fullyExpandedGroups.add(gKey);
                                          } else {
                                            _groupVisibleCounts[gKey] =
                                                base + 5;
                                          }
                                        });
                                      }
                                    },
                                    onExpandAll: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        setState(() =>
                                            _fullyExpandedGroups.add(gKey));
                                      }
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

/// Memoizes derived Task Home list items and Companion Inspector summaries
/// across high-frequency controller rebuilds.
class _TaskHomeViewCaches {
  ThreadTimelineState? _inspectablesTimeline;
  int _inspectablesRev = -1;
  ThreadInspectableSummary? _inspectablesSummary;

  List<ThreadSummary>? _homeThreads;
  List<ProjectDescriptor>? _homeProjects;
  List<WorkspaceDescriptor>? _homeWorkspaces;
  TaskHomeMode? _homeMode;
  bool _homeHierarchy = false;
  String _homeQuery = '';
  Set<String> _homeCollapsed = const {};
  Map<String, int> _homeVisibleCounts = const {};
  Set<String> _homeFullyExpanded = const {};
  Set<String> _homeUnread = const {};
  Map<String, int> _homeWorkItemAttention = const {};
  DateTime? _homeNow;
  int _homeDayStamp = -1;
  bool _homeIsZh = false;
  List<TaskHomeItem> _homeItems = const [];

  ThreadInspectableSummary inspectablesFor(ThreadTimelineState? timeline) {
    final rev = timeline?.revision ?? -1;
    if (_inspectablesSummary != null &&
        identical(_inspectablesTimeline, timeline) &&
        _inspectablesRev == rev) {
      return _inspectablesSummary!;
    }
    final summary = summarizeThreadInspectables(timeline);
    _inspectablesTimeline = timeline;
    _inspectablesRev = rev;
    _inspectablesSummary = summary;
    return summary;
  }

  List<TaskHomeItem> buildItems({
    required SessionController controller,
    required KiteonStrings strings,
    required TaskHomeMode mode,
    required String query,
    required Set<String> collapsedGroups,
    required Map<String, int> groupVisibleCounts,
    required Set<String> fullyExpandedGroups,
    DateTime? now,
  }) {
    final threads = controller.threads;
    final projects = controller.projects;
    final workspaces = controller.workspaces;
    final hierarchy = controller.workspaceHierarchySupported;
    final unread = controller.unreadThreadIds;
    final workItemAtt =
        controller.workItemController.attention?.byWorkspace ?? const {};
    final ref = (now ?? DateTime.now()).toLocal();
    final dayStamp = ref.year * 10000 + ref.month * 100 + ref.day;

    if (identical(_homeThreads, threads) &&
        identical(_homeProjects, projects) &&
        identical(_homeWorkspaces, workspaces) &&
        _homeMode == mode &&
        _homeHierarchy == hierarchy &&
        _homeQuery == query &&
        _homeNow == now &&
        _homeDayStamp == dayStamp &&
        _homeIsZh == strings.isZh &&
        setEquals(_homeCollapsed, collapsedGroups) &&
        mapEquals(_homeVisibleCounts, groupVisibleCounts) &&
        setEquals(_homeFullyExpanded, fullyExpandedGroups) &&
        setEquals(_homeUnread, unread) &&
        mapEquals(_homeWorkItemAttention, workItemAtt)) {
      return _homeItems;
    }

    final items = buildTaskHomeItems(
      threads: threads,
      mode: mode,
      otherWorkspaceLabel: strings.otherWorkspace,
      todayLabel: strings.bucketToday,
      yesterdayLabel: strings.bucketYesterday,
      thisWeekLabel: strings.bucketThisWeek,
      earlierLabel: strings.bucketEarlier,
      workspaceHierarchySupported: hierarchy,
      projects: projects,
      workspaces: workspaces,
      otherProjectLabel: strings.otherProject,
      unassignedWorkspaceLabel: strings.unassignedWorkspaceGroup,
      collapsedGroups: collapsedGroups,
      groupVisibleCounts: groupVisibleCounts,
      fullyExpandedGroups: fullyExpandedGroups,
      unreadThreadIds: unread,
      workItemNeedsAttentionByWorkspace: workItemAtt,
      query: query,
      now: now,
    );
    _homeThreads = threads;
    _homeProjects = projects;
    _homeWorkspaces = workspaces;
    _homeMode = mode;
    _homeHierarchy = hierarchy;
    _homeQuery = query;
    _homeCollapsed = Set<String>.of(collapsedGroups);
    _homeVisibleCounts = Map<String, int>.of(groupVisibleCounts);
    _homeFullyExpanded = Set<String>.of(fullyExpandedGroups);
    _homeUnread = Set<String>.of(unread);
    _homeWorkItemAttention = Map<String, int>.of(workItemAtt);
    _homeNow = now;
    _homeDayStamp = dayStamp;
    _homeIsZh = strings.isZh;
    _homeItems = items;
    return items;
  }
}

/// Foreground-only 1-minute ticker refreshing relative time labels on visible
/// cards without rebuilding the rest of [TaskHomeShell].
class _TaskHomeMinuteTicker extends StatefulWidget {
  const _TaskHomeMinuteTicker({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_TaskHomeMinuteTicker> createState() => _TaskHomeMinuteTickerState();
}

class _TaskHomeMinuteTickerState extends State<_TaskHomeMinuteTicker>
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

class _SidebarSwipeLeftDetector extends StatefulWidget {
  const _SidebarSwipeLeftDetector({
    this.gestureKey,
    required this.enabled,
    this.haptic = false,
    required this.onSwipeCollapse,
    required this.child,
  });

  final Key? gestureKey;
  final bool enabled;
  final bool haptic;
  final VoidCallback onSwipeCollapse;
  final Widget child;

  @override
  State<_SidebarSwipeLeftDetector> createState() =>
      _SidebarSwipeLeftDetectorState();
}

class _SidebarSwipeLeftDetectorState extends State<_SidebarSwipeLeftDetector> {
  final Map<int, Offset> _pointerDown = {};
  double? _dragDownX;
  double _dragLastX = 0.0;
  bool _triggered = false;

  @override
  void didUpdateWidget(covariant _SidebarSwipeLeftDetector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _triggered) {
      _triggered = false;
    }
  }

  void _trigger() {
    if (_triggered || !widget.enabled) return;
    _triggered = true;
    if (widget.haptic) {
      unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    }
    widget.onSwipeCollapse();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (ev) {
        if (_pointerDown.isEmpty) {
          _triggered = false;
        }
        _pointerDown[ev.pointer] = ev.position;
      },
      onPointerUp: (ev) {
        final start = _pointerDown.remove(ev.pointer);
        if (start == null || !widget.enabled) return;
        final dx = ev.position.dx - start.dx;
        final dy = ev.position.dy - start.dy;
        if (dx < -56.0 && dx.abs() > dy.abs() * 1.4) {
          _trigger();
        }
      },
      onPointerCancel: (ev) {
        _pointerDown.remove(ev.pointer);
      },
      child: GestureDetector(
        key: widget.gestureKey,
        behavior: HitTestBehavior.translucent,
        onHorizontalDragDown: (d) {
          _dragDownX = d.globalPosition.dx;
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragStart: (d) {
          _dragDownX ??= d.globalPosition.dx;
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragUpdate: (d) {
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragEnd: (d) {
          final vx = d.primaryVelocity ?? 0.0;
          final totalDx = _dragDownX != null ? (_dragLastX - _dragDownX!) : 0.0;
          if (widget.enabled && (vx < -220.0 || totalDx < -52.0)) {
            _trigger();
          }
          _dragDownX = null;
          _dragLastX = 0.0;
        },
        onHorizontalDragCancel: () {
          _dragDownX = null;
          _dragLastX = 0.0;
        },
        child: widget.child,
      ),
    );
  }
}
