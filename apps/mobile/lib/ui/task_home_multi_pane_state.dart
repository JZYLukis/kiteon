import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

import '../state/session_controller.dart';
import 'multi_pane_cockpit.dart';

/// Encapsulates multi-pane slot allocation, focus, maximize, pruning, and
/// layout-mode transitions for [TaskHomeShell] (ADR 0009).
class TaskHomeMultiPaneState {
  MultiPaneLayoutMode mode = MultiPaneLayoutMode.single;
  List<String?> paneSlots = <String?>[null];
  int focusedPaneIndex = 0;
  int? maximizedPaneIndex;
  bool replyExpanded = false;
  bool visibleNow = false;
  bool overlaySidebarOpen = false;

  bool get isMultiPane => mode.isMultiPane;

  String? get focusedThreadId =>
      (focusedPaneIndex >= 0 && focusedPaneIndex < paneSlots.length)
          ? paneSlots[focusedPaneIndex]
          : null;

  List<String> get pinnedThreadIds {
    if (!mode.isMultiPane) return const <String>[];
    return <String>[
      for (final tid in paneSlots)
        if (tid != null && tid.isNotEmpty) tid,
    ];
  }

  void reset() {
    mode = MultiPaneLayoutMode.single;
    paneSlots = <String?>[null];
    focusedPaneIndex = 0;
    maximizedPaneIndex = null;
    replyExpanded = false;
    visibleNow = false;
    overlaySidebarOpen = false;
  }

  void syncPinnedThreads(SessionController controller) {
    unawaited(controller.setPinnedPaneThreads(pinnedThreadIds));
  }

  List<String> prioritizedAutoFillThreadIds(
    SessionController controller,
    Set<String> excludeIds,
  ) {
    final candidates = controller.threads
        .where((t) => !excludeIds.contains(t.threadId))
        .toList();
    int statusRank(ThreadSummary t) {
      final st = controller.displayStatusForThread(t);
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

  /// Reconciles active thread/workspace changes emitted by [SessionController].
  ({
    bool changed,
    bool syncPins,
    bool clearSearch,
    bool resetWithPinClear,
  }) reconcileSelectionChange({
    required String? nextThread,
    required String? nextWorkspace,
    required bool? lastWideLayout,
  }) {
    if (!mode.isMultiPane) {
      return (
        changed: false,
        syncPins: false,
        clearSearch: false,
        resetWithPinClear: false,
      );
    }
    if (nextThread != null) {
      var changed = false;
      var syncPins = false;
      final existingIdx = paneSlots.indexOf(nextThread);
      if (existingIdx >= 0) {
        if (focusedPaneIndex != existingIdx) {
          focusedPaneIndex = existingIdx;
          changed = true;
        }
        if (maximizedPaneIndex != null && maximizedPaneIndex != existingIdx) {
          maximizedPaneIndex = existingIdx;
          changed = true;
        }
      } else if (focusedPaneIndex >= 0 && focusedPaneIndex < paneSlots.length) {
        paneSlots[focusedPaneIndex] = nextThread;
        if (maximizedPaneIndex != null &&
            maximizedPaneIndex != focusedPaneIndex) {
          maximizedPaneIndex = focusedPaneIndex;
        }
        syncPins = true;
        changed = true;
      }
      return (
        changed: changed,
        syncPins: syncPins,
        clearSearch: false,
        resetWithPinClear: false,
      );
    }
    if (nextWorkspace != null) {
      if (overlaySidebarOpen || replyExpanded) {
        overlaySidebarOpen = false;
        replyExpanded = false;
        return (
          changed: true,
          syncPins: false,
          clearSearch: true,
          resetWithPinClear: false,
        );
      }
      return (
        changed: false,
        syncPins: false,
        clearSearch: false,
        resetWithPinClear: false,
      );
    }
    if (lastWideLayout == false) {
      // Returning all the way back to narrow Task Home while folded exits
      // multi-pane cleanly so background subscriptions release and unfolding
      // later lands on Dual-Pane Task Home rather than forcing the old grid.
      reset();
      return (
        changed: true,
        syncPins: false,
        clearSearch: false,
        resetWithPinClear: true,
      );
    }
    return (
      changed: false,
      syncPins: false,
      clearSearch: false,
      resetWithPinClear: false,
    );
  }

  /// Removes deleted threads from pane slots and resets invalid maximize state.
  bool pruneMissingThreads(Set<String> liveIds) {
    if (!mode.isMultiPane) return false;
    var pruned = false;
    for (var i = 0; i < paneSlots.length; i++) {
      final tid = paneSlots[i];
      if (tid != null && !liveIds.contains(tid)) {
        paneSlots[i] = null;
        pruned = true;
      }
    }
    if (maximizedPaneIndex != null &&
        (maximizedPaneIndex! >= paneSlots.length ||
            paneSlots[maximizedPaneIndex!] == null)) {
      maximizedPaneIndex = null;
      pruned = true;
    }
    return pruned;
  }

  /// Transitions between single-pane and multi-pane modes, auto-filling open
  /// slots with highest-priority threads (waiting -> running -> recent).
  ({
    bool changed,
    bool syncPins,
    bool clearPins,
    String? selectThreadId,
    bool clearSearch,
    bool closeTabDropdown,
    bool closeInspector,
    bool collapseSidebarIfFoldable,
  }) applyLayoutMode(
    MultiPaneLayoutMode nextMode,
    SessionController controller,
  ) {
    if (nextMode == mode && maximizedPaneIndex == null) {
      return (
        changed: false,
        syncPins: false,
        clearPins: false,
        selectThreadId: null,
        clearSearch: false,
        closeTabDropdown: false,
        closeInspector: false,
        collapseSidebarIfFoldable: false,
      );
    }
    final currentFocusedTid = focusedThreadId ?? controller.selectedThreadId;

    if (nextMode == MultiPaneLayoutMode.single) {
      final hadOverlay = overlaySidebarOpen;
      mode = MultiPaneLayoutMode.single;
      paneSlots = <String?>[currentFocusedTid];
      focusedPaneIndex = 0;
      maximizedPaneIndex = null;
      replyExpanded = false;
      overlaySidebarOpen = false;
      return (
        changed: true,
        syncPins: false,
        clearPins: true,
        selectThreadId: currentFocusedTid,
        clearSearch: hadOverlay,
        closeTabDropdown: true,
        closeInspector: false,
        collapseSidebarIfFoldable: false,
      );
    }

    final existing = <String>[];
    if (mode.isMultiPane) {
      for (final tid in paneSlots) {
        if (tid != null && tid.isNotEmpty && !existing.contains(tid)) {
          existing.add(tid);
        }
      }
    } else if (currentFocusedTid != null && currentFocusedTid.isNotEmpty) {
      existing.add(currentFocusedTid);
    }

    final fillPool = prioritizedAutoFillThreadIds(controller, existing.toSet());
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

    var nextFocused = focusedPaneIndex.clamp(0, nextMode.slotCount - 1);
    if (nextSlots[nextFocused] == null && nextSlots.first != null) {
      nextFocused = 0;
    }

    final hadOverlay = overlaySidebarOpen;
    mode = nextMode;
    paneSlots = nextSlots;
    focusedPaneIndex = nextFocused;
    maximizedPaneIndex = null;
    replyExpanded = false;
    overlaySidebarOpen = false;
    return (
      changed: true,
      syncPins: true,
      clearPins: false,
      selectThreadId: nextSlots[nextFocused],
      clearSearch: hadOverlay,
      closeTabDropdown: true,
      closeInspector: true,
      collapseSidebarIfFoldable: true,
    );
  }

  ({bool changed, String? selectThreadId}) focusPane(int index) {
    if (index < 0 || index >= paneSlots.length) {
      return (changed: false, selectThreadId: null);
    }
    final tid = paneSlots[index];
    final changed = focusedPaneIndex != index;
    focusedPaneIndex = index;
    return (changed: changed, selectThreadId: tid);
  }

  ({bool changed, String? selectThreadId}) toggleMaximizePane(int index) {
    if (!mode.isMultiPane || index < 0 || index >= paneSlots.length) {
      return (changed: false, selectThreadId: null);
    }
    if (maximizedPaneIndex == index) {
      maximizedPaneIndex = null;
      replyExpanded = false;
      return (changed: true, selectThreadId: null);
    }
    final tid = paneSlots[index];
    focusedPaneIndex = index;
    maximizedPaneIndex = index;
    replyExpanded = false;
    overlaySidebarOpen = false;
    return (changed: true, selectThreadId: tid);
  }

  ({
    bool changed,
    bool syncPins,
    bool clearPins,
    String? selectThreadId,
  }) closePane(
    int index, {
    required String? fallbackSelectedThreadId,
  }) {
    if (!mode.isMultiPane || index < 0 || index >= paneSlots.length) {
      return (
        changed: false,
        syncPins: false,
        clearPins: false,
        selectThreadId: null,
      );
    }
    final remaining = List<String?>.of(paneSlots)..removeAt(index);
    final nextMode = mode.shrunkModeAfterClose;
    if (nextMode == MultiPaneLayoutMode.single) {
      final keepTid =
          remaining.whereType<String>().firstOrNull ?? fallbackSelectedThreadId;
      mode = MultiPaneLayoutMode.single;
      paneSlots = <String?>[keepTid];
      focusedPaneIndex = 0;
      maximizedPaneIndex = null;
      replyExpanded = false;
      return (
        changed: true,
        syncPins: false,
        clearPins: true,
        selectThreadId: keepTid,
      );
    }

    while (remaining.length < nextMode.slotCount) {
      remaining.add(null);
    }
    if (remaining.length > nextMode.slotCount) {
      remaining.removeRange(nextMode.slotCount, remaining.length);
    }
    var nextFocused = focusedPaneIndex;
    if (index < nextFocused) {
      nextFocused -= 1;
    }
    nextFocused = nextFocused.clamp(0, nextMode.slotCount - 1);
    if (remaining[nextFocused] == null) {
      final firstFilled = remaining.indexWhere((t) => t != null);
      if (firstFilled >= 0) nextFocused = firstFilled;
    }
    mode = nextMode;
    paneSlots = remaining;
    focusedPaneIndex = nextFocused;
    maximizedPaneIndex = null;
    replyExpanded = false;
    return (
      changed: true,
      syncPins: true,
      clearPins: false,
      selectThreadId: remaining[nextFocused],
    );
  }

  void swapPaneThread(int paneIndex, String nextTid) {
    final prevInTarget = paneSlots[paneIndex];
    final existingIdx = paneSlots.indexOf(nextTid);
    if (existingIdx >= 0 && existingIdx != paneIndex) {
      paneSlots[existingIdx] = prevInTarget;
    }
    paneSlots[paneIndex] = nextTid;
    focusedPaneIndex = paneIndex;
  }

  ({
    bool changed,
    bool syncPins,
    String? selectThreadId,
    bool closeInspectorAndDropdown,
    bool collapseSidebarIfFoldable,
  }) addThreadToSplitPane(
    String threadId, {
    required String? currentSelectedThreadId,
  }) {
    if (mode.isMultiPane) {
      final existingIdx = paneSlots.indexOf(threadId);
      if (existingIdx >= 0) {
        focusedPaneIndex = existingIdx;
        maximizedPaneIndex = null;
        overlaySidebarOpen = false;
        return (
          changed: true,
          syncPins: false,
          selectThreadId: threadId,
          closeInspectorAndDropdown: true,
          collapseSidebarIfFoldable: false,
        );
      }
      final emptyIdx = paneSlots.indexOf(null);
      if (emptyIdx >= 0) {
        paneSlots[emptyIdx] = threadId;
        focusedPaneIndex = emptyIdx;
        maximizedPaneIndex = null;
        overlaySidebarOpen = false;
        return (
          changed: true,
          syncPins: true,
          selectThreadId: threadId,
          closeInspectorAndDropdown: true,
          collapseSidebarIfFoldable: false,
        );
      }
      if (mode != MultiPaneLayoutMode.grid4) {
        final nextMode = mode.nextExpandedMode;
        final nextSlots = List<String?>.of(paneSlots);
        while (nextSlots.length < nextMode.slotCount) {
          nextSlots.add(null);
        }
        final targetIdx = nextSlots.length - 1;
        nextSlots[targetIdx] = threadId;
        mode = nextMode;
        paneSlots = nextSlots;
        focusedPaneIndex = targetIdx;
        maximizedPaneIndex = null;
        replyExpanded = false;
        overlaySidebarOpen = false;
        return (
          changed: true,
          syncPins: true,
          selectThreadId: threadId,
          closeInspectorAndDropdown: true,
          collapseSidebarIfFoldable: true,
        );
      }
      // Already in full 2x2 grid: replace focused slot.
      paneSlots[focusedPaneIndex] = threadId;
      maximizedPaneIndex = null;
      overlaySidebarOpen = false;
      return (
        changed: true,
        syncPins: true,
        selectThreadId: threadId,
        closeInspectorAndDropdown: true,
        collapseSidebarIfFoldable: false,
      );
    }

    if (currentSelectedThreadId == null ||
        currentSelectedThreadId == threadId) {
      return (
        changed: false,
        syncPins: false,
        selectThreadId: threadId,
        closeInspectorAndDropdown: false,
        collapseSidebarIfFoldable: false,
      );
    }
    mode = MultiPaneLayoutMode.split2;
    paneSlots = <String?>[currentSelectedThreadId, threadId];
    focusedPaneIndex = 1;
    maximizedPaneIndex = null;
    replyExpanded = false;
    overlaySidebarOpen = false;
    return (
      changed: true,
      syncPins: true,
      selectThreadId: threadId,
      closeInspectorAndDropdown: true,
      collapseSidebarIfFoldable: true,
    );
  }

  /// Selects a thread from the sidebar while multi-pane is active.
  ({
    bool focusExisting,
    int? existingIndex,
    bool dismissOverlayOrMaximize,
    bool syncPins,
  }) selectThreadFromList(String threadId) {
    final existingIdx = paneSlots.indexOf(threadId);
    if (existingIdx >= 0) {
      final hadOverlayOrMax =
          maximizedPaneIndex != null || overlaySidebarOpen;
      maximizedPaneIndex = null;
      overlaySidebarOpen = false;
      return (
        focusExisting: true,
        existingIndex: existingIdx,
        dismissOverlayOrMaximize: hadOverlayOrMax,
        syncPins: false,
      );
    }
    maximizedPaneIndex = null;
    overlaySidebarOpen = false;
    if (focusedPaneIndex >= 0 && focusedPaneIndex < paneSlots.length) {
      paneSlots[focusedPaneIndex] = threadId;
    }
    return (
      focusExisting: false,
      existingIndex: null,
      dismissOverlayOrMaximize: true,
      syncPins: true,
    );
  }

  void prepareForInspector(String threadId) {
    final idx = paneSlots.indexOf(threadId);
    if (idx >= 0) {
      focusedPaneIndex = idx;
    }
    replyExpanded = false;
    maximizedPaneIndex = null;
  }
}
