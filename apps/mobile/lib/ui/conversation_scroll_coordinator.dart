import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:kiteon_client/kiteon_client.dart';

import '../state/session_controller.dart';
import 'conversation_turn_model.dart';

/// Coordinates reversed-list scrolling, bottom pinning, anti-jump growth anchor
/// compensation, auto-load-older history throttling, and entry-index jumps for
/// [ConversationPane].
class ConversationScrollCoordinator {
  ConversationScrollCoordinator({
    required this.isMounted,
    required this.notifyStateChanged,
    required this.disableAnimations,
    required this.getController,
    required this.getEffectiveThreadId,
    required this.getEffectiveThread,
    required this.getEffectiveTimeline,
    required this.getFollowStreamingOutput,
    required this.getViewportKey,
    required this.getEntryKey,
    required this.getEntryKeys,
    required this.getEntryKeyId,
    required this.isSearchStillValid,
  }) {
    scrollController.addListener(_onScroll);
  }

  final bool Function() isMounted;
  final VoidCallback notifyStateChanged;
  final bool Function() disableAnimations;
  final SessionController Function() getController;
  final String? Function() getEffectiveThreadId;
  final ThreadSummary? Function() getEffectiveThread;
  final ThreadTimelineState? Function() getEffectiveTimeline;
  final bool Function() getFollowStreamingOutput;
  final GlobalKey Function() getViewportKey;
  final GlobalKey? Function(String keyId) getEntryKey;
  final Iterable<GlobalKey> Function() getEntryKeys;
  final String Function(TimelineEntry entry, int index) getEntryKeyId;
  final bool Function(int expectedMatchPos) isSearchStillValid;

  final ScrollController scrollController = ScrollController();

  bool _pinnedToBottom = true;
  bool get pinnedToBottom => _pinnedToBottom;

  bool _animatingToBottom = false;
  int _bottomAnimationGeneration = 0;
  bool _bottomAlignScheduled = false;
  bool _bottomAlignPending = false;
  bool _explicitBottomAlign = false;
  int _bottomAlignSettlePasses = 0;
  bool _pinnedSyncScheduled = false;
  bool _userScrollActive = false;
  Timer? _layoutSettleTimer;
  Timer? _searchRefineTimer;
  double? _lastObservedMaxScrollExtent;
  bool _unfollowedGrowthActive = false;
  Timer? _unfollowedGrowthTimer;
  GlobalKey? _unfollowedAnchorKey;
  double? _unfollowedAnchorTopDy;
  double _pendingUnfollowedFallbackDelta = 0.0;
  bool _unfollowedCompScheduled = false;

  int _trackedSeq = 0;
  int _trackedEarliestSeq = 0;
  int _trackedResetGeneration = 0;
  bool _trackedHadEntries = false;
  bool _latchedFullViewport = false;
  bool get latchedFullViewport => _latchedFullViewport;
  bool _suppressFallbackExtentGrowth = false;
  int _programmaticScrollDepth = 0;
  int lastListItemCount = 0;
  int lastOlderHeaderCount = 0;

  String? _lastAutoOlderLoadThreadId;
  String? _lastAutoOlderLoadCursor;
  DateTime? _lastAutoOlderLoadAt;
  String? _failedAutoOlderLoadThreadId;
  String? _failedAutoOlderLoadCursor;

  bool get hasScrollableOverflow =>
      scrollController.hasClients &&
      scrollController.position.maxScrollExtent > 0.5;

  void initFromTimeline(ThreadTimelineState? activeTl) {
    _trackedSeq = activeTl?.lastSeq ?? 0;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
    captureInitialExtentBaseline();
  }

  void syncTrackedTimeline(ThreadTimelineState? activeTl, int nextSeq) {
    _trackedSeq = nextSeq;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
  }

  void resetForThread(ThreadTimelineState? activeTl, int seq) {
    _trackedSeq = seq;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
    _latchedFullViewport = false;
    _suppressFallbackExtentGrowth = false;
    _lastAutoOlderLoadThreadId = null;
    _lastAutoOlderLoadCursor = null;
    _lastAutoOlderLoadAt = null;
    _failedAutoOlderLoadThreadId = null;
    _failedAutoOlderLoadCursor = null;
    _searchRefineTimer?.cancel();
    _pinnedToBottom = true;
    _bottomAnimationGeneration++;
    _animatingToBottom = false;
    _explicitBottomAlign = false;
    _bottomAlignPending = false;
    _bottomAlignSettlePasses = 0;
    _userScrollActive = false;
    _layoutSettleTimer?.cancel();
    _unfollowedGrowthTimer?.cancel();
    _unfollowedGrowthActive = false;
    _unfollowedAnchorKey = null;
    _unfollowedAnchorTopDy = null;
    _pendingUnfollowedFallbackDelta = 0.0;
    _lastObservedMaxScrollExtent = null;
    captureInitialExtentBaseline();
  }

  void dispose() {
    _searchRefineTimer?.cancel();
    _layoutSettleTimer?.cancel();
    _unfollowedGrowthTimer?.cancel();
    _bottomAnimationGeneration++;
    scrollController.removeListener(_onScroll);
    scrollController.dispose();
  }

  void cancelSearchRefine() {
    _searchRefineTimer?.cancel();
  }

  void clearFailedAutoOlderLoad() {
    _failedAutoOlderLoadThreadId = null;
    _failedAutoOlderLoadCursor = null;
  }

  void markPinnedToBottom() {
    _pinnedToBottom = true;
  }

  void handleFollowStreamingChanged({required bool nextFollow}) {
    if (nextFollow && _pinnedToBottom) {
      scheduleBottomAlign();
    } else if (!nextFollow) {
      _bottomAlignSettlePasses = 0;
      schedulePinnedSync();
    }
  }

  void captureInitialExtentBaseline() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!isMounted() || !scrollController.hasClients) return;
      _lastObservedMaxScrollExtent ??=
          scrollController.position.maxScrollExtent;
    });
  }

  ({GlobalKey key, double topDy})? _captureVisibleAnchor() {
    // Pick the currently-mounted entry intersecting the visible list viewport
    // closest to the bottom (largest topDy) so off-screen cacheExtent items
    // below the fold are never anchored.
    double? vpTop;
    double? vpBottom;
    final vpRo = getViewportKey().currentContext?.findRenderObject();
    if (vpRo is RenderBox && vpRo.attached && vpRo.hasSize) {
      vpTop = vpRo.localToGlobal(Offset.zero).dy;
      vpBottom = vpTop + vpRo.size.height;
    }

    GlobalKey? bestKey;
    double bestTopDy = double.negativeInfinity;
    for (final key in getEntryKeys()) {
      final ro = key.currentContext?.findRenderObject();
      if (ro is RenderBox && ro.attached && ro.hasSize) {
        final topDy = ro.localToGlobal(Offset.zero).dy;
        final bottomDy = topDy + ro.size.height;
        if (vpTop != null &&
            vpBottom != null &&
            (bottomDy <= vpTop || topDy >= vpBottom)) {
          continue;
        }
        if (topDy > bestTopDy) {
          bestTopDy = topDy;
          bestKey = key;
        }
      }
    }
    if (bestKey == null) return null;
    return (key: bestKey, topDy: bestTopDy);
  }

  void _withProgrammaticJump(VoidCallback action) {
    _programmaticScrollDepth += 1;
    try {
      action();
    } finally {
      _programmaticScrollDepth = math.max(0, _programmaticScrollDepth - 1);
    }
  }

  Future<void> _runProgrammaticScrollFuture(Future<void> future) {
    _programmaticScrollDepth += 1;
    return future.whenComplete(() {
      _programmaticScrollDepth = math.max(0, _programmaticScrollDepth - 1);
    });
  }

  void clearUnfollowedGrowthTracking() {
    _unfollowedGrowthActive = false;
    _unfollowedGrowthTimer?.cancel();
    _unfollowedAnchorKey = null;
    _unfollowedAnchorTopDy = null;
    _pendingUnfollowedFallbackDelta = 0.0;
  }

  void handleTimelineUpdate(ThreadTimelineState? tl) {
    final seq = tl?.lastSeq ?? 0;
    final earliestSeq = tl?.earliestLoadedSeq ?? 0;
    final resetGen = tl?.resetGeneration ?? 0;
    final hasEntriesNow = (tl?.entryCount ?? 0) > 0;
    if (resetGen != _trackedResetGeneration) {
      _trackedResetGeneration = resetGen;
      _trackedSeq = seq;
      _trackedEarliestSeq = earliestSeq;
      _trackedHadEntries = hasEntriesNow;
      _suppressFallbackExtentGrowth = false;
      clearUnfollowedGrowthTracking();
      _lastObservedMaxScrollExtent = null;
      schedulePinnedSync();
      _scheduleLayoutSettle();
      return;
    }
    if (earliestSeq > 0 &&
        _trackedEarliestSeq > 0 &&
        earliestSeq < _trackedEarliestSeq) {
      _trackedEarliestSeq = earliestSeq;
      _suppressFallbackExtentGrowth = true;
      _pendingUnfollowedFallbackDelta = 0.0;
      _lastObservedMaxScrollExtent = null;
      // Clear only after the next layout + post-frame compensation pass drains
      // (a single post-frame callback would fire FIFO before ScrollMetricsNotification).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _suppressFallbackExtentGrowth = false;
          if (isMounted() && scrollController.hasClients) {
            _lastObservedMaxScrollExtent =
                scrollController.position.maxScrollExtent;
          }
        });
      });
    } else if (_trackedEarliestSeq == 0 && earliestSeq > 0) {
      _trackedEarliestSeq = earliestSeq;
    }
    if (seq > _trackedSeq) {
      final wasInitialEmptyLoad = !_trackedHadEntries;
      _trackedSeq = seq;
      _trackedHadEntries = hasEntriesNow;
      if (wasInitialEmptyLoad) {
        clearUnfollowedGrowthTracking();
        _lastObservedMaxScrollExtent = null;
        schedulePinnedSync();
      } else if (!_userScrollActive &&
          _pinnedToBottom &&
          getFollowStreamingOutput()) {
        clearUnfollowedGrowthTracking();
        if (!_animatingToBottom &&
            scrollController.hasClients &&
            scrollController.position.pixels > 0.5) {
          scheduleBottomAlign();
        }
      } else if (!_explicitBottomAlign && !_animatingToBottom) {
        // Keep the reader's viewport stationary on new bottom-edge streaming
        // growth when auto-follow is disabled or the user scrolled up.
        if (scrollController.hasClients &&
            _lastObservedMaxScrollExtent == null) {
          _lastObservedMaxScrollExtent =
              scrollController.position.maxScrollExtent;
        }
        final existingAnchorRo =
            _unfollowedAnchorKey?.currentContext?.findRenderObject();
        if (existingAnchorRo is! RenderBox ||
            !existingAnchorRo.attached ||
            !existingAnchorRo.hasSize) {
          final snap = _captureVisibleAnchor();
          _unfollowedAnchorKey = snap?.key;
          _unfollowedAnchorTopDy = snap?.topDy;
        }
        _unfollowedGrowthActive = true;
        _unfollowedGrowthTimer?.cancel();
        _unfollowedGrowthTimer = Timer(const Duration(milliseconds: 450), () {
          _unfollowedGrowthActive = false;
          _unfollowedAnchorKey = null;
          _unfollowedAnchorTopDy = null;
          _pendingUnfollowedFallbackDelta = 0.0;
        });
        _scheduleUnfollowedGrowthCompensation(0.0);
        schedulePinnedSync();
      }
      _scheduleLayoutSettle();
    } else if (_trackedHadEntries != hasEntriesNow) {
      _trackedHadEntries = hasEntriesNow;
    }
  }

  bool _isMetricsAtBottom(ScrollMetrics m) => m.pixels <= 80.0;

  void _onScroll() {
    if (!scrollController.hasClients) return;
    final pos = scrollController.position;
    final atBottom = _isMetricsAtBottom(pos);
    // A programmatic animation may legitimately pass through an away-from-bottom
    // offset. Direct user scroll notifications cancel that guard explicitly.
    if (!atBottom && (_animatingToBottom || _explicitBottomAlign)) return;
    _setPinnedToBottom(atBottom);
    if (pos.maxScrollExtent <= 0 || pos.pixels < pos.maxScrollExtent - 180.0) {
      _failedAutoOlderLoadThreadId = null;
      _failedAutoOlderLoadCursor = null;
    }
    final ctrl = getController();
    if (_programmaticScrollDepth > 0 || !ctrl.isConnected) return;
    final tid = getEffectiveThreadId();
    final tl = getEffectiveTimeline();
    final nearTopTrigger = pos.maxScrollExtent > 80.0
        ? (!atBottom && pos.pixels >= pos.maxScrollExtent - 160.0)
        : (pos.maxScrollExtent > 0 &&
            pos.pixels > 0.5 &&
            pos.pixels >= pos.maxScrollExtent - 8.0);
    if (tid != null &&
        tl != null &&
        ctrl.supportsHistoryPaginationFor(getEffectiveThread()) &&
        !tl.isCachedPreview &&
        tl.hasOlderHistory &&
        nearTopTrigger &&
        !ctrl.isLoadingOlderHistory(tid)) {
      final now = DateTime.now();
      final cursor = tl.olderHistoryCursor ?? '';
      final failedSame = _failedAutoOlderLoadThreadId == tid &&
          _failedAutoOlderLoadCursor == cursor;
      final sameAttempt = _lastAutoOlderLoadThreadId == tid &&
          _lastAutoOlderLoadCursor == cursor &&
          _lastAutoOlderLoadAt != null &&
          now.difference(_lastAutoOlderLoadAt!) < const Duration(seconds: 3);
      if (!failedSame && !sameAttempt) {
        unawaited(
          ctrl.loadOlderHistory(tid).then((loaded) {
            if (!isMounted()) return;
            _lastAutoOlderLoadThreadId = tid;
            _lastAutoOlderLoadCursor = cursor;
            _lastAutoOlderLoadAt = DateTime.now();
            if (!loaded &&
                getEffectiveTimeline()?.olderHistoryCursor == cursor) {
              _failedAutoOlderLoadThreadId = tid;
              _failedAutoOlderLoadCursor = cursor;
            }
          }),
        );
      }
    }
  }

  void _setPinnedToBottom(bool pinned) {
    if (!isMounted() || pinned == _pinnedToBottom) return;
    _pinnedToBottom = pinned;
    notifyStateChanged();
  }

  void schedulePinnedSync() {
    if (_pinnedSyncScheduled) return;
    _pinnedSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pinnedSyncScheduled = false;
      if (!isMounted() || !scrollController.hasClients) return;
      final pos = scrollController.position;
      final atBottom = _isMetricsAtBottom(pos);
      if (atBottom || (!_animatingToBottom && !_explicitBottomAlign)) {
        _setPinnedToBottom(atBottom);
      }
    });
  }

  void _handleDirectUserScroll(ScrollMetrics metrics) {
    // User intent always wins over an in-flight programmatic animation or a
    // queued initial/streaming alignment.
    _bottomAnimationGeneration++;
    _animatingToBottom = false;
    _explicitBottomAlign = false;
    _bottomAlignPending = false;
    _bottomAlignSettlePasses = 0;
    _layoutSettleTimer?.cancel();
    clearUnfollowedGrowthTracking();
    _lastObservedMaxScrollExtent = metrics.maxScrollExtent;
    _setPinnedToBottom(_isMetricsAtBottom(metrics));
  }

  void _finishDirectUserScroll(ScrollMetrics metrics) {
    if (!_userScrollActive) return;
    _userScrollActive = false;
    _lastObservedMaxScrollExtent = metrics.maxScrollExtent;
    schedulePinnedSync();
    if (_isMetricsAtBottom(metrics) && getFollowStreamingOutput()) {
      clearUnfollowedGrowthTracking();
      if (metrics.pixels > 0.5) {
        scheduleBottomAlign();
      }
    }
  }

  bool handleScrollMetricsNotification(ScrollMetricsNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final m = notification.metrics;
    final prevMax = _lastObservedMaxScrollExtent;
    final curMax = m.maxScrollExtent;
    if (!_latchedFullViewport && curMax > 0.5) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isMounted() && !_latchedFullViewport) {
          _latchedFullViewport = true;
          notifyStateChanged();
        }
      });
    }
    _lastObservedMaxScrollExtent = curMax;
    final delta = prevMax != null ? (curMax - prevMax) : 0.0;

    if (_userScrollActive) {
      schedulePinnedSync();
    } else if (_animatingToBottom) {
      // Let smooth animateTo(0.0) finish; its completion callback aligns any
      // residual growth.
      return false;
    } else if (_unfollowedGrowthActive &&
        !_explicitBottomAlign &&
        delta > 0.5 &&
        (!getFollowStreamingOutput() || !_pinnedToBottom)) {
      // Compensate bottom-edge streaming growth so the visible lines stay
      // stationary and the jump orb appears.
      _scheduleUnfollowedGrowthCompensation(
          _suppressFallbackExtentGrowth ? 0.0 : delta);
    } else if (_bottomAlignPending ||
        (_pinnedToBottom && getFollowStreamingOutput())) {
      if (m.pixels > 0.5) {
        scheduleBottomAlign();
      } else {
        schedulePinnedSync();
      }
    } else {
      // Includes disabled-follow growth and content shrink: derive orb
      // visibility from actual post-layout metrics.
      schedulePinnedSync();
    }
    return false;
  }

  bool handleScrollNotification(ScrollNotification notification) {
    // Ignore nested horizontal code blocks or inline diff scrollers.
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final m = notification.metrics;
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _userScrollActive = true;
      _handleDirectUserScroll(m);
    } else if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      _userScrollActive = true;
      _handleDirectUserScroll(m);
    } else if (notification is ScrollEndNotification) {
      _finishDirectUserScroll(m);
    } else if (notification is UserScrollNotification) {
      if (notification.direction != ScrollDirection.idle) {
        _userScrollActive = true;
        _handleDirectUserScroll(m);
      } else {
        // Programmatic animateTo also emits idle on completion; only close an
        // actually active user scroll here.
        _finishDirectUserScroll(m);
      }
    }
    return false;
  }

  void _scheduleUnfollowedGrowthCompensation(double fallbackDelta) {
    if (fallbackDelta > 0.5) {
      _pendingUnfollowedFallbackDelta += fallbackDelta;
    }
    if (_unfollowedCompScheduled) return;
    _unfollowedCompScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _unfollowedCompScheduled = false;
      final fallbackShift = _pendingUnfollowedFallbackDelta;
      _pendingUnfollowedFallbackDelta = 0.0;
      if (!isMounted() ||
          !scrollController.hasClients ||
          _userScrollActive ||
          _explicitBottomAlign ||
          _animatingToBottom ||
          !_unfollowedGrowthActive) {
        return;
      }
      if (getFollowStreamingOutput() && _pinnedToBottom) return;

      final pos = scrollController.position;
      final prevMax = _lastObservedMaxScrollExtent;
      final extentDelta =
          prevMax != null ? (pos.maxScrollExtent - prevMax) : 0.0;

      double shift = 0.0;
      final anchorKey = _unfollowedAnchorKey;
      final expectedTopDy = _unfollowedAnchorTopDy;
      final ro = anchorKey?.currentContext?.findRenderObject();
      if (ro is RenderBox &&
          ro.attached &&
          ro.hasSize &&
          expectedTopDy != null) {
        // Exact pixel shift of the anchored visible item's top edge — immune
        // to lazy ListView.builder maxScrollExtent estimation swings.
        final curTopDy = ro.localToGlobal(Offset.zero).dy;
        shift = expectedTopDy - curTopDy;
      } else if (!_suppressFallbackExtentGrowth) {
        // Anchor was pushed off-screen above the viewport by a single-frame
        // chunk larger than viewport height; fall back to measured extent growth.
        final fallback = math.max(fallbackShift, extentDelta);
        if (fallback > 0.5) {
          shift = fallback;
        }
      }

      if (shift > 0.5) {
        final target = (pos.pixels + shift).clamp(0.0, pos.maxScrollExtent);
        if ((target - pos.pixels).abs() > 0.5) {
          _withProgrammaticJump(() => scrollController.jumpTo(target));
        }
      }
      _lastObservedMaxScrollExtent = scrollController.position.maxScrollExtent;
      _setPinnedToBottom(_isMetricsAtBottom(scrollController.position));
    });
  }

  void _scheduleLayoutSettle() {
    if (_explicitBottomAlign) {
      _scheduleExplicitBottomSettle();
      return;
    }
    _layoutSettleTimer?.cancel();
    _layoutSettleTimer = Timer(const Duration(milliseconds: 350), () {
      if (!isMounted() || _userScrollActive) return;
      if (_bottomAlignPending ||
          (_pinnedToBottom && getFollowStreamingOutput())) {
        if (scrollController.hasClients &&
            scrollController.position.pixels > 0.5) {
          scheduleBottomAlign(settlePasses: 1);
        }
      } else {
        schedulePinnedSync();
      }
    });
  }

  void _scheduleExplicitBottomSettle() {
    _layoutSettleTimer?.cancel();
    _layoutSettleTimer = Timer(const Duration(milliseconds: 350), () {
      if (!isMounted() || _userScrollActive) return;
      _explicitBottomAlign = false;
      scheduleBottomAlign(force: true, settlePasses: 1);
    });
  }

  void scheduleBottomAlign({bool force = false, int settlePasses = 0}) {
    if (_userScrollActive) return;
    if (force) {
      _bottomAlignPending = true;
    }
    _bottomAlignSettlePasses = math.max(_bottomAlignSettlePasses, settlePasses);
    if (!_bottomAlignPending &&
        (!_pinnedToBottom || !getFollowStreamingOutput())) {
      return;
    }
    if (_bottomAlignScheduled) return;
    _bottomAlignScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomAlignScheduled = false;
      if (!isMounted() || !scrollController.hasClients || _userScrollActive) {
        return;
      }
      if (!_bottomAlignPending &&
          (!_pinnedToBottom || !getFollowStreamingOutput())) {
        return;
      }

      // With reverse: true, offset 0.0 is the exact bottom edge.
      scrollToBottom(animate: false);
      if (_bottomAlignSettlePasses > 0) {
        _bottomAlignSettlePasses--;
        scheduleBottomAlign();
      } else if (_bottomAlignPending && !_explicitBottomAlign) {
        _bottomAlignPending = false;
      }
    });
  }

  void scrollToBottom({bool animate = true}) {
    if (!scrollController.hasClients) return;
    clearUnfollowedGrowthTracking();
    const target = 0.0;
    if (animate && !disableAnimations()) {
      final generation = ++_bottomAnimationGeneration;
      _explicitBottomAlign = true;
      _bottomAlignPending = true;
      _animatingToBottom = true;
      unawaited(
        scrollController
            .animateTo(
              target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .catchError((Object _) {})
            .whenComplete(() {
          if (!isMounted() || generation != _bottomAnimationGeneration) return;
          _animatingToBottom = false;
          _explicitBottomAlign = false;
          _bottomAlignPending = false;
          _layoutSettleTimer?.cancel();
          if (scrollController.hasClients) {
            if (scrollController.position.pixels > 0.5) {
              scrollController.jumpTo(target);
            }
            _lastObservedMaxScrollExtent =
                scrollController.position.maxScrollExtent;
          }
          _setPinnedToBottom(true);
        }),
      );
    } else {
      _bottomAnimationGeneration++;
      _animatingToBottom = false;
      if (scrollController.position.pixels != target) {
        scrollController.jumpTo(target);
      }
      _lastObservedMaxScrollExtent = scrollController.position.maxScrollExtent;
      _setPinnedToBottom(true);
      if (_explicitBottomAlign) _scheduleExplicitBottomSettle();
    }
  }

  double? _estimateTargetOffsetForEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
  ) {
    if (!scrollController.hasClients) return null;
    final totalItems = lastListItemCount > 0
        ? lastListItemCount
        : (lastOlderHeaderCount + displayItems.length);
    if (totalItems <= 1) return null;
    final displayIdx = displayItemIndexForEntry(displayItems, entryIdx);
    // Reversed list: rawIdx 0 (LoadOlderHistoryRow when shown) is at
    // revIdx = totalItems - 1 (maxScrollExtent); newest item is at revIdx = 0.
    final double frac;
    if (displayIdx >= 0) {
      final rawIdx = lastOlderHeaderCount + displayIdx;
      final revIdx = (totalItems - 1 - rawIdx).clamp(0, totalItems - 1);
      frac = revIdx / (totalItems - 1);
    } else if (entries.length > 1) {
      frac = (entries.length - 1 - entryIdx) / (entries.length - 1);
    } else {
      frac = 0.0;
    }
    final maxExtent = scrollController.position.maxScrollExtent;
    return (maxExtent * frac).clamp(0.0, maxExtent);
  }

  void jumpToEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    clearUnfollowedGrowthTracking();
    final keyId = getEntryKeyId(entries[entryIdx], entryIdx);
    final reduceMotion = disableAnimations();
    final ctx = getEntryKey(keyId)?.currentContext;
    if (ctx != null) {
      unawaited(
        _runProgrammaticScrollFuture(
          Scrollable.ensureVisible(
            ctx,
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 220),
            alignment: 0.92,
          ),
        ),
      );
      return;
    }
    final target =
        _estimateTargetOffsetForEntry(entries, displayItems, entryIdx);
    if (target == null) return;
    _refineEntryIntoView(
      entries: entries,
      displayItems: displayItems,
      entryIdx: entryIdx,
      keyId: keyId,
      reduceMotion: reduceMotion,
      initialTarget: target,
      isStillValid: isMounted,
      onFound: () {
        final mountedCtx = getEntryKey(keyId)?.currentContext;
        if (mountedCtx != null) {
          unawaited(
            _runProgrammaticScrollFuture(
              Scrollable.ensureVisible(
                mountedCtx,
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 160),
                alignment: 0.92,
              ),
            ),
          );
        }
      },
    );
  }

  void scrollToSearchEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
    int expectedMatchPos,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    _searchRefineTimer?.cancel();
    final keyId = getEntryKeyId(entries[entryIdx], entryIdx);
    // Defer until after the current setState frame has mounted any newly
    // auto-revealed collapsed turn / tool group / reasoning body.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!isSearchStillValid(expectedMatchPos)) {
        return;
      }
      clearUnfollowedGrowthTracking();
      _bottomAnimationGeneration++;
      _animatingToBottom = false;
      _explicitBottomAlign = false;
      _bottomAlignPending = false;
      _bottomAlignSettlePasses = 0;
      _layoutSettleTimer?.cancel();
      final reduceMotion = disableAnimations();

      void ensureNow({required bool allowPostExpandRefine}) {
        final ctx = getEntryKey(keyId)?.currentContext;
        if (ctx != null) {
          unawaited(
            _runProgrammaticScrollFuture(
              Scrollable.ensureVisible(
                ctx,
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 220),
                alignment: 0.72,
              ),
            ),
          );
        }
        if (allowPostExpandRefine && !reduceMotion) {
          _searchRefineTimer?.cancel();
          _searchRefineTimer = Timer(const Duration(milliseconds: 320), () {
            if (!isSearchStillValid(expectedMatchPos)) {
              return;
            }
            final settledCtx = getEntryKey(keyId)?.currentContext;
            if (settledCtx != null) {
              unawaited(
                _runProgrammaticScrollFuture(
                  Scrollable.ensureVisible(
                    settledCtx,
                    duration: const Duration(milliseconds: 140),
                    alignment: 0.72,
                  ),
                ),
              );
            }
          });
        }
      }

      if (getEntryKey(keyId)?.currentContext != null) {
        ensureNow(allowPostExpandRefine: true);
        return;
      }

      final initialTarget =
          _estimateTargetOffsetForEntry(entries, displayItems, entryIdx);
      if (initialTarget != null) {
        _refineEntryIntoView(
          entries: entries,
          displayItems: displayItems,
          entryIdx: entryIdx,
          keyId: keyId,
          reduceMotion: reduceMotion,
          initialTarget: initialTarget,
          isStillValid: () => isSearchStillValid(expectedMatchPos),
          onFound: () => ensureNow(allowPostExpandRefine: true),
        );
      }
    });
  }

  void _refineEntryIntoView({
    required List<TimelineEntry> entries,
    required List<ConversationDisplayItem> displayItems,
    required int entryIdx,
    required String keyId,
    required bool reduceMotion,
    required double initialTarget,
    required bool Function() isStillValid,
    required VoidCallback onFound,
    int maxSteps = 9,
  }) {
    void step(int remainingHops) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!isStillValid()) return;
        if (getEntryKey(keyId)?.currentContext != null) {
          onFound();
          return;
        }
        if (remainingHops > 0 && scrollController.hasClients) {
          int? minMountedIdx;
          int? maxMountedIdx;
          for (var i = 0; i < entries.length; i++) {
            final k = getEntryKey(getEntryKeyId(entries[i], i));
            if (k?.currentContext != null) {
              minMountedIdx ??= i;
              maxMountedIdx = i;
            }
          }
          final pos = scrollController.position;
          final viewportStep = math.max(180.0, pos.viewportDimension * 0.75);
          double? nextTarget;
          if (minMountedIdx != null && entryIdx < minMountedIdx) {
            nextTarget =
                (pos.pixels + viewportStep).clamp(0.0, pos.maxScrollExtent);
          } else if (maxMountedIdx != null && entryIdx > maxMountedIdx) {
            nextTarget =
                (pos.pixels - viewportStep).clamp(0.0, pos.maxScrollExtent);
          } else if (minMountedIdx == null) {
            nextTarget =
                _estimateTargetOffsetForEntry(entries, displayItems, entryIdx);
          }
          if (nextTarget != null && (nextTarget - pos.pixels).abs() > 1.0) {
            _withProgrammaticJump(() => scrollController.jumpTo(nextTarget!));
            step(remainingHops - 1);
            return;
          }
        }
        onFound();
      });
    }

    if (reduceMotion) {
      _withProgrammaticJump(() => scrollController.jumpTo(initialTarget));
      step(maxSteps);
    } else {
      unawaited(
        _runProgrammaticScrollFuture(
          scrollController.animateTo(
            initialTarget,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        ).whenComplete(() => step(maxSteps)),
      );
    }
  }
}
