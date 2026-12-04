import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/send_queue_store.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'brand_logo.dart';
import 'conversation_composer.dart';
import 'conversation_search.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_widgets.dart';
import 'diff_viewer_page.dart';
import 'image_annotator_page.dart';
import 'inline_diff_preview.dart';
import 'interaction_cards.dart';
import 'motion.dart';
import 'queue_strip.dart';
import 'session_controls_sheet.dart';
import 'slash_command_menu.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';
import 'workspace_tab_dropdown.dart';

@immutable
class PickedImageData {
  const PickedImageData({
    required this.bytes,
    required this.mimeType,
    this.fileName,
  });

  final Uint8List bytes;
  final String mimeType;
  final String? fileName;
}

typedef ImagePickerCallback = Future<PickedImageData?> Function();

/// Detects image MIME type strictly from file header magic bytes (`PNG`, `JPEG`, `WebP`).
String? detectAllowedImageMime(Uint8List bytes) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return 'image/png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  return null;
}

String _sanitizeAttachmentName(String? raw, String mimeType) {
  final ext = switch (mimeType) {
    'image/jpeg' => 'jpg',
    'image/webp' => 'webp',
    _ => 'png',
  };
  if (raw == null || raw.trim().isEmpty) return 'image.$ext';
  var cleaned = raw.trim().replaceAll('\\', '/');
  final slash = cleaned.lastIndexOf('/');
  if (slash >= 0) cleaned = cleaned.substring(slash + 1);
  cleaned = cleaned.replaceAll('\x00', '').trim();
  if (cleaned.isEmpty) return 'image.$ext';
  return cleaned.length > 120 ? cleaned.substring(0, 120) : cleaned;
}

String _normLocationPath(String raw) {
  var norm = raw.trim().replaceAll('\\', '/').toLowerCase();
  while (norm.startsWith('./')) {
    norm = norm.substring(2);
  }
  return norm;
}

bool _isRootedLocationPath(String norm) =>
    norm.startsWith('/') || RegExp(r'^[a-z]:/').hasMatch(norm);

/// Returns [locations] not already represented by a file header in [diffs].
/// Suffix matching is restricted to absolute-vs-relative pairs so distinct
/// sibling files sharing a filename are never hidden.
List<String> filterLocationsNotCoveredByDiffs(
    List<String> locations, List<DiffContent> diffs) {
  if (locations.isEmpty) return const [];
  if (diffs.isEmpty) return locations;
  final diffPaths = diffs
      .map((d) => _normLocationPath(d.path))
      .where((p) => p.isNotEmpty)
      .toList(growable: false);
  if (diffPaths.isEmpty) return locations;
  return locations.where((loc) {
    final normLoc = _normLocationPath(loc);
    final locRooted = _isRootedLocationPath(normLoc);
    for (final dp in diffPaths) {
      if (normLoc == dp) return false;
      final dpRooted = _isRootedLocationPath(dp);
      if (locRooted && !dpRooted && normLoc.endsWith('/$dp')) return false;
      if (!locRooted && dpRooted && dp.endsWith('/$normLoc')) return false;
    }
    return true;
  }).toList(growable: false);
}

String _formatBytesLabel(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)}KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
}

final RegExp _markdownTableSepRe =
    RegExp(r'^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$', multiLine: true);

bool _textContainsWideBlock(String text) {
  if (text.isEmpty) return false;
  if (text.contains('```') || text.contains('~~~')) return true;
  if (text.contains('|') && _markdownTableSepRe.hasMatch(text)) return true;
  return false;
}

bool _displayItemNeedsFullWidth(ConversationDisplayItem item) {
  return switch (item) {
    SegmentDividerDisplayItem() => false,
    UserMessageDisplayItem() => false,
    TurnWorkDisplayItem(:final entries) => entries.any(
        (e) =>
            e.entry.diffs.isNotEmpty ||
            _textContainsWideBlock(e.entry.text) ||
            _textContainsWideBlock(e.entry.thought),
      ),
  };
}

/// Rich conversation pane featuring:
/// - Turn-grouped document-flow timeline (ADR 0004): collapsible turn headers,
///   borderless Markdown replies, single-line reasoning with left guide bar,
///   quiet tool rows with consecutive read/terminal grouping, 24-line inline
///   diffs + one-tap full-screen DiffViewer, and slide-in permission banner
/// - ReDoS-safe in-session search with auto-reveal and match navigation
/// - Anchored anti-jump auto-scroll with "Jump to latest" pill
/// - Interactive ACP mode & engine/model switchers
/// - Per-thread draft persistence, offline/busy send queue, image attachments &
///   on-device screenshot annotation
class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.controller,
    required this.promptController,
    required this.strings,
    required this.showBackButton,
    this.hostLabel,
    this.codeHighlightEnabled = true,
    this.followStreamingOutput = true,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.groupConsecutiveTools = true,
    this.groupFailedTools = true,
    this.autoDrainQueue = true,
    this.onToggleAutoDrain,
    this.onPickImage,
    this.onRenameThread,
    this.onDeleteThread,
    this.onCreateTabInWorkspace,
    this.onRenameWorkspace,
    this.onArchiveWorkspace,
    this.tabDropdownOpen,
    this.onTabDropdownOpenChanged,
    this.onInspectDiff,
    this.onInspectSubagent,
    this.onInspectPlan,
    this.onInPaneOverlayChanged,
    this.threadId,
    this.multiPaneCell = false,
    this.isFocusedPane = false,
    this.paneIndex,
    this.showRestoreGridButton = false,
    this.onToggleMaximize,
    this.onClosePane,
    this.onSwapThread,
    this.onEditQueuedPrompt,
    this.onInsertStarterCommand,
    this.onReuseUserPrompt,
    this.now,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final bool showBackButton;
  final String? hostLabel;
  final bool codeHighlightEnabled;
  final bool followStreamingOutput;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool groupConsecutiveTools;
  final bool groupFailedTools;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final ImagePickerCallback? onPickImage;
  final ValueChanged<ThreadSummary>? onRenameThread;
  final ValueChanged<ThreadSummary>? onDeleteThread;
  final ValueChanged<WorkspaceDescriptor>? onCreateTabInWorkspace;
  final ValueChanged<WorkspaceDescriptor>? onRenameWorkspace;
  final ValueChanged<WorkspaceDescriptor>? onArchiveWorkspace;
  final bool? tabDropdownOpen;
  final ValueChanged<bool>? onTabDropdownOpenChanged;
  final void Function(List<DiffContent> diffs, {String? initialPath})?
      onInspectDiff;
  final void Function(TimelineEntry entry)? onInspectSubagent;
  final void Function(String title, String markdown)? onInspectPlan;
  final ValueChanged<bool>? onInPaneOverlayChanged;

  /// Optional explicit thread binding for multi-pane cockpit cells (ADR 0009).
  /// When `null`, binds dynamically to [SessionController.selectedThreadId].
  final String? threadId;

  /// Renders a compact multi-pane cell header and omits the embedded composer
  /// bar (typing routes through the global bottom reply dock).
  final bool multiPaneCell;
  final bool isFocusedPane;
  final int? paneIndex;
  final bool showRestoreGridButton;
  final VoidCallback? onToggleMaximize;
  final VoidCallback? onClosePane;
  final VoidCallback? onSwapThread;
  final ValueChanged<QueuedPrompt>? onEditQueuedPrompt;
  final ValueChanged<String>? onInsertStarterCommand;
  final ValueChanged<String>? onReuseUserPrompt;
  final DateTime? now;

  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _PendingAttachment {
  const _PendingAttachment({
    required this.bytes,
    required this.mimeType,
    required this.fileName,
  });

  final Uint8List bytes;
  final String mimeType;
  final String fileName;

  PromptImageAttachment toProtocolAttachment() => PromptImageAttachment(
        mimeType: mimeType,
        data: base64Encode(bytes),
        fileName: fileName,
      );
}

class _ConversationPaneState extends State<ConversationPane> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _promptFocusNode = FocusNode();

  bool _sending = false;
  bool _queueing = false;
  bool _restoringDraft = false;
  final List<_PendingAttachment> _pendingAttachments = [];
  final Set<String> _replyingRequestIds = {};
  final Map<String, bool> _turnOpenMap = {};
  final Map<String, bool> _turnLiveCollapsedMap = {};
  final Set<String> _turnManualLiveCollapsedKeys = {};
  final Map<String, bool> _toolOpenMap = {};
  final Map<String, bool> _toolGroupOpenMap = {};
  final Map<String, bool> _reasoningOpenMap = {};
  final Set<String> _searchDismissedKeys = {};
  final Map<String, Set<String>> _dismissedTimelineQuestionsByThread = {};
  int _dismissedTimelineQuestionVersion = 0;
  Timer? _searchRefineTimer;

  static const double _orbSize = 40.0;
  static const double _orbMargin = 12.0;

  bool _searchOpen = false;
  bool _localTabDropdownOpen = false;
  bool _lastReportedInPaneOverlay = false;
  bool _useRegex = false;
  String _searchQuery = '';
  int _activeMatchPos = 0;

  bool get _tabDropdownOpen => widget.tabDropdownOpen ?? _localTabDropdownOpen;

  void _setTabDropdownOpen(bool open) {
    _localTabDropdownOpen = open;
    widget.onTabDropdownOpenChanged?.call(open);
  }

  bool _contextCardOpen = false;
  Offset? _fabDragging;
  bool _fabSnapRight = true;
  double? _fabTop;
  int? _fabPointer;
  Offset? _fabPointerDown;
  Offset? _fabDragStartPos;
  bool _fabLongPressTriggered = false;

  bool _pinnedToBottom = true;
  bool _animatingToBottom = false;
  int _bottomAnimationGeneration = 0;
  bool _bottomAlignScheduled = false;
  bool _bottomAlignPending = false;
  bool _explicitBottomAlign = false;
  int _bottomAlignSettlePasses = 0;
  bool _pinnedSyncScheduled = false;
  bool _userScrollActive = false;
  Timer? _layoutSettleTimer;
  double? _lastObservedMaxScrollExtent;
  bool _unfollowedGrowthActive = false;
  Timer? _unfollowedGrowthTimer;
  GlobalKey? _unfollowedAnchorKey;
  double? _unfollowedAnchorTopDy;
  double _pendingUnfollowedFallbackDelta = 0.0;
  bool _unfollowedCompScheduled = false;
  String? _trackedThreadId;
  String? _trackedWorkspaceId;
  int _trackedSeq = 0;
  int _trackedEarliestSeq = 0;
  int _trackedResetGeneration = 0;
  bool _trackedHadEntries = false;
  bool _latchedFullViewport = false;
  bool _suppressFallbackExtentGrowth = false;
  int _programmaticScrollDepth = 0;
  int _lastListItemCount = 0;
  int _lastOlderHeaderCount = 0;
  String? _lastAutoOlderLoadThreadId;
  String? _lastAutoOlderLoadCursor;
  DateTime? _lastAutoOlderLoadAt;
  String? _failedAutoOlderLoadThreadId;
  String? _failedAutoOlderLoadCursor;
  final GlobalKey _listViewportKey = GlobalKey();
  final Map<String, GlobalKey> _entryKeys = {};
  ThreadTimelineState? _cachedEntryKeyTimeline;
  int _cachedEntryKeyRev = -1;
  int _cachedEntryKeyLen = -1;
  Map<int, String> _cachedEntryKeyIds = const {};
  final Map<String, ({int sig, int add, int del})> _diffTotalsCache = {};

  ThreadTimelineState? _cachedSearchTimeline;
  int _cachedSearchSeq = -1;
  int _cachedSearchLen = -1;
  String _cachedSearchQuery = '';
  bool _cachedSearchUseRegex = false;
  TimelineSearchResult _cachedSearchResult =
      const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
  Set<int> _cachedMatchIndexSet = const <int>{};

  // Memoized timeline derivations to avoid redundant O(N) scans on unrelated
  // SessionController updates (e.g. background threads or host usage refreshes).
  ThreadTimelineState? _cachedDiffsTimeline;
  int _cachedDiffsSeq = -1;
  int _cachedDiffsEntryLen = -1;
  bool _cachedDiffsCachedPreview = false;
  int _cachedDiffsPermSig = -1;
  List<DiffContent> _cachedDiffsResult = const [];

  ThreadTimelineState? _cachedDisplayTimeline;
  int _cachedDisplaySeq = -1;
  int _cachedDisplayEntryLen = -1;
  bool _cachedDisplayCachedPreview = false;
  bool _cachedDisplayIsRunning = false;
  bool _cachedDisplayWaitingPerm = false;
  List<ConversationDisplayItem> _cachedDisplayItems = const [];

  ThreadTimelineState? _cachedQuestionTimeline;
  int _cachedQuestionSeq = -1;
  int _cachedQuestionEntryLen = -1;
  bool _cachedQuestionCachedPreview = false;
  int _cachedQuestionDismissedVersion = -1;
  Set<String>? _cachedQuestionDismissedKeys;
  UnansweredTimelineQuestion? _cachedQuestionResult;

  String? get _effectiveThreadId =>
      widget.threadId ?? widget.controller.selectedThreadId;

  ThreadTimelineState? get _effectiveTimeline {
    final tid = _effectiveThreadId;
    return tid != null ? widget.controller.timelineFor(tid) : null;
  }

  ThreadSummary? get _effectiveThread {
    final tid = _effectiveThreadId;
    return tid != null ? widget.controller.threadById(tid) : null;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _scrollController.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    widget.promptController.addListener(_onPromptChanged);
    _trackedThreadId = _effectiveThreadId;
    _trackedWorkspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
    final activeTl = _effectiveTimeline;
    _trackedSeq = activeTl?.lastSeq ?? 0;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
    if (!widget.multiPaneCell) {
      _restoreDraftForThread(_trackedThreadId);
    }
    _captureInitialExtentBaseline();
  }

  @override
  void didUpdateWidget(covariant ConversationPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.promptController != widget.promptController) {
      oldWidget.promptController.removeListener(_onPromptChanged);
      widget.promptController.addListener(_onPromptChanged);
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.threadId != widget.threadId) {
      if (oldWidget.controller != widget.controller) {
        oldWidget.controller.removeListener(_onControllerChanged);
        widget.controller.addListener(_onControllerChanged);
      }
      final nextThreadId = _effectiveThreadId;
      final nextWorkspaceId = widget.threadId != null
          ? _effectiveThread?.workspaceId
          : widget.controller.selectedWorkspaceId;
      final activeTl = _effectiveTimeline;
      final nextSeq = activeTl?.lastSeq ?? 0;
      if (nextThreadId != _trackedThreadId ||
          nextWorkspaceId != _trackedWorkspaceId) {
        _trackedWorkspaceId = nextWorkspaceId;
        _resetThreadViewState(nextThreadId, nextSeq);
      } else {
        _trackedSeq = nextSeq;
        _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
        _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
        _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
      }
    }
    if (oldWidget.multiPaneCell && !widget.multiPaneCell) {
      _restoreDraftForThread(_effectiveThreadId);
    }
    if (!oldWidget.followStreamingOutput &&
        widget.followStreamingOutput &&
        _pinnedToBottom) {
      _scheduleBottomAlign();
    } else if (oldWidget.followStreamingOutput &&
        !widget.followStreamingOutput) {
      _bottomAlignSettlePasses = 0;
      _schedulePinnedSync();
    }
  }

  @override
  void dispose() {
    if (_lastReportedInPaneOverlay) {
      _lastReportedInPaneOverlay = false;
      final cb = widget.onInPaneOverlayChanged;
      if (cb != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => cb(false));
      }
    }
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _searchRefineTimer?.cancel();
    _layoutSettleTimer?.cancel();
    _unfollowedGrowthTimer?.cancel();
    widget.promptController.removeListener(_onPromptChanged);
    widget.controller.removeListener(_onControllerChanged);
    _bottomAnimationGeneration++;
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    _promptFocusNode.dispose();
    super.dispose();
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted) return false;
    if (widget.multiPaneCell && !widget.isFocusedPane) return false;
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    if (_searchOpen) {
      _searchRefineTimer?.cancel();
      setState(() {
        _searchOpen = false;
        _searchQuery = '';
        _searchController.clear();
        _activeMatchPos = 0;
        _searchDismissedKeys.clear();
      });
      return true;
    }
    if (_tabDropdownOpen) {
      setState(() => _setTabDropdownOpen(false));
      return true;
    }
    if (_contextCardOpen) {
      setState(() => _contextCardOpen = false);
      return true;
    }
    return false;
  }

  void _onPromptChanged() {
    if (_restoringDraft || widget.multiPaneCell) return;
    final hostKey = widget.controller.activeHostKey;
    final threadId = _effectiveThreadId;
    if (hostKey == null || threadId == null) return;
    widget.controller.draftStore
        ?.setDraft(hostKey, threadId, widget.promptController.text);
  }

  void _restoreDraftForThread(String? threadId) {
    if (widget.multiPaneCell) return;
    final store = widget.controller.draftStore;
    final hostKey = widget.controller.activeHostKey;
    final draft = (store != null && hostKey != null && threadId != null)
        ? store.draftFor(hostKey, threadId)
        : '';
    if (store == null && hostKey != null && threadId != null) return;
    if (widget.promptController.text == draft) return;
    _restoringDraft = true;
    try {
      widget.promptController.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
    } finally {
      _restoringDraft = false;
    }
  }

  void _invalidateSearchCache() {
    _cachedSearchTimeline = null;
    _cachedSearchSeq = -1;
    _cachedSearchLen = -1;
    _cachedSearchQuery = '';
    _cachedSearchResult =
        const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
    _cachedMatchIndexSet = const <int>{};
    _cachedDiffsTimeline = null;
    _cachedDiffsSeq = -1;
    _cachedDiffsEntryLen = -1;
    _cachedDiffsPermSig = -1;
    _cachedDiffsResult = const [];
    _cachedDisplayTimeline = null;
    _cachedDisplaySeq = -1;
    _cachedDisplayEntryLen = -1;
    _cachedDisplayItems = const [];
    _cachedQuestionTimeline = null;
    _cachedQuestionSeq = -1;
    _cachedQuestionEntryLen = -1;
    _cachedQuestionDismissedVersion = -1;
    _cachedQuestionDismissedKeys = null;
    _cachedQuestionResult = null;
    _cachedEntryKeyTimeline = null;
    _cachedEntryKeyRev = -1;
    _cachedEntryKeyLen = -1;
    _cachedEntryKeyIds = const {};
  }

  void _resetThreadViewState(String? threadId, int seq) {
    final activeTl = _effectiveTimeline;
    _trackedThreadId = threadId;
    _trackedWorkspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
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
    _searchOpen = false;
    _setTabDropdownOpen(false);
    _searchQuery = '';
    _searchController.clear();
    _activeMatchPos = 0;
    _searchRefineTimer?.cancel();
    _contextCardOpen = false;
    _fabDragging = null;
    _fabPointer = null;
    _fabPointerDown = null;
    _fabDragStartPos = null;
    _fabLongPressTriggered = false;
    _turnOpenMap.clear();
    _turnLiveCollapsedMap.clear();
    _turnManualLiveCollapsedKeys.clear();
    _toolOpenMap.clear();
    _toolGroupOpenMap.clear();
    _reasoningOpenMap.clear();
    _searchDismissedKeys.clear();
    _pendingAttachments.clear();
    _entryKeys.clear();
    _diffTotalsCache.clear();
    _invalidateSearchCache();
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
    // Restore prompt draft synchronously before any IME/user edit can land on the new thread
    _restoreDraftForThread(threadId);
    _captureInitialExtentBaseline();
  }

  void _captureInitialExtentBaseline() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _lastObservedMaxScrollExtent ??=
          _scrollController.position.maxScrollExtent;
    });
  }

  ({GlobalKey key, double topDy})? _captureVisibleAnchor() {
    // Pick the currently-mounted entry intersecting the visible list viewport
    // closest to the bottom (largest topDy) so off-screen cacheExtent items
    // below the fold are never anchored.
    double? vpTop;
    double? vpBottom;
    final vpRo = _listViewportKey.currentContext?.findRenderObject();
    if (vpRo is RenderBox && vpRo.attached && vpRo.hasSize) {
      vpTop = vpRo.localToGlobal(Offset.zero).dy;
      vpBottom = vpTop + vpRo.size.height;
    }

    GlobalKey? bestKey;
    double bestTopDy = double.negativeInfinity;
    for (final key in _entryKeys.values) {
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

  bool _shouldCompactTopAlign(
    List<ConversationDisplayItem> items,
    double viewportWidth,
    double viewportHeight, {
    required double textScale,
    bool hasOlderHeader = false,
    bool showWorkingRow = false,
  }) {
    if (items.isEmpty) return true;
    if (_latchedFullViewport) return false;
    if (items.length > 10 || viewportHeight <= 0) {
      return false;
    }
    if (_scrollController.hasClients &&
        _scrollController.position.maxScrollExtent > 0.5) {
      return false;
    }
    final effWidth = viewportWidth > 0 ? viewportWidth : 360.0;
    final charsPerLine =
        math.max(18, ((effWidth - 56.0) / (8.2 * textScale)).floor());
    final lineHeight = 20.0 * textScale;
    var estHeight = (hasOlderHeader ? 64.0 : 24.0) +
        (showWorkingRow ? 36.0 * textScale : 0.0);
    final threshold = viewportHeight * 0.85;
    int estimateTextLines(String text) =>
        text.isEmpty ? 0 : '\n'.allMatches(text).length + 1 + (text.length ~/ charsPerLine);

    for (final item in items) {
      switch (item) {
        case SegmentDividerDisplayItem():
          estHeight += 40.0 * textScale;
        case UserMessageDisplayItem(:final item):
          final lines = math.max(1, estimateTextLines(item.entry.text));
          estHeight += 44.0 +
              lines * lineHeight +
              item.entry.attachments.length * 84.0;
        case TurnWorkDisplayItem():
          final expandable = item.hasCollapsibleWork;
          final isExpanded = !expandable ||
              (item.isRunning
                  ? !(_turnLiveCollapsedMap[item.turnKey] ?? false)
                  : (_turnOpenMap[item.turnKey] ?? item.defaultOpen));
          if (expandable) {
            estHeight += 36.0 * textScale;
          }
          if (!isExpanded) {
            final reply = item.visibleReply;
            if (reply != null) {
              estHeight += 24.0 + estimateTextLines(reply.entry.text) * lineHeight;
            }
          } else {
            for (final e in item.entries) {
              final entry = e.entry;
              if (entry.thought.isNotEmpty) {
                final thoughtOpen =
                    _reasoningOpenMap[timelineEntryStateKey(entry)] ??
                        item.isRunning;
                estHeight += thoughtOpen
                    ? (28.0 + estimateTextLines(entry.thought) * lineHeight)
                    : 32.0 * textScale;
              }
              if (entry.text.isNotEmpty) {
                estHeight += 20.0 + estimateTextLines(entry.text) * lineHeight;
              }
              if (entry.kind == TimelineEntryKind.toolCall) {
                estHeight += 36.0 * textScale +
                    entry.diffs.length * 180.0 +
                    (entry.subagent != null ? 56.0 : 0.0) +
                    (entry.rawOutput != null && entry.rawOutput!.isNotEmpty
                        ? 48.0
                        : 0.0);
              }
              if (estHeight >= threshold) {
                return false;
              }
            }
          }
      }
      if (estHeight >= threshold) {
        return false;
      }
    }
    return true;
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

  void _clearUnfollowedGrowthTracking() {
    _unfollowedGrowthActive = false;
    _unfollowedGrowthTimer?.cancel();
    _unfollowedAnchorKey = null;
    _unfollowedAnchorTopDy = null;
    _pendingUnfollowedFallbackDelta = 0.0;
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final threadId = _effectiveThreadId;
    final workspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
    final tl = _effectiveTimeline;
    final seq = tl?.lastSeq ?? 0;
    if (threadId != _trackedThreadId) {
      setState(() => _resetThreadViewState(threadId, seq));
      return;
    }
    if (!widget.controller.supportsImageAttachmentsFor(_effectiveThread) &&
        _pendingAttachments.isNotEmpty) {
      setState(() => _pendingAttachments.clear());
    }
    if (workspaceId != _trackedWorkspaceId) {
      _trackedWorkspaceId = workspaceId;
      if (_tabDropdownOpen) {
        setState(() => _setTabDropdownOpen(false));
      }
    }
    final earliestSeq = tl?.earliestLoadedSeq ?? 0;
    final resetGen = tl?.resetGeneration ?? 0;
    final hasEntriesNow = (tl?.entryCount ?? 0) > 0;
    if (resetGen != _trackedResetGeneration) {
      _trackedResetGeneration = resetGen;
      _trackedSeq = seq;
      _trackedEarliestSeq = earliestSeq;
      _trackedHadEntries = hasEntriesNow;
      _suppressFallbackExtentGrowth = false;
      _clearUnfollowedGrowthTracking();
      _lastObservedMaxScrollExtent = null;
      _schedulePinnedSync();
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
          if (mounted && _scrollController.hasClients) {
            _lastObservedMaxScrollExtent =
                _scrollController.position.maxScrollExtent;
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
        _clearUnfollowedGrowthTracking();
        _lastObservedMaxScrollExtent = null;
        _schedulePinnedSync();
      } else if (!_userScrollActive &&
          _pinnedToBottom &&
          widget.followStreamingOutput) {
        _clearUnfollowedGrowthTracking();
        if (!_animatingToBottom &&
            _scrollController.hasClients &&
            _scrollController.position.pixels > 0.5) {
          _scheduleBottomAlign();
        }
      } else if (!_explicitBottomAlign && !_animatingToBottom) {
        // Keep the reader's viewport stationary on new bottom-edge streaming
        // growth when auto-follow is disabled or the user scrolled up.
        if (_scrollController.hasClients &&
            _lastObservedMaxScrollExtent == null) {
          _lastObservedMaxScrollExtent =
              _scrollController.position.maxScrollExtent;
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
        _schedulePinnedSync();
      }
      _scheduleLayoutSettle();
    } else if (_trackedHadEntries != hasEntriesNow) {
      _trackedHadEntries = hasEntriesNow;
    }
  }

  ({TimelineSearchResult result, Set<int> indexSet}) _memoizedSearch(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries,
  ) {
    if (!_searchOpen || _searchQuery.trim().isEmpty) {
      return (
        result: const TimelineSearchResult(
            matchingEntryIndices: [], totalMatches: 0),
        indexSet: const <int>{},
      );
    }
    final timelineRev = timeline?.revision ?? 0;
    if (identical(_cachedSearchTimeline, timeline) &&
        _cachedSearchSeq == timelineRev &&
        _cachedSearchLen == entries.length &&
        _cachedSearchQuery == _searchQuery &&
        _cachedSearchUseRegex == _useRegex) {
      return (result: _cachedSearchResult, indexSet: _cachedMatchIndexSet);
    }
    final res =
        searchTimelineEntries(entries, _searchQuery, useRegex: _useRegex);
    _cachedSearchTimeline = timeline;
    _cachedSearchSeq = timelineRev;
    _cachedSearchLen = entries.length;
    _cachedSearchQuery = _searchQuery;
    _cachedSearchUseRegex = _useRegex;
    _cachedSearchResult = res;
    _cachedMatchIndexSet = res.matchingEntryIndices.toSet();
    return (result: res, indexSet: _cachedMatchIndexSet);
  }

  ({int add, int del}) _cachedDiffTotals(TimelineEntry entry) {
    final sig = Object.hashAll(
      entry.diffs.map((d) => Object.hash(d.path, d.oldText, d.newText)),
    );
    final cacheKey = '${entry.kind.name}:${timelineEntryStateKey(entry)}';
    final hit = _diffTotalsCache[cacheKey];
    if (hit != null && hit.sig == sig) {
      return (add: hit.add, del: hit.del);
    }
    final totals =
        entry.diffs.fold<({int add, int del})>((add: 0, del: 0), (acc, d) {
      final u = computeUnifiedDiffCached(d.oldText, d.newText);
      return (add: acc.add + u.additions, del: acc.del + u.deletions);
    });
    if (_diffTotalsCache.length >= 256) {
      _diffTotalsCache.remove(_diffTotalsCache.keys.first);
    }
    _diffTotalsCache[cacheKey] = (sig: sig, add: totals.add, del: totals.del);
    return totals;
  }

  void _refreshEntryKeyIds(
      ThreadTimelineState? timeline, List<TimelineEntry> entries) {
    final rev = timeline?.revision ?? 0;
    if (identical(_cachedEntryKeyTimeline, timeline) &&
        _cachedEntryKeyRev == rev &&
        _cachedEntryKeyLen == entries.length) {
      return;
    }
    final counts = <String, int>{};
    final out = <int, String>{};
    final liveKeyIds = <String>{};
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final base = '${e.kind.name}:${e.id}:${e.seq}';
      final occ = counts[base] ?? 0;
      counts[base] = occ + 1;
      final keyId = occ == 0 ? base : '$base#$occ';
      out[i] = keyId;
      liveKeyIds.add(keyId);
    }
    _entryKeys.removeWhere((k, _) => !liveKeyIds.contains(k));
    _cachedEntryKeyTimeline = timeline;
    _cachedEntryKeyRev = rev;
    _cachedEntryKeyLen = entries.length;
    _cachedEntryKeyIds = out;
  }

  String _entryKeyId(TimelineEntry entry, int index) =>
      _cachedEntryKeyIds[index] ??
      '${entry.kind.name}:${entry.id}:${entry.seq}';

  bool _isMetricsAtBottom(ScrollMetrics m) => m.pixels <= 80.0;

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final atBottom = _isMetricsAtBottom(pos);
    // A programmatic animation may legitimately pass through an away-from-bottom
    // offset. Direct user scroll notifications cancel that guard explicitly.
    if (!atBottom && (_animatingToBottom || _explicitBottomAlign)) return;
    _setPinnedToBottom(atBottom);
    if (pos.maxScrollExtent <= 0 || pos.pixels < pos.maxScrollExtent - 180.0) {
      _failedAutoOlderLoadThreadId = null;
      _failedAutoOlderLoadCursor = null;
    }
    if (_programmaticScrollDepth > 0 || !widget.controller.isConnected) return;
    final tid = _effectiveThreadId;
    final tl = _effectiveTimeline;
    final nearTopTrigger = pos.maxScrollExtent > 80.0
        ? (!atBottom && pos.pixels >= pos.maxScrollExtent - 160.0)
        : (pos.maxScrollExtent > 0 &&
            pos.pixels > 0.5 &&
            pos.pixels >= pos.maxScrollExtent - 8.0);
    if (tid != null &&
        tl != null &&
        widget.controller.supportsHistoryPaginationFor(_effectiveThread) &&
        !tl.isCachedPreview &&
        tl.hasOlderHistory &&
        nearTopTrigger &&
        !widget.controller.isLoadingOlderHistory(tid)) {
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
          widget.controller.loadOlderHistory(tid).then((loaded) {
            if (!mounted) return;
            _lastAutoOlderLoadThreadId = tid;
            _lastAutoOlderLoadCursor = cursor;
            _lastAutoOlderLoadAt = DateTime.now();
            if (!loaded &&
                _effectiveTimeline?.olderHistoryCursor == cursor) {
              _failedAutoOlderLoadThreadId = tid;
              _failedAutoOlderLoadCursor = cursor;
            }
          }),
        );
      }
    }
  }

  void _setPinnedToBottom(bool pinned) {
    if (!mounted || pinned == _pinnedToBottom) return;
    setState(() => _pinnedToBottom = pinned);
  }

  void _schedulePinnedSync() {
    if (_pinnedSyncScheduled) return;
    _pinnedSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pinnedSyncScheduled = false;
      if (!mounted || !_scrollController.hasClients) return;
      final pos = _scrollController.position;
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
    _clearUnfollowedGrowthTracking();
    _lastObservedMaxScrollExtent = metrics.maxScrollExtent;
    _setPinnedToBottom(_isMetricsAtBottom(metrics));
  }

  void _finishDirectUserScroll(ScrollMetrics metrics) {
    if (!_userScrollActive) return;
    _userScrollActive = false;
    _lastObservedMaxScrollExtent = metrics.maxScrollExtent;
    _schedulePinnedSync();
    if (_isMetricsAtBottom(metrics) && widget.followStreamingOutput) {
      _clearUnfollowedGrowthTracking();
      if (metrics.pixels > 0.5) {
        _scheduleBottomAlign();
      }
    }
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
      if (!mounted ||
          !_scrollController.hasClients ||
          _userScrollActive ||
          _explicitBottomAlign ||
          _animatingToBottom ||
          !_unfollowedGrowthActive) {
        return;
      }
      if (widget.followStreamingOutput && _pinnedToBottom) return;

      final pos = _scrollController.position;
      final prevMax = _lastObservedMaxScrollExtent;
      final extentDelta =
          prevMax != null ? (pos.maxScrollExtent - prevMax) : 0.0;

      double shift = 0.0;
      final anchorKey = _unfollowedAnchorKey;
      final expectedTopDy = _unfollowedAnchorTopDy;
      final ro = anchorKey?.currentContext?.findRenderObject();
      if (ro is RenderBox && ro.attached && ro.hasSize && expectedTopDy != null) {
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
          _withProgrammaticJump(() => _scrollController.jumpTo(target));
        }
      }
      _lastObservedMaxScrollExtent = _scrollController.position.maxScrollExtent;
      _setPinnedToBottom(_isMetricsAtBottom(_scrollController.position));
    });
  }

  void _scheduleLayoutSettle() {
    if (_explicitBottomAlign) {
      _scheduleExplicitBottomSettle();
      return;
    }
    _layoutSettleTimer?.cancel();
    _layoutSettleTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted || _userScrollActive) return;
      if (_bottomAlignPending ||
          (_pinnedToBottom && widget.followStreamingOutput)) {
        if (_scrollController.hasClients &&
            _scrollController.position.pixels > 0.5) {
          _scheduleBottomAlign(settlePasses: 1);
        }
      } else {
        _schedulePinnedSync();
      }
    });
  }

  void _scheduleExplicitBottomSettle() {
    _layoutSettleTimer?.cancel();
    _layoutSettleTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted || _userScrollActive) return;
      _explicitBottomAlign = false;
      _scheduleBottomAlign(force: true, settlePasses: 1);
    });
  }

  void _scheduleBottomAlign({bool force = false, int settlePasses = 0}) {
    if (_userScrollActive) return;
    if (force) {
      _bottomAlignPending = true;
    }
    _bottomAlignSettlePasses = math.max(_bottomAlignSettlePasses, settlePasses);
    if (!_bottomAlignPending &&
        (!_pinnedToBottom || !widget.followStreamingOutput)) {
      return;
    }
    if (_bottomAlignScheduled) return;
    _bottomAlignScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomAlignScheduled = false;
      if (!mounted || !_scrollController.hasClients || _userScrollActive) {
        return;
      }
      if (!_bottomAlignPending &&
          (!_pinnedToBottom || !widget.followStreamingOutput)) {
        return;
      }

      // With reverse: true, offset 0.0 is the exact bottom edge.
      _scrollToBottom(animate: false);
      if (_bottomAlignSettlePasses > 0) {
        _bottomAlignSettlePasses--;
        _scheduleBottomAlign();
      } else if (_bottomAlignPending && !_explicitBottomAlign) {
        _bottomAlignPending = false;
      }
    });
  }

  void _scrollToBottom({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    _clearUnfollowedGrowthTracking();
    const target = 0.0;
    if (animate && !MediaQuery.disableAnimationsOf(context)) {
      final generation = ++_bottomAnimationGeneration;
      _explicitBottomAlign = true;
      _bottomAlignPending = true;
      _animatingToBottom = true;
      unawaited(
        _scrollController
            .animateTo(
              target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .catchError((Object _) {})
            .whenComplete(() {
          if (!mounted || generation != _bottomAnimationGeneration) return;
          _animatingToBottom = false;
          _explicitBottomAlign = false;
          _bottomAlignPending = false;
          _layoutSettleTimer?.cancel();
          if (_scrollController.hasClients) {
            if (_scrollController.position.pixels > 0.5) {
              _scrollController.jumpTo(target);
            }
            _lastObservedMaxScrollExtent =
                _scrollController.position.maxScrollExtent;
          }
          _setPinnedToBottom(true);
        }),
      );
    } else {
      _bottomAnimationGeneration++;
      _animatingToBottom = false;
      if (_scrollController.position.pixels != target) {
        _scrollController.jumpTo(target);
      }
      _lastObservedMaxScrollExtent = _scrollController.position.maxScrollExtent;
      _setPinnedToBottom(true);
      if (_explicitBottomAlign) _scheduleExplicitBottomSettle();
    }
  }

  List<DiffContent> _collectThreadDiffs(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries,
    List<PendingPermission> pendingPermissions,
  ) {
    if (timeline == null) return const [];
    final seq = timeline.revision;
    final entryLen = entries.length;
    final cachedPreview = timeline.isCachedPreview;
    final permSig = pendingPermissions.isEmpty
        ? 0
        : Object.hashAll(
            pendingPermissions
                .map((p) => Object.hash(p.requestId, p.diffs.length)),
          );
    if (identical(_cachedDiffsTimeline, timeline) &&
        _cachedDiffsSeq == seq &&
        _cachedDiffsEntryLen == entryLen &&
        _cachedDiffsCachedPreview == cachedPreview &&
        _cachedDiffsPermSig == permSig) {
      return _cachedDiffsResult;
    }
    final out = <DiffContent>[];
    for (final e in entries) {
      if (e.diffs.isNotEmpty) out.addAll(e.diffs);
    }
    for (final p in pendingPermissions) {
      if (p.diffs.isNotEmpty) out.addAll(p.diffs);
    }
    _cachedDiffsTimeline = timeline;
    _cachedDiffsSeq = seq;
    _cachedDiffsEntryLen = entryLen;
    _cachedDiffsCachedPreview = cachedPreview;
    _cachedDiffsPermSig = permSig;
    _cachedDiffsResult = out;
    return out;
  }

  List<ConversationDisplayItem> _memoizedDisplayItems(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries, {
    required bool isRunning,
    required bool isWaitingPerm,
  }) {
    if (entries.isEmpty) return const [];
    final seq = timeline?.revision ?? 0;
    final entryLen = entries.length;
    final cachedPreview = timeline?.isCachedPreview ?? false;
    if (identical(_cachedDisplayTimeline, timeline) &&
        _cachedDisplaySeq == seq &&
        _cachedDisplayEntryLen == entryLen &&
        _cachedDisplayCachedPreview == cachedPreview &&
        _cachedDisplayIsRunning == isRunning &&
        _cachedDisplayWaitingPerm == isWaitingPerm) {
      return _cachedDisplayItems;
    }
    final items = buildConversationDisplayItems(
      entries,
      threadIsRunning: isRunning,
      waitingPermission: isWaitingPerm,
    );
    _cachedDisplayTimeline = timeline;
    _cachedDisplaySeq = seq;
    _cachedDisplayEntryLen = entryLen;
    _cachedDisplayCachedPreview = cachedPreview;
    _cachedDisplayIsRunning = isRunning;
    _cachedDisplayWaitingPerm = isWaitingPerm;
    _cachedDisplayItems = items;
    return items;
  }

  UnansweredTimelineQuestion? _memoizedTimelineQuestion(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries,
    Set<String> dismissedKeys,
  ) {
    if (timeline == null || entries.isEmpty) return null;
    final seq = timeline.revision;
    final entryLen = entries.length;
    final cachedPreview = timeline.isCachedPreview;
    final dismissedVer = _dismissedTimelineQuestionVersion;
    if (identical(_cachedQuestionTimeline, timeline) &&
        _cachedQuestionSeq == seq &&
        _cachedQuestionEntryLen == entryLen &&
        _cachedQuestionCachedPreview == cachedPreview &&
        _cachedQuestionDismissedVersion == dismissedVer &&
        identical(_cachedQuestionDismissedKeys, dismissedKeys)) {
      return _cachedQuestionResult;
    }
    final card = extractUnansweredTimelineQuestion(
      entries,
      dismissedKeys: dismissedKeys,
    );
    _cachedQuestionTimeline = timeline;
    _cachedQuestionSeq = seq;
    _cachedQuestionEntryLen = entryLen;
    _cachedQuestionCachedPreview = cachedPreview;
    _cachedQuestionDismissedVersion = dismissedVer;
    _cachedQuestionDismissedKeys = dismissedKeys;
    _cachedQuestionResult = card;
    return card;
  }

  void _openFullDiff(List<DiffContent> diffs, {String? initialPath}) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (widget.onInspectDiff != null) {
      widget.onInspectDiff!(diffs, initialPath: initialPath);
      return;
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => DiffViewerPage(
          diffs: diffs,
          strings: widget.strings,
          initialPath: initialPath,
          codeHighlightEnabled: widget.codeHighlightEnabled,
        ),
      ),
    );
  }

  Future<void> _openEngineHandoffSheet(ThreadSummary thread) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final ctrl = widget.controller;
    if (!ctrl.isConnected ||
        !ctrl.supportsCrossEngineHandoffFor(thread) ||
        ctrl.enginesForThread(thread).length < 2) {
      return;
    }
    final origHostKey = ctrl.activeHostKey;
    final origThreadId = thread.threadId;
    final res = await showModalBottomSheet<
        ({
          String engineId,
          String? modelId,
          bool includeHandoffContext,
          String handoffNote
        })>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (_) => _EngineHandoffSheet(
        controller: ctrl,
        thread: thread,
        currentEngineId: thread.activeEngineId,
        strings: widget.strings,
      ),
    );
    if (!mounted ||
        res == null ||
        ctrl.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId) {
      return;
    }
    final ok = await ctrl.switchEngine(
      res.engineId,
      modelId: res.modelId,
      includeHandoffContext: res.includeHandoffContext,
      handoffNote: res.handoffNote.isEmpty ? null : res.handoffNote,
    );
    if (ok) {
      unawaited(HapticFeedback.lightImpact());
    }
  }

  void _openSessionControls(ThreadSummary thread) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!widget.controller.isConnected) return;
    unawaited(
      showSessionControlsSheet(
        context: context,
        controller: widget.controller,
        thread: thread,
        strings: widget.strings,
        onOpenEngineHandoff: () {
          if (!mounted) return;
          final live = _effectiveThread;
          if (live == null || live.threadId != thread.threadId) return;
          unawaited(_openEngineHandoffSheet(live));
        },
      ),
    );
  }

  void _openModePicker(ThreadSummary thread) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!widget.controller.isConnected) return;
    unawaited(
      showModePickerSheet(
        context: context,
        controller: widget.controller,
        thread: thread,
        strings: widget.strings,
      ),
    );
  }

  void _showAddSheet() {
    FocusManager.instance.primaryFocus?.unfocus();
    final ctrl = widget.controller;
    final thread = _effectiveThread;
    final allowImages = ctrl.supportsImageAttachmentsFor(thread);
    final allowSlash = ctrl.supportsCommandsAndContextFor(thread);
    if (!allowImages && !allowSlash) return;
    final s = widget.strings;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (sheetCtx) => SafeArea(
        key: const Key('composer_add_sheet'),
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.addMenuTitle,
                style: const TextStyle(
                    fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  if (allowImages)
                    AddActionTile(
                      key: const Key('attach_image_btn'),
                      icon: Icons.photo_library_outlined,
                      label: s.addPhotoLabel,
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(_pickImage());
                      },
                    ),
                    if (allowSlash)
                      AddActionTile(
                        key: const Key('add_slash_command_btn'),
                        icon: Icons.terminal,
                        label: s.addSlashCommandLabel,
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          _insertSlashTriggerIntoComposer();
                        },
                      ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _composerStatusColor(SessionController ctrl, AppColors c) {
    if (ctrl.isConnected) return c.success;
    if (ctrl.isBusy || ctrl.isAutoReconnecting) return c.warning;
    return c.destructive;
  }

  ({TurnWorkDisplayItem? turn, int? jumpEntryIdx}) _latestTurnContext(
    List<ConversationDisplayItem> displayItems,
  ) {
    for (var i = displayItems.length - 1; i >= 0; i--) {
      final item = displayItems[i];
      if (item is TurnWorkDisplayItem) {
        int? startIdx =
            item.entries.isNotEmpty ? item.entries.first.index : null;
        if (i > 0 && displayItems[i - 1] is UserMessageDisplayItem) {
          startIdx = (displayItems[i - 1] as UserMessageDisplayItem).item.index;
        }
        return (turn: item, jumpEntryIdx: startIdx);
      }
    }
    for (var i = displayItems.length - 1; i >= 0; i--) {
      final item = displayItems[i];
      if (item is UserMessageDisplayItem) {
        return (turn: null, jumpEntryIdx: item.item.index);
      }
    }
    return (turn: null, jumpEntryIdx: null);
  }

  bool _activeMatchIsThought(List<TimelineEntry> entries, int activeEntryIdx) {
    return activeEntryIdx >= 0 &&
        activeEntryIdx < entries.length &&
        entries[activeEntryIdx].thought.trim().isNotEmpty &&
        _searchQuery.trim().isNotEmpty &&
        searchTimelineEntries(
              [
                TimelineEntry(
                  id: entries[activeEntryIdx].id,
                  seq: entries[activeEntryIdx].seq,
                  kind: entries[activeEntryIdx].kind,
                  thought: entries[activeEntryIdx].thought,
                ),
              ],
              _searchQuery,
              useRegex: _useRegex,
            ).totalMatches >
            0;
  }

  bool _isTurnExpanded(TurnWorkDisplayItem turn, {bool searchReveal = false}) {
    if (searchReveal) return true;
    if (turn.isRunning) {
      return !(_turnLiveCollapsedMap[turn.turnKey] ?? false);
    }
    return _turnOpenMap[turn.turnKey] ?? turn.defaultOpen;
  }

  void _toggleTurnFromQuickAction(
    TurnWorkDisplayItem turn, {
    bool searchReveal = false,
  }) {
    final nextExpanded = !_isTurnExpanded(turn, searchReveal: searchReveal);
    setState(() {
      if (searchReveal && !nextExpanded) {
        _searchDismissedKeys.add('turn::${turn.turnKey}');
      }
      if (turn.isRunning) {
        final collapsed = !nextExpanded;
        _turnLiveCollapsedMap[turn.turnKey] = collapsed;
        if (collapsed) {
          _turnManualLiveCollapsedKeys.add(turn.turnKey);
        } else {
          _turnManualLiveCollapsedKeys.remove(turn.turnKey);
        }
      } else {
        _turnOpenMap[turn.turnKey] = nextExpanded;
      }
    });
  }

  double? _estimateTargetOffsetForEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
  ) {
    if (!_scrollController.hasClients) return null;
    final totalItems = _lastListItemCount > 0
        ? _lastListItemCount
        : (_lastOlderHeaderCount + displayItems.length);
    if (totalItems <= 1) return null;
    final displayIdx = displayItemIndexForEntry(displayItems, entryIdx);
    // Reversed list: rawIdx 0 (_LoadOlderHistoryRow when shown) is at
    // revIdx = totalItems - 1 (maxScrollExtent); newest item is at revIdx = 0.
    final double frac;
    if (displayIdx >= 0) {
      final rawIdx = _lastOlderHeaderCount + displayIdx;
      final revIdx = (totalItems - 1 - rawIdx).clamp(0, totalItems - 1);
      frac = revIdx / (totalItems - 1);
    } else if (entries.length > 1) {
      frac = (entries.length - 1 - entryIdx) / (entries.length - 1);
    } else {
      frac = 0.0;
    }
    final maxExtent = _scrollController.position.maxScrollExtent;
    return (maxExtent * frac).clamp(0.0, maxExtent);
  }

  void _jumpToEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    _clearUnfollowedGrowthTracking();
    final keyId = _entryKeyId(entries[entryIdx], entryIdx);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final ctx = _entryKeys[keyId]?.currentContext;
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
    final target = _estimateTargetOffsetForEntry(entries, displayItems, entryIdx);
    if (target == null) return;
    _refineEntryIntoView(
      entries: entries,
      displayItems: displayItems,
      entryIdx: entryIdx,
      keyId: keyId,
      reduceMotion: reduceMotion,
      alignment: 0.92,
      initialTarget: target,
      isStillValid: () => mounted,
      onFound: () {
        final mountedCtx = _entryKeys[keyId]?.currentContext;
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

  void _refineEntryIntoView({
    required List<TimelineEntry> entries,
    required List<ConversationDisplayItem> displayItems,
    required int entryIdx,
    required String keyId,
    required bool reduceMotion,
    required double alignment,
    required double initialTarget,
    required bool Function() isStillValid,
    required VoidCallback onFound,
    int maxSteps = 9,
  }) {
    void step(int remainingHops) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!isStillValid()) return;
        if (_entryKeys[keyId]?.currentContext != null) {
          onFound();
          return;
        }
        if (remainingHops > 0 && _scrollController.hasClients) {
          int? minMountedIdx;
          int? maxMountedIdx;
          for (var i = 0; i < entries.length; i++) {
            final k = _entryKeys[_entryKeyId(entries[i], i)];
            if (k?.currentContext != null) {
              minMountedIdx ??= i;
              maxMountedIdx = i;
            }
          }
          final pos = _scrollController.position;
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
            _withProgrammaticJump(() => _scrollController.jumpTo(nextTarget!));
            step(remainingHops - 1);
            return;
          }
        }
        onFound();
      });
    }

    if (reduceMotion) {
      _withProgrammaticJump(() => _scrollController.jumpTo(initialTarget));
      step(maxSteps);
    } else {
      unawaited(
        _runProgrammaticScrollFuture(
          _scrollController.animateTo(
            initialTarget,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        ).whenComplete(() => step(maxSteps)),
      );
    }
  }

  void _showTurnQuickActions(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
  ) {
    final s = widget.strings;
    final ctxInfo = _latestTurnContext(displayItems);
    final turn = ctxInfo.turn;
    final jumpIdx = ctxInfo.jumpEntryIdx;
    var searchReveal = false;
    if (turn != null && _searchOpen && _searchQuery.trim().isNotEmpty) {
      final indices = _cachedSearchResult.matchingEntryIndices;
      if (indices.isNotEmpty) {
        final activePos = _activeMatchPos.clamp(0, indices.length - 1);
        final activeEntryIdx = indices[activePos];
        searchReveal = turn.shouldRevealForSearch(
              activeEntryIdx,
              activeMatchInThought:
                  _activeMatchIsThought(entries, activeEntryIdx),
            ) &&
            !_searchDismissedKeys.contains('turn::${turn.turnKey}');
      }
    }
    if (jumpIdx == null && (turn == null || !turn.hasCollapsibleWork)) return;
    unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (sheetCtx) => SafeArea(
        key: const Key('turn_quick_actions_sheet'),
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (jumpIdx != null)
              ListTile(
                key: const Key('quick_action_jump_turn_start'),
                dense: true,
                leading: const Icon(Icons.vertical_align_top, size: 19),
                title: Text(s.jumpTurnStartAction),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _jumpToEntry(entries, displayItems, jumpIdx);
                },
              ),
            if (turn != null && turn.hasCollapsibleWork)
              ListTile(
                key: const Key('quick_action_toggle_turn_work'),
                dense: true,
                leading: Icon(
                  _isTurnExpanded(turn, searchReveal: searchReveal)
                      ? Icons.unfold_less
                      : Icons.unfold_more,
                  size: 19,
                ),
                title: Text(
                  _isTurnExpanded(turn, searchReveal: searchReveal)
                      ? s.collapseTurnOutputAction
                      : s.expandTurnOutputAction,
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _toggleTurnFromQuickAction(
                    turn,
                    searchReveal: searchReveal,
                  );
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildDraggableJumpOrb({
    required BuildContext context,
    required List<TimelineEntry> entries,
    required List<ConversationDisplayItem> displayItems,
    required BoxConstraints viewport,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final maxLeft = math.max(0.0, viewport.maxWidth - _orbSize - _orbMargin);
    final maxTop = math.max(0.0, viewport.maxHeight - _orbSize - _orbMargin);
    final minLeft = math.min(_orbMargin, maxLeft);
    final minTop = math.min(_orbMargin, maxTop);
    final restPos = Offset(
      _fabSnapRight ? maxLeft : minLeft,
      (_fabTop ?? maxTop).clamp(minTop, maxTop),
    );
    final basePos = _fabDragging ?? restPos;
    final clampedPos = Offset(
      basePos.dx.clamp(minLeft, maxLeft),
      basePos.dy.clamp(minTop, maxTop),
    );

    final orb = Semantics(
      button: true,
      label: s.jumpToLatest,
      child: Tooltip(
        message: s.jumpToLatest,
        triggerMode: TooltipTriggerMode.manual,
        child: Material(
          color: c.card,
          elevation: 3,
          shape: CircleBorder(side: BorderSide(color: c.border)),
          child: SizedBox(
            key: const Key('scroll_to_bottom_btn'),
            width: _orbSize,
            height: _orbSize,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Center(
                  child:
                      Icon(Icons.arrow_downward, size: 18, color: c.foreground),
                ),
                Positioned(
                  right: 1,
                  bottom: 1,
                  child: Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      color: c.sidebar,
                      shape: BoxShape.circle,
                      border: Border.all(color: c.card, width: 1),
                    ),
                    child: Icon(Icons.more_horiz,
                        size: 10, color: c.foregroundSubtle),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final interactiveOrb = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (_fabPointer != null) return;
        _fabPointer = e.pointer;
        _fabPointerDown = e.position;
        _fabDragStartPos = clampedPos;
        _fabLongPressTriggered = false;
      },
      onPointerMove: (e) {
        if (e.pointer != _fabPointer ||
            _fabLongPressTriggered ||
            _fabPointerDown == null ||
            _fabDragStartPos == null) {
          return;
        }
        final delta = e.position - _fabPointerDown!;
        if (_fabDragging == null && delta.distance < 8.0) return;
        setState(() {
          _fabDragging = Offset(
            (_fabDragStartPos!.dx + delta.dx).clamp(minLeft, maxLeft),
            (_fabDragStartPos!.dy + delta.dy).clamp(minTop, maxTop),
          );
        });
      },
      onPointerUp: (e) {
        if (e.pointer != _fabPointer) return;
        final dragged = _fabDragging;
        final wasLongPress = _fabLongPressTriggered;
        _fabPointer = null;
        _fabPointerDown = null;
        _fabDragStartPos = null;
        _fabLongPressTriggered = false;
        if (dragged != null) {
          final snapRight =
              (dragged.dx + _orbSize / 2) >= viewport.maxWidth / 2;
          setState(() {
            _fabDragging = null;
            _fabSnapRight = snapRight;
            _fabTop = dragged.dy.clamp(minTop, maxTop);
          });
          return;
        }
        if (!wasLongPress) {
          setState(() => _pinnedToBottom = true);
          _scrollToBottom(animate: true);
        }
      },
      onPointerCancel: (e) {
        if (e.pointer != _fabPointer) return;
        _fabPointer = null;
        _fabPointerDown = null;
        _fabDragStartPos = null;
        _fabLongPressTriggered = false;
        if (_fabDragging != null) {
          setState(() => _fabDragging = null);
        }
      },
      child: GestureDetector(
        onHorizontalDragStart: (_) {},
        onHorizontalDragUpdate: (_) {},
        onHorizontalDragEnd: (_) {},
        onLongPress: () {
          if (_fabDragging != null) return;
          _fabLongPressTriggered = true;
          _showTurnQuickActions(entries, displayItems);
        },
        child: orb,
      ),
    );

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return AnimatedPositioned(
      duration: (_fabDragging != null || reduceMotion)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      left: clampedPos.dx,
      top: clampedPos.dy,
      child: interactiveOrb,
    );
  }

  Widget? _buildPendingAttachmentsBar(AppColors c) {
    if (!widget.controller.supportsImageAttachmentsFor(_effectiveThread) ||
        _pendingAttachments.isEmpty) {
      return null;
    }
    return SizedBox(
      height: 76,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(top: 6, right: 6),
        itemCount: _pendingAttachments.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final att = _pendingAttachments[i];
          return Stack(
            clipBehavior: Clip.none,
            children: [
              InkWell(
                key: Key('pending_attachment_$i'),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: () => _annotateAttachment(i),
                child: Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: c.border),
                    color: c.surface,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.memory(
                        att.bytes,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, __, ___) => Center(
                          child: Icon(
                            Icons.broken_image_outlined,
                            size: 22,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                      ),
                      Positioned(
                        left: 3,
                        bottom: 3,
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Icon(Icons.edit,
                              size: 11, color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                top: -10,
                right: -10,
                child: InkWell(
                  key: Key('remove_attachment_$i'),
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => setState(() => _pendingAttachments.removeAt(i)),
                  child: SizedBox(
                    width: 36,
                    height: 36,
                    child: Center(
                      child: Container(
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: c.brand,
                          shape: BoxShape.circle,
                          border: Border.all(color: c.card, width: 1.5),
                        ),
                        child: Icon(Icons.close, size: 12, color: c.onBrand),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  void _scrollToEntryIndex(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
    int expectedMatchPos,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    _searchRefineTimer?.cancel();
    final keyId = _entryKeyId(entries[entryIdx], entryIdx);
    // Defer until after the current setState frame has mounted any newly
    // auto-revealed collapsed turn / tool group / reasoning body.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_searchOpen || _activeMatchPos != expectedMatchPos) {
        return;
      }
      _clearUnfollowedGrowthTracking();
      _bottomAnimationGeneration++;
      _animatingToBottom = false;
      _explicitBottomAlign = false;
      _bottomAlignPending = false;
      _bottomAlignSettlePasses = 0;
      _layoutSettleTimer?.cancel();
      final reduceMotion = MediaQuery.disableAnimationsOf(context);

      void ensureNow({required bool allowPostExpandRefine}) {
        final ctx = _entryKeys[keyId]?.currentContext;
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
            if (!mounted || !_searchOpen || _activeMatchPos != expectedMatchPos) {
              return;
            }
            final settledCtx = _entryKeys[keyId]?.currentContext;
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

      if (_entryKeys[keyId]?.currentContext != null) {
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
          alignment: 0.72,
          initialTarget: initialTarget,
          isStillValid: () =>
              mounted && _searchOpen && _activeMatchPos == expectedMatchPos,
          onFound: () => ensureNow(allowPostExpandRefine: true),
        );
      }
    });
  }

  void _showNotice(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _insertIntoComposer(String text, {bool prependIfNonEmpty = false}) {
    final existing = widget.promptController.text;
    final trimmedLeft = existing.trimLeft();
    final String nextText;
    if (prependIfNonEmpty && trimmedLeft.isNotEmpty) {
      nextText = trimmedLeft.startsWith('/') ? existing : '$text$trimmedLeft';
    } else {
      nextText = text;
    }
    widget.promptController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextText.length),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _promptFocusNode.requestFocus();
      }
    });
  }

  void _insertSlashTriggerIntoComposer() {
    final current = widget.promptController.text;
    final trimmedLeft = current.trimLeft();
    final String nextText;
    if (trimmedLeft.isEmpty) {
      nextText = '/';
    } else if (trimmedLeft.startsWith('/')) {
      nextText = trimmedLeft;
    } else {
      nextText = '/ $trimmedLeft';
    }
    widget.promptController.value = TextEditingValue(
      text: nextText,
      selection: const TextSelection.collapsed(offset: 1),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _promptFocusNode.requestFocus();
      }
    });
  }

  void _showUserMessageActions(String promptText) {
    if (promptText.trim().isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final s = widget.strings;
    unawaited(HapticFeedback.selectionClick());
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const Key('user_action_reuse'),
              dense: true,
              leading: const Icon(Icons.edit_outlined, size: 19),
              title: Text(s.reusePromptAction),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                if (widget.multiPaneCell && widget.onReuseUserPrompt != null) {
                  widget.onReuseUserPrompt!(promptText);
                } else {
                  final origHostKey = widget.controller.activeHostKey;
                  final origThreadId = _effectiveThreadId;
                  final prevDraft = widget.promptController.text;
                  _insertIntoComposer(promptText);
                  if (prevDraft.trim().isNotEmpty &&
                      prevDraft != promptText &&
                      mounted) {
                    final messenger = ScaffoldMessenger.maybeOf(context);
                    messenger?.hideCurrentSnackBar();
                    messenger?.showSnackBar(
                      SnackBar(
                        content: Text(
                          s.draftReplacedUndoNotice(prevDraft.trim()),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        duration: const Duration(seconds: 4),
                        action: SnackBarAction(
                          label: s.undoAction,
                          onPressed: () {
                            if (!mounted) return;
                            if (widget.controller.activeHostKey ==
                                    origHostKey &&
                                _effectiveThreadId == origThreadId) {
                              _insertIntoComposer(prevDraft);
                            } else if (origHostKey != null &&
                                origThreadId != null) {
                              widget.controller.draftStore?.setDraft(
                                  origHostKey, origThreadId, prevDraft);
                            }
                          },
                        ),
                      ),
                    );
                  }
                }
              },
            ),
            ListTile(
              key: const Key('user_action_copy'),
              dense: true,
              leading: const Icon(Icons.copy_outlined, size: 19),
              title: Text(s.copyPromptAction),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                Clipboard.setData(ClipboardData(text: promptText))
                    .catchError((Object _) {});
                _showNotice(s.promptCopied);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _pickImage() async {
    if (!widget.controller.supportsImageAttachmentsFor(_effectiveThread)) return;
    final s = widget.strings;
    if (_pendingAttachments.length >= maxPromptAttachments) {
      _showNotice(s.attachmentLimitError);
      return;
    }
    final origHostKey = widget.controller.activeHostKey;
    final origThreadId = _effectiveThreadId;
    PickedImageData? picked;
    try {
      if (widget.onPickImage != null) {
        picked = await widget.onPickImage!();
      } else {
        final xfile = await ImagePicker().pickImage(
          source: ImageSource.gallery,
          maxWidth: 1600,
          maxHeight: 1600,
          imageQuality: 85,
        );
        if (xfile == null) return;
        final bytes = await xfile.readAsBytes();
        final detected = detectAllowedImageMime(bytes);
        if (detected == null) {
          _showNotice(s.attachmentUnsupportedError);
          return;
        }
        picked = PickedImageData(
            bytes: bytes, mimeType: detected, fileName: xfile.name);
      }
    } catch (_) {
      return;
    }
    if (!mounted ||
        picked == null ||
        widget.controller.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId) {
      return;
    }

    final detectedMime = detectAllowedImageMime(picked.bytes) ??
        (allowedImageMimeTypes.contains(picked.mimeType)
            ? picked.mimeType
            : null);
    if (detectedMime == null) {
      _showNotice(s.attachmentUnsupportedError);
      return;
    }
    final b64Len = ((picked.bytes.length + 2) ~/ 3) * 4;
    if (b64Len == 0 || b64Len > maxAttachmentBase64Chars) {
      _showNotice(s.attachmentTooLargeError);
      return;
    }
    final currentTotal = _pendingAttachments.fold<int>(
      0,
      (sum, a) => sum + ((a.bytes.length + 2) ~/ 3) * 4,
    );
    if (currentTotal + b64Len > maxTotalAttachmentsBase64Chars) {
      _showNotice(s.attachmentTooLargeError);
      return;
    }
    setState(() {
      _pendingAttachments.add(_PendingAttachment(
        bytes: picked!.bytes,
        mimeType: detectedMime,
        fileName: _sanitizeAttachmentName(picked.fileName, detectedMime),
      ));
    });
  }

  Future<void> _annotateAttachment(int index) async {
    if (index < 0 || index >= _pendingAttachments.length) return;
    final origHostKey = widget.controller.activeHostKey;
    final origThreadId = _effectiveThreadId;
    final original = _pendingAttachments[index];
    final annotated = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute<Uint8List>(
        builder: (_) => ImageAnnotatorPage(
          imageBytes: original.bytes,
          strings: widget.strings,
        ),
      ),
    );
    if (!mounted ||
        annotated == null ||
        identical(annotated, original.bytes) ||
        widget.controller.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId) {
      return;
    }
    final b64Len = ((annotated.length + 2) ~/ 3) * 4;
    if (b64Len > maxAttachmentBase64Chars) {
      _showNotice(widget.strings.attachmentTooLargeError);
      return;
    }
    var otherTotal = 0;
    for (var i = 0; i < _pendingAttachments.length; i++) {
      if (i == index) continue;
      otherTotal += ((_pendingAttachments[i].bytes.length + 2) ~/ 3) * 4;
    }
    if (otherTotal + b64Len > maxTotalAttachmentsBase64Chars) {
      _showNotice(widget.strings.attachmentTooLargeError);
      return;
    }
    final mime = detectAllowedImageMime(annotated) ?? 'image/png';
    final nextName = original.fileName.endsWith('.png')
        ? original.fileName
        : '${original.fileName.replaceAll(RegExp(r'\.[^.]+$'), '')}.png';
    setState(() {
      if (index < _pendingAttachments.length) {
        _pendingAttachments[index] = _PendingAttachment(
          bytes: annotated,
          mimeType: mime,
          fileName: _sanitizeAttachmentName(nextName, mime),
        );
      }
    });
  }

  Future<void> _submitPrompt(String text) async {
    if (_sending) return;
    final hasText = text.trim().isNotEmpty;
    final hasAtts = _pendingAttachments.isNotEmpty;
    if (!hasText && !hasAtts) return;

    final protocolAtts = _pendingAttachments
        .map((a) => a.toProtocolAttachment())
        .toList(growable: false);
    final hostKey = widget.controller.activeHostKey;
    final threadId = _effectiveThreadId;

    setState(() => _sending = true);
    try {
      final ok = await widget.controller.sendPrompt(
        text,
        attachments: protocolAtts,
        threadId: threadId,
      );
      if (ok) {
        // Always clear persisted draft and matching promptController even if the
        // user navigated back before sendPrompt resolved.
        if (hostKey != null && threadId != null) {
          widget.controller.draftStore?.clearDraft(hostKey, threadId);
        }
        final stillSameThread = widget.controller.activeHostKey == hostKey &&
            _effectiveThreadId == threadId;
        if (!widget.multiPaneCell &&
            stillSameThread &&
            widget.promptController.text == text) {
          widget.promptController.clear();
        }
        if (mounted) {
          unawaited(HapticFeedback.lightImpact());
          if (stillSameThread) {
            setState(() {
              _pendingAttachments.clear();
              _pinnedToBottom = true;
            });
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _scrollToBottom(animate: true);
            });
          }
        }
      } else if (mounted) {
        final rawErr = widget.controller.lastError;
        final msg = (rawErr != null && rawErr.trim().isNotEmpty)
            ? formatUserFriendlyError(rawErr, widget.strings)
            : widget.strings.sendPromptFailedError;
        _showNotice(msg);
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _queueCurrentPrompt(String text) async {
    if (_queueing || _sending) return;
    final hasText = text.trim().isNotEmpty;
    final hasAtts = _pendingAttachments.isNotEmpty;
    if (!hasText && !hasAtts) return;
    final protocolAtts = _pendingAttachments
        .map((a) => a.toProtocolAttachment())
        .toList(growable: false);
    final hostKey = widget.controller.activeHostKey;
    final threadId = _effectiveThreadId;

    setState(() => _queueing = true);
    try {
      final queued = await widget.controller.enqueuePrompt(
        text,
        attachments: protocolAtts,
        threadId: threadId,
      );
      if (queued == null) {
        if (mounted) {
          _showNotice(widget.strings.queueFullError);
        }
        return;
      }
      if (hostKey != null && threadId != null) {
        widget.controller.draftStore?.clearDraft(hostKey, threadId);
      }
      final stillSameThread = widget.controller.activeHostKey == hostKey &&
          _effectiveThreadId == threadId;
      if (!widget.multiPaneCell &&
          stillSameThread &&
          widget.promptController.text == text) {
        widget.promptController.clear();
      }
      if (mounted && stillSameThread) {
        setState(() => _pendingAttachments.clear());
      }
    } finally {
      if (mounted) {
        setState(() => _queueing = false);
      }
    }
  }

  Future<void> _editQueuedPrompt(QueuedPrompt item) async {
    if (widget.multiPaneCell && widget.onEditQueuedPrompt != null) {
      widget.onEditQueuedPrompt!(item);
      return;
    }
    final queue = widget.controller.sendQueueStore;
    if (queue == null) return;
    final origHostKey = widget.controller.activeHostKey;
    final origThreadId = _effectiveThreadId;
    final preThread = _effectiveThread;
    if (preThread == null) return;
    if (item.attachments.isNotEmpty &&
        !widget.controller.supportsImageAttachmentsFor(preThread)) {
      if (mounted) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    await queue.remove(item.id);
    final postThread = _effectiveThread;
    if (!mounted ||
        widget.controller.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId ||
        postThread == null ||
        (item.attachments.isNotEmpty &&
            !widget.controller.supportsImageAttachmentsFor(postThread))) {
      await queue.requeueFront(item);
      if (mounted &&
          item.attachments.isNotEmpty &&
          postThread != null &&
          !widget.controller.supportsImageAttachmentsFor(postThread)) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    final restored = <_PendingAttachment>[];
    for (final a in item.attachments) {
      try {
        restored.add(_PendingAttachment(
          bytes: Uint8List.fromList(base64Decode(a.data)),
          mimeType: a.mimeType,
          fileName: _sanitizeAttachmentName(a.fileName, a.mimeType),
        ));
      } catch (_) {
        // handled below
      }
    }
    if (item.attachments.isNotEmpty &&
        restored.length < item.attachments.length) {
      await queue.requeueFront(item);
      if (mounted) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    widget.promptController.value = TextEditingValue(
      text: item.text,
      selection: TextSelection.collapsed(offset: item.text.length),
    );
    setState(() {
      _pendingAttachments
        ..clear()
        ..addAll(restored.take(maxPromptAttachments));
    });
  }

  void _markTimelineQuestionDismissed(String? threadId, String dismissKey) {
    final tid = threadId ?? '';
    if (tid.isEmpty) return;
    if (_dismissedTimelineQuestionsByThread.length >= 64 &&
        !_dismissedTimelineQuestionsByThread.containsKey(tid)) {
      _dismissedTimelineQuestionsByThread
          .remove(_dismissedTimelineQuestionsByThread.keys.first);
    }
    final set =
        _dismissedTimelineQuestionsByThread.putIfAbsent(tid, () => <String>{});
    if (set.length >= 64) {
      set.remove(set.first);
    }
    set.add(dismissKey);
    _dismissedTimelineQuestionVersion += 1;
  }

  Future<void> _submitTimelineQuestionReply(
      String dismissKey, String replyText) async {
    if (_sending) return;
    final trimmed = replyText.trim();
    if (trimmed.isEmpty) return;
    final hostKey = widget.controller.activeHostKey;
    final threadId = _effectiveThreadId;

    setState(() => _sending = true);
    try {
      final ok = await widget.controller.sendPrompt(
        trimmed,
        threadId: threadId,
      );
      if (ok && mounted) {
        unawaited(HapticFeedback.lightImpact());
        final stillSameThread = widget.controller.activeHostKey == hostKey &&
            _effectiveThreadId == threadId;
        if (stillSameThread) {
          setState(() {
            _markTimelineQuestionDismissed(threadId, dismissKey);
            _pinnedToBottom = true;
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scrollToBottom(animate: true);
          });
        }
      } else if (!ok && mounted) {
        final rawErr = widget.controller.lastError;
        final msg = (rawErr != null && rawErr.trim().isNotEmpty)
            ? formatUserFriendlyError(rawErr, widget.strings)
            : widget.strings.sendPromptFailedError;
        _showNotice(msg);
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
  }) async {
    if (_replyingRequestIds.contains(requestId)) return;
    unawaited(HapticFeedback.lightImpact());
    setState(() => _replyingRequestIds.add(requestId));
    try {
      final ok = await widget.controller.replyPermission(
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
        answers: answers,
        updatedInput: updatedInput,
        message: message,
        threadId: _effectiveThreadId,
      );
      if (!ok && mounted) {
        final err = widget.controller.lastError;
        if (err != null && err.trim().isNotEmpty) {
          _showNotice(err.trim());
        }
      }
    } finally {
      if (mounted) {
        setState(() => _replyingRequestIds.remove(requestId));
      }
    }
  }

  void _syncInPaneOverlayFlag() {
    if (widget.multiPaneCell && !widget.isFocusedPane) return;
    final active = _searchOpen || _contextCardOpen;
    if (active == _lastReportedInPaneOverlay) return;
    _lastReportedInPaneOverlay = active;
    final cb = widget.onInPaneOverlayChanged;
    if (cb != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) cb(active);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    _syncInPaneOverlayFlag();
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final effectiveTid = _effectiveThreadId;
    final timeline = _effectiveTimeline;
    final thread = _effectiveThread;
    final entries = timeline?.entries ?? const <TimelineEntry>[];
    final pendingPermissions =
        timeline?.pendingPermissions ?? const <PendingPermission>[];
    _refreshEntryKeyIds(timeline, entries);
    final effectiveStatus = (timeline != null && !timeline.isCachedPreview)
        ? timeline.status
        : thread?.status;
    final isRunning =
        effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';

    final allDiffs = _collectThreadDiffs(timeline, entries, pendingPermissions);
    final memoSearch = _memoizedSearch(timeline, entries);
    final searchResult = memoSearch.result;
    final matchIndices = searchResult.matchingEntryIndices;
    final clampedPos = matchIndices.isEmpty
        ? 0
        : _activeMatchPos.clamp(0, matchIndices.length - 1);
    final activeEntryIdx = matchIndices.isEmpty ? -1 : matchIndices[clampedPos];
    final matchIndexSet = memoSearch.indexSet;
    final modeId = timeline?.config.currentModeId?.trim();
    final ctxUsed = timeline?.config.contextUsed;
    final ctxSize = timeline?.config.contextSize;
    final hasContextMeter = ctxUsed != null && ctxSize != null && ctxSize > 0;
    final contextRatio =
        hasContextMeter ? (ctxUsed / ctxSize).clamp(0.0, 1.0) : null;
    final modeOpt = timeline?.config.configOptions
        .where((o) => o.category == 'mode' || o.id == 'mode')
        .firstOrNull;
    final matchedModeName = (modeId != null && modeId.isNotEmpty)
        ? modeOpt?.options.where((o) => o.value == modeId).firstOrNull?.name
        : null;
    final localizedModeLabel = (modeId != null && modeId.isNotEmpty)
        ? s.localizeModeName(modeId, matchedModeName)
        : '';
    final composerModelShortName = timeline != null
        ? formatShortModelName(
            timeline.config.currentModelId, timeline.config.configOptions)
        : '';
    final composerThoughtLabel = timeline != null
        ? formatShortThoughtLevel(timeline.config.configOptions, s)
        : null;
    final displayThreadEngineId = thread != null
        ? formatDisplayEngineId(
            thread.activeEngineId,
            connectorId: thread.connectorId,
          )
        : '';
    final effectiveModelId =
        (timeline?.config.currentModelId?.trim().isNotEmpty == true)
            ? timeline!.config.currentModelId!.trim()
            : displayThreadEngineId;
    final composerBrandAsset = effectiveModelId.isNotEmpty
        ? (brandLogoAsset(effectiveModelId) ??
            (displayThreadEngineId.isNotEmpty
                ? brandLogoAsset(displayThreadEngineId)
                : null))
        : null;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final composerOuterBg = isDark ? c.background : c.header;

    final activeWorkspace = widget.multiPaneCell ? null : ctrl.activeWorkspace;
    final workspaceTabs =
        widget.multiPaneCell ? const <ThreadSummary>[] : ctrl.activeWorkspaceThreads;
    final isEmptyWorkspaceMode =
        !widget.multiPaneCell && thread == null && activeWorkspace != null;
    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null
            ? threadDisplayTitle(thread, fallback: s.otherWorkspace)
            : (activeWorkspace?.title ?? ''));

    final isThreadLoading =
        thread != null && ctrl.isThreadLoading(thread.threadId);
    final showLoadingSkeleton =
        thread != null && entries.isEmpty && isThreadLoading;
    final showStarterCard = thread != null &&
        !isThreadLoading &&
        !isRunning &&
        timeline != null &&
        !timeline.isCachedPreview &&
        !timeline.hasOlderHistory &&
        timeline.lastSeq >= thread.latestSeq &&
        entries.every((e) => e.kind == TimelineEntryKind.segmentDivider);
    final showOlderHistoryHeader = thread != null &&
        timeline != null &&
        ctrl.supportsHistoryPaginationFor(thread) &&
        !timeline.isCachedPreview &&
        timeline.hasOlderHistory;
    final olderHeaderCount = showOlderHistoryHeader ? 1 : 0;
    final isLoadingOlder =
        thread != null && ctrl.isLoadingOlderHistory(thread.threadId);
    final hasPerms = pendingPermissions.isNotEmpty;
    final dismissedThreadId = thread?.threadId ?? timeline?.threadId;
    final threadDismissedKeys = dismissedThreadId != null
        ? (_dismissedTimelineQuestionsByThread[dismissedThreadId] ??
            const <String>{})
        : const <String>{};
    final unansweredTimelineQuestion = (!hasPerms &&
            ctrl.isConnected &&
            timeline != null &&
            !timeline.isCachedPreview &&
            !isRunning)
        ? _memoizedTimelineQuestion(timeline, entries, threadDismissedKeys)
        : null;
    final hasInteractionBanner = hasPerms || unansweredTimelineQuestion != null;
    final isWaitingPerm = hasPerms || effectiveStatus == 'waiting_permission';
    final displayItems = _memoizedDisplayItems(
      timeline,
      entries,
      isRunning: isRunning,
      isWaitingPerm: isWaitingPerm,
    );
    final hasActiveTurnWork = displayItems.isNotEmpty &&
        displayItems.last is TurnWorkDisplayItem &&
        (displayItems.last as TurnWorkDisplayItem).isRunning;
    final showWorkingRow = ctrl.isConnected &&
        timeline != null &&
        !timeline.isCachedPreview &&
        effectiveStatus == 'running' &&
        !hasPerms &&
        !hasActiveTurnWork;
    final activeMatchInThought = _activeMatchIsThought(entries, activeEntryIdx);
    final listItemCount = olderHeaderCount +
        displayItems.length +
        (showStarterCard ? 1 : 0) +
        (showWorkingRow ? 1 : 0);
    _lastListItemCount = listItemCount;
    _lastOlderHeaderCount = olderHeaderCount;

    return LayoutBuilder(
      builder: (context, paneConstraints) {
        final paneWidth = paneConstraints.maxWidth.isFinite
            ? paneConstraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final paneHeight = paneConstraints.maxHeight.isFinite
            ? paneConstraints.maxHeight
            : MediaQuery.sizeOf(context).height;
        final isNarrowHeader = paneWidth < 440;
        final useInlineWorkspaceTabs = activeWorkspace != null &&
            workspaceTabs.isNotEmpty &&
            paneWidth >= kiteonInlineTabStripMinWidth;
        final ultraWide = isUltraWideLayout(paneWidth);
        final horizontalListPad = paneWidth >= kiteonWideBreakpoint ? 18.0 : 14.0;
        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final headerScale = math.min(1.4, textScale);
        final isCachedPreview = timeline != null && timeline.isCachedPreview;
        final headerReserve = widget.multiPaneCell
            ? (36.0 * headerScale)
            : ((widget.showBackButton ||
                        thread != null ||
                        activeWorkspace != null
                    ? 56.0 * headerScale
                    : 0.0) +
                (_searchOpen
                    ? (52.0 + (searchResult.errorCode != null ? 24.0 : 0.0)) *
                        headerScale
                    : 0.0));
        final queuedNow = (ctrl.sendQueueStore != null &&
                ctrl.activeHostKey != null &&
                effectiveTid != null)
            ? ctrl.sendQueueStore!.itemsFor(ctrl.activeHostKey!, effectiveTid)
            : const <QueuedPrompt>[];
        final hasQueue = queuedNow.isNotEmpty;
        // Divide remaining vertical height strictly across QueueStrip,
        // PermissionBanner, and the unified Composer block so tight viewports +
        // IME + 1.4x text scale never overflow the root Column.
        final availableBottom =
            math.max(0.0, paneHeight - headerReserve - 20.0);
        final prefQueue = hasQueue
            ? math.min(148.0, math.max(56.0, availableBottom * 0.28))
            : 0.0;
        final permCap = paneHeight >= 560 ? 404.0 : 292.0;
        final minPermFloor =
            widget.multiPaneCell ? math.min(availableBottom, 116.0) : 64.0;
        final prefPerm = hasInteractionBanner
            ? math.min(
                permCap,
                math.max(minPermFloor,
                    (availableBottom - prefQueue) * (hasQueue ? 0.46 : 0.60)))
            : 0.0;
        final prefComposerOuter = widget.multiPaneCell
            ? 0.0
            : math.min(
                360.0, math.max(96.0, availableBottom - prefQueue - prefPerm));
        final totalPref = prefQueue + prefPerm + prefComposerOuter;
        final scale = (totalPref > availableBottom && totalPref > 0)
            ? (availableBottom / totalPref)
            : 1.0;

        final maxQueueHeight = prefQueue * scale;
        final maxPermHeight = prefPerm * scale;
        final composerOuterBudget = prefComposerOuter * scale;
        final maxSlashHeight =
            math.min(180.0, math.max(48.0, composerOuterBudget - 128.0));
        final nonTimelineBudget = availableBottom;

        final cleanHostLabel = widget.hostLabel?.trim() ?? '';
        final displayEngine = thread == null
            ? ''
            : formatDisplayEngineId(thread.activeEngineId,
                connectorId: thread.connectorId);
        final headerSubtitle = thread == null
            ? ''
            : (cleanHostLabel.isNotEmpty
                ? '$cleanHostLabel · $displayEngine'
                : displayEngine);

        return Column(
          children: [
            if (widget.multiPaneCell)
              _buildCompactMultiPaneHeader(
                context: context,
                c: c,
                s: s,
                headerTitle: headerTitle,
                isRunning: isRunning,
                isWaitingPerm: isWaitingPerm,
                isError: effectiveStatus == 'error',
                allDiffs: allDiffs,
              )
            else if (widget.showBackButton ||
                thread != null ||
                activeWorkspace != null)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: c.header,
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 52),
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                        horizontal: isNarrowHeader ? 6 : 10, vertical: 6),
                    child: Row(
                      children: [
                        if (widget.showBackButton)
                          IconButton(
                            key: const Key('back_to_threads_btn'),
                            visualDensity: VisualDensity.compact,
                            constraints: BoxConstraints(
                              minWidth: isNarrowHeader ? 34 : 36,
                              minHeight: 36,
                            ),
                            padding: EdgeInsets.zero,
                            icon: const Icon(Icons.arrow_back, size: 19),
                            tooltip: s.backToThreads,
                            onPressed: () => ctrl.selectThread(null),
                          ),
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(
                                left: widget.showBackButton ? 2 : 4),
                            child: activeWorkspace != null
                                ? (useInlineWorkspaceTabs
                                    ? WorkspaceInlineTabBar(
                                        workspace: activeWorkspace,
                                        tabs: workspaceTabs,
                                        activeThreadId: thread?.threadId,
                                        expanded: _tabDropdownOpen,
                                        isCachedPreview: isCachedPreview,
                                        canMutate:
                                            ctrl.isConnected && !ctrl.isBusy,
                                        strings: s,
                                        unreadThreadIds: ctrl.unreadThreadIds,
                                        onToggleDropdown: () {
                                          FocusManager.instance.primaryFocus
                                              ?.unfocus();
                                          final nextOpen = !_tabDropdownOpen;
                                          setState(() {
                                            _setTabDropdownOpen(nextOpen);
                                            if (nextOpen) {
                                              _searchOpen = false;
                                              _contextCardOpen = false;
                                            }
                                          });
                                        },
                                        onSelectTab: (tid) {
                                          if (_tabDropdownOpen) {
                                            setState(() =>
                                                _setTabDropdownOpen(false));
                                          }
                                          unawaited(ctrl.selectThread(tid));
                                        },
                                        onCreateTab:
                                            widget.onCreateTabInWorkspace !=
                                                    null
                                                ? () => widget
                                                    .onCreateTabInWorkspace!(
                                                    activeWorkspace)
                                                : null,
                                      )
                                    : WorkspaceHeaderTrigger(
                                        title: headerTitle,
                                        workspace: activeWorkspace,
                                        tabs: workspaceTabs,
                                        activeThreadId: thread?.threadId,
                                        expanded: _tabDropdownOpen,
                                        isCachedPreview: isCachedPreview,
                                        isCurrentRunning: isRunning,
                                        showRunningPulse: ctrl.isConnected &&
                                            isRunning &&
                                            !hasPerms &&
                                            timeline != null &&
                                            !isCachedPreview,
                                        engineId:
                                            displayThreadEngineId.isNotEmpty
                                                ? displayThreadEngineId
                                                : null,
                                        unreadThreadIds: ctrl.unreadThreadIds,
                                        strings: s,
                                        onTap: () {
                                          FocusManager.instance.primaryFocus
                                              ?.unfocus();
                                          final nextOpen = !_tabDropdownOpen;
                                          setState(() {
                                            _setTabDropdownOpen(nextOpen);
                                            if (nextOpen) {
                                              _searchOpen = false;
                                              _contextCardOpen = false;
                                            }
                                          });
                                        },
                                      ))
                                : Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        headerTitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: AppType.uiBase,
                                        ),
                                      ),
                                      if (isCachedPreview ||
                                          headerSubtitle.isNotEmpty)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 1),
                                          child: Row(
                                            children: [
                                              if (ctrl.isConnected &&
                                                  isRunning &&
                                                  !hasPerms &&
                                                  timeline != null &&
                                                  !isCachedPreview) ...[
                                                RunningPulseDot(
                                                  key: const Key(
                                                      'header_running_pulse'),
                                                  color: c.running,
                                                  size: 8,
                                                ),
                                                const SizedBox(width: 5),
                                              ] else if (cleanHostLabel
                                                      .isNotEmpty &&
                                                  !isCachedPreview) ...[
                                                Icon(
                                                  Icons.computer,
                                                  size: 11,
                                                  color: c.foregroundSubtlest,
                                                ),
                                                const SizedBox(width: 4),
                                              ],
                                              Expanded(
                                                child: Text(
                                                  isCachedPreview
                                                      ? s.cachedPreviewBadge
                                                      : headerSubtitle,
                                                  key: isCachedPreview
                                                      ? const Key(
                                                          'cached_preview_badge')
                                                      : null,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: AppType.uiXs,
                                                    color: c.foregroundSubtlest,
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
                        if (widget.showRestoreGridButton &&
                            widget.onToggleMaximize != null)
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: OutlinedButton.icon(
                              key: const Key('pane_restore_grid_btn'),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                minimumSize: const Size(0, 28),
                                foregroundColor: c.brandAccent,
                                side: BorderSide(
                                    color:
                                        c.brandAccent.withValues(alpha: 0.5)),
                              ),
                              onPressed: widget.onToggleMaximize,
                              icon: const Icon(Icons.close_fullscreen, size: 14),
                              label: Text(
                                s.multiPaneRestoreGridAction,
                                style: const TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        if (!isEmptyWorkspaceMode)
                          IconButton(
                            key: const Key('toggle_search_btn'),
                            visualDensity: VisualDensity.compact,
                            constraints: BoxConstraints(
                              minWidth: isNarrowHeader ? 34 : 36,
                              minHeight: 36,
                            ),
                            padding: EdgeInsets.zero,
                            tooltip: s.searchInThread,
                            icon: Icon(
                              Icons.search,
                              size: 19,
                              color: _searchOpen
                                  ? c.brandAccentBright
                                  : c.foregroundSubtle,
                            ),
                            onPressed: () {
                              setState(() {
                                _searchOpen = !_searchOpen;
                                _searchDismissedKeys.clear();
                                if (_searchOpen) {
                                  _setTabDropdownOpen(false);
                                } else {
                                  _searchQuery = '';
                                  _searchController.clear();
                                  _activeMatchPos = 0;
                                }
                              });
                            },
                          ),
                        if (!isEmptyWorkspaceMode && allDiffs.isNotEmpty)
                          IconButton(
                            key: const Key('open_thread_diffs_btn'),
                            visualDensity: VisualDensity.compact,
                            constraints: BoxConstraints(
                              minWidth: isNarrowHeader ? 34 : 36,
                              minHeight: 36,
                            ),
                            padding: EdgeInsets.zero,
                            tooltip: s.fullDiffTitle,
                            icon: Icon(Icons.difference_outlined,
                                size: 19, color: c.foregroundSubtle),
                            onPressed: () => _openFullDiff(allDiffs),
                          ),
                        if (thread != null &&
                            ctrl.supportsCrossEngineHandoffFor(thread) &&
                            ctrl.enginesForThread(thread).length >= 2)
                          IconButton(
                            key: const Key('engine_picker_btn'),
                            visualDensity: VisualDensity.compact,
                            constraints: BoxConstraints(
                              minWidth: isNarrowHeader ? 34 : 36,
                              minHeight: 36,
                            ),
                            padding: EdgeInsets.zero,
                            tooltip: s.switchEngineTitle,
                            icon: ctrl.isSwitchingEngine
                                ? SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.8,
                                      color: c.brandAccentBright,
                                    ),
                                  )
                                : Icon(
                                    Icons.swap_horiz,
                                    size: 19,
                                    color: ctrl.isConnected && !isRunning
                                        ? c.foregroundSubtle
                                        : c.foregroundSubtlest,
                                  ),
                            onPressed: (!ctrl.isConnected ||
                                    ctrl.isSwitchingEngine)
                                ? null
                                : () {
                                    if (isRunning) {
                                      _showNotice(s.engineBusyHint);
                                      return;
                                    }
                                    unawaited(_openEngineHandoffSheet(thread));
                                  },
                          ),
                        if (thread != null)
                          PopupMenuButton<String>(
                            key: const Key('conversation_more_menu'),
                            tooltip: s.moreActionsTooltip,
                            padding: EdgeInsets.zero,
                            icon: Icon(Icons.more_vert,
                                size: 19, color: c.foregroundSubtle),
                            onSelected: (action) {
                              if (action == 'rename') {
                                widget.onRenameThread?.call(thread);
                              } else if (action == 'copy_id') {
                                Clipboard.setData(
                                        ClipboardData(text: thread.threadId))
                                    .catchError((Object _) {});
                                _showNotice(s.threadIdCopied);
                              } else if (action == 'delete') {
                                widget.onDeleteThread?.call(thread);
                              }
                            },
                            itemBuilder: (menuCtx) {
                              final mc = menuCtx.colors;
                              final canMutate =
                                  ctrl.isConnected && !ctrl.isBusy;
                              return [
                                if (widget.onRenameThread != null)
                                  PopupMenuItem<String>(
                                    value: 'rename',
                                    enabled: canMutate,
                                    child: Row(
                                      children: [
                                        const Icon(Icons.edit_outlined,
                                            size: 17),
                                        const SizedBox(width: 10),
                                        Text(s.renameThreadAction),
                                      ],
                                    ),
                                  ),
                                PopupMenuItem<String>(
                                  value: 'copy_id',
                                  child: Row(
                                    children: [
                                      const Icon(Icons.copy_outlined, size: 17),
                                      const SizedBox(width: 10),
                                      Text(s.copyThreadIdAction),
                                    ],
                                  ),
                                ),
                                if (widget.onDeleteThread != null)
                                  PopupMenuItem<String>(
                                    value: 'delete',
                                    enabled: canMutate,
                                    child: Row(
                                      children: [
                                        Icon(
                                          ctrl.usesArchiveDeleteSemantics
                                              ? Icons.archive_outlined
                                              : Icons.delete_outline,
                                          size: 17,
                                          color: canMutate
                                              ? (ctrl.usesArchiveDeleteSemantics
                                                  ? mc.foregroundSubtle
                                                  : mc.destructive)
                                              : mc.foregroundSubtlest,
                                        ),
                                        const SizedBox(width: 10),
                                        Text(
                                          ctrl.usesArchiveDeleteSemantics
                                              ? s.archiveThreadAction
                                              : s.deleteThreadAction,
                                          style: TextStyle(
                                            color: canMutate
                                                ? (ctrl.usesArchiveDeleteSemantics
                                                    ? mc.foreground
                                                    : mc.destructive)
                                                : mc.foregroundSubtlest,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ];
                            },
                          )
                        else if (isEmptyWorkspaceMode)
                          PopupMenuButton<String>(
                            key: const Key('empty_workspace_more_menu'),
                            tooltip: s.moreActionsTooltip,
                            padding: EdgeInsets.zero,
                            icon: Icon(Icons.more_vert,
                                size: 19, color: c.foregroundSubtle),
                            onSelected: (action) {
                              if (action == 'new_tab') {
                                widget.onCreateTabInWorkspace
                                    ?.call(activeWorkspace);
                              } else if (action == 'rename') {
                                widget.onRenameWorkspace?.call(activeWorkspace);
                              } else if (action == 'copy_path') {
                                Clipboard.setData(ClipboardData(
                                        text: activeWorkspace.cwd))
                                    .catchError((Object _) {});
                                _showNotice(s.workspacePathCopied);
                              } else if (action == 'archive') {
                                widget.onArchiveWorkspace
                                    ?.call(activeWorkspace);
                              }
                            },
                            itemBuilder: (menuCtx) {
                              final mc = menuCtx.colors;
                              final canMutate =
                                  ctrl.isConnected && !ctrl.isBusy;
                              return [
                                if (widget.onCreateTabInWorkspace != null)
                                  PopupMenuItem<String>(
                                    value: 'new_tab',
                                    enabled: canMutate,
                                    child: Row(
                                      children: [
                                        const Icon(Icons.add_comment_outlined,
                                            size: 17),
                                        const SizedBox(width: 10),
                                        Text(s.newTabAction),
                                      ],
                                    ),
                                  ),
                                if (widget.onRenameWorkspace != null)
                                  PopupMenuItem<String>(
                                    value: 'rename',
                                    enabled: canMutate,
                                    child: Row(
                                      children: [
                                        const Icon(
                                            Icons.drive_file_rename_outline,
                                            size: 17),
                                        const SizedBox(width: 10),
                                        Text(s.renameWorkspaceAction),
                                      ],
                                    ),
                                  ),
                                PopupMenuItem<String>(
                                  value: 'copy_path',
                                  child: Row(
                                    children: [
                                      const Icon(Icons.copy_outlined, size: 17),
                                      const SizedBox(width: 10),
                                      Text(s.copyWorkspacePathAction),
                                    ],
                                  ),
                                ),
                                if (widget.onArchiveWorkspace != null)
                                  PopupMenuItem<String>(
                                    value: 'archive',
                                    enabled: canMutate,
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.archive_outlined,
                                          size: 17,
                                          color: canMutate
                                              ? mc.destructive
                                              : mc.foregroundSubtlest,
                                        ),
                                        const SizedBox(width: 10),
                                        Text(
                                          s.archiveWorkspaceAction,
                                          style: TextStyle(
                                            color: canMutate
                                                ? mc.destructive
                                                : mc.foregroundSubtlest,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ];
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, stackBox) {
                  final availH = stackBox.maxHeight.isFinite
                      ? stackBox.maxHeight
                      : math.max(0.0, paneHeight - headerReserve);
                  final dropdownMaxHeight = math.min(
                      360.0, math.min(availH, math.max(120.0, availH * 0.72)));
                  return Stack(
                    children: [
                      if (isEmptyWorkspaceMode)
                        EmptyWorkspaceView(
                          workspace: activeWorkspace,
                          canMutate: ctrl.isConnected && !ctrl.isBusy,
                          strings: s,
                          onCreateTab: () => widget.onCreateTabInWorkspace
                              ?.call(activeWorkspace),
                          onRenameWorkspace: widget.onRenameWorkspace != null
                              ? () => widget.onRenameWorkspace
                                  ?.call(activeWorkspace)
                              : null,
                          onArchiveWorkspace: widget.onArchiveWorkspace != null
                              ? () => widget.onArchiveWorkspace
                                  ?.call(activeWorkspace)
                              : null,
                        )
                      else
                        Column(
                          children: [
                            if (_searchOpen)
                              ConversationSearchBar(
                                controller: _searchController,
                                strings: s,
                                useRegex: _useRegex,
                                activeMatchPosition: clampedPos,
                                matchCount: matchIndices.length,
                                errorCode: searchResult.errorCode,
                                onChanged: (q) => setState(() {
                                  _searchQuery = q;
                                  _activeMatchPos = 0;
                                  _searchDismissedKeys.clear();
                                }),
                                onToggleRegex: () => setState(() {
                                  _useRegex = !_useRegex;
                                  _activeMatchPos = 0;
                                  _searchDismissedKeys.clear();
                                }),
                                onPrev: () {
                                  if (matchIndices.isEmpty) return;
                                  final nextPos =
                                      (clampedPos - 1 + matchIndices.length) %
                                          matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scrollToEntryIndex(entries, displayItems,
                                      matchIndices[nextPos], nextPos);
                                },
                                onNext: () {
                                  if (matchIndices.isEmpty) return;
                                  final nextPos =
                                      (clampedPos + 1) % matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scrollToEntryIndex(entries, displayItems,
                                      matchIndices[nextPos], nextPos);
                                },
                                onClose: () {
                                  _searchRefineTimer?.cancel();
                                  setState(() {
                                    _searchOpen = false;
                                    _searchQuery = '';
                                    _searchController.clear();
                                    _activeMatchPos = 0;
                                    _searchDismissedKeys.clear();
                                  });
                                },
                              ),
                            if (isThreadLoading && entries.isNotEmpty)
                              SizedBox(
                                key: const Key('conversation_syncing_bar'),
                                height: 2,
                                child: LinearProgressIndicator(
                                  minHeight: 2,
                                  backgroundColor: c.borderFaint,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      c.brandAccentBright),
                                ),
                              ),
                            Expanded(
                              child: showLoadingSkeleton
                                  ? _ConversationLoadingSkeleton(strings: s)
                                  : LayoutBuilder(
                                      builder: (context, viewportConstraints) {
                                        return GestureDetector(
                                          behavior: HitTestBehavior.translucent,
                                          onTap: _contextCardOpen
                                              ? () => setState(() =>
                                                  _contextCardOpen = false)
                                              : null,
                                          onVerticalDragEnd: (_) =>
                                              _promptFocusNode.unfocus(),
                                          child: Stack(
                                            key: _listViewportKey,
                                            children: [
                                              NotificationListener<
                                                  ScrollMetricsNotification>(
                                                onNotification: (notification) {
                                                  if (notification.depth != 0 ||
                                                      notification
                                                              .metrics.axis !=
                                                          Axis.vertical) {
                                                    return false;
                                                  }
                                                  final m =
                                                      notification.metrics;
                                                  final prevMax =
                                                      _lastObservedMaxScrollExtent;
                                                  final curMax =
                                                      m.maxScrollExtent;
                                                  if (!_latchedFullViewport &&
                                                      curMax > 0.5) {
                                                    WidgetsBinding.instance
                                                        .addPostFrameCallback(
                                                            (_) {
                                                      if (mounted &&
                                                          !_latchedFullViewport) {
                                                        setState(() {
                                                          _latchedFullViewport =
                                                              true;
                                                        });
                                                      }
                                                    });
                                                  }
                                                  _lastObservedMaxScrollExtent =
                                                      curMax;
                                                  final delta = prevMax != null
                                                      ? (curMax - prevMax)
                                                      : 0.0;

                                                  if (_userScrollActive) {
                                                    _schedulePinnedSync();
                                                  } else if (_animatingToBottom) {
                                                    // Let smooth animateTo(0.0) finish; its completion
                                                    // callback aligns any residual growth.
                                                    return false;
                                                  } else if (_unfollowedGrowthActive &&
                                                      !_explicitBottomAlign &&
                                                      delta > 0.5 &&
                                                      (!widget
                                                              .followStreamingOutput ||
                                                          !_pinnedToBottom)) {
                                                    // Compensate bottom-edge streaming growth so the
                                                    // visible lines stay stationary and the jump orb appears.
                                                    _scheduleUnfollowedGrowthCompensation(
                                                        _suppressFallbackExtentGrowth
                                                            ? 0.0
                                                            : delta);
                                                  } else if (_bottomAlignPending ||
                                                      (_pinnedToBottom &&
                                                          widget
                                                              .followStreamingOutput)) {
                                                    if (m.pixels > 0.5) {
                                                      _scheduleBottomAlign();
                                                    } else {
                                                      _schedulePinnedSync();
                                                    }
                                                  } else {
                                                    // Includes disabled-follow growth and content shrink:
                                                    // derive orb visibility from actual post-layout metrics.
                                                    _schedulePinnedSync();
                                                  }
                                                  return false;
                                                },
                                                child: NotificationListener<
                                                    ScrollNotification>(
                                                  onNotification:
                                                      (notification) {
                                                    // Ignore nested horizontal code blocks or inline diff scrollers
                                                    if (notification.depth !=
                                                            0 ||
                                                        notification
                                                                .metrics.axis !=
                                                            Axis.vertical) {
                                                      return false;
                                                    }
                                                    final m =
                                                        notification.metrics;
                                                    if (notification
                                                            is ScrollStartNotification &&
                                                        notification
                                                                .dragDetails !=
                                                            null) {
                                                      _userScrollActive = true;
                                                      _handleDirectUserScroll(
                                                          m);
                                                    } else if (notification
                                                            is ScrollUpdateNotification &&
                                                        notification
                                                                .dragDetails !=
                                                            null) {
                                                      _userScrollActive = true;
                                                      _handleDirectUserScroll(
                                                          m);
                                                    } else if (notification
                                                        is ScrollEndNotification) {
                                                      _finishDirectUserScroll(
                                                          m);
                                                    } else if (notification
                                                        is UserScrollNotification) {
                                                      if (notification
                                                              .direction !=
                                                          ScrollDirection
                                                              .idle) {
                                                        _userScrollActive =
                                                            true;
                                                        _handleDirectUserScroll(
                                                            m);
                                                      } else {
                                                        // Programmatic animateTo also emits idle on completion;
                                                        // only close an actually active user scroll here.
                                                        _finishDirectUserScroll(
                                                            m);
                                                      }
                                                    }
                                                    return false;
                                                  },
                                                  child: Align(
                                                    alignment:
                                                        Alignment.topCenter,
                                                    child: ListView.builder(
                                                      key: ValueKey(
                                                          'conv_list_${thread?.threadId ?? 'none'}'),
                                                      reverse: true,
                                                      shrinkWrap:
                                                          _shouldCompactTopAlign(
                                                        displayItems,
                                                        viewportConstraints
                                                            .maxWidth,
                                                        viewportConstraints
                                                            .maxHeight,
                                                        textScale: textScale,
                                                        hasOlderHeader:
                                                            showOlderHistoryHeader,
                                                        showWorkingRow:
                                                            showWorkingRow,
                                                      ),
                                                      controller:
                                                          _scrollController,
                                                      padding:
                                                          EdgeInsets.symmetric(
                                                        horizontal:
                                                            horizontalListPad,
                                                        vertical: 12,
                                                      ),
                                                      itemCount: listItemCount,
                                                      itemBuilder:
                                                          (context, revIdx) {
                                                        final rawIdx =
                                                            listItemCount -
                                                                1 -
                                                                revIdx;
                                                        if (showOlderHistoryHeader &&
                                                            rawIdx == 0) {
                                                          return _LoadOlderHistoryRow(
                                                            loading:
                                                                isLoadingOlder,
                                                            enabled:
                                                                ctrl.isConnected,
                                                            strings: s,
                                                            onTap: () {
                                                              _failedAutoOlderLoadThreadId =
                                                                  null;
                                                              _failedAutoOlderLoadCursor =
                                                                  null;
                                                              unawaited(
                                                                ctrl.loadOlderHistory(
                                                                    thread
                                                                        .threadId),
                                                              );
                                                            },
                                                          );
                                                        }
                                                        final idx = rawIdx -
                                                            olderHeaderCount;
                                                        if (showStarterCard &&
                                                            idx ==
                                                                displayItems
                                                                    .length) {
                                                          return _EmptyThreadStarter(
                                                            thread: thread,
                                                            commands: ctrl
                                                                    .supportsCommandsAndContextFor(
                                                                        thread)
                                                                ? timeline
                                                                    .config
                                                                    .availableCommands
                                                                : const [],
                                                            strings: s,
                                                            onSelectCommand:
                                                                (cmd) {
                                                              unawaited(HapticFeedback
                                                                  .selectionClick());
                                                              final inserted =
                                                                  '/${cmd.name.trim()} ';
                                                              if (widget
                                                                  .multiPaneCell) {
                                                                widget
                                                                    .onInsertStarterCommand
                                                                    ?.call(
                                                                        inserted);
                                                              } else {
                                                                _insertIntoComposer(
                                                                    inserted,
                                                                    prependIfNonEmpty:
                                                                        true);
                                                              }
                                                            },
                                                          );
                                                        }
                                                        if (showWorkingRow &&
                                                            idx ==
                                                                displayItems
                                                                        .length +
                                                                    (showStarterCard
                                                                        ? 1
                                                                        : 0)) {
                                                          return _WorkingIndicatorRow(
                                                              strings: s);
                                                        }
                                                        final displayItem =
                                                            displayItems[idx];
                                                        final itemWidget =
                                                            _buildDisplayItem(
                                                          displayItem:
                                                              displayItem,
                                                          matchIndexSet:
                                                              matchIndexSet,
                                                          activeEntryIdx:
                                                              activeEntryIdx,
                                                          activeMatchInThought:
                                                              activeMatchInThought,
                                                          allDiffs: allDiffs,
                                                        );
                                                        final sizedItem = (ultraWide &&
                                                                !_displayItemNeedsFullWidth(
                                                                    displayItem))
                                                            ? Center(
                                                                heightFactor:
                                                                    1.0,
                                                                child:
                                                                    ConstrainedBox(
                                                                  constraints:
                                                                      const BoxConstraints(
                                                                    maxWidth:
                                                                        kiteonReadingProseMaxWidth,
                                                                  ),
                                                                  child: SizedBox(
                                                                    width: double
                                                                        .infinity,
                                                                    child:
                                                                        itemWidget,
                                                                  ),
                                                                ),
                                                              )
                                                            : itemWidget;
                                                        return Padding(
                                                          padding:
                                                              const EdgeInsets
                                                                  .only(
                                                                  bottom: 14),
                                                          child: sizedItem,
                                                        );
                                                      },
                                                    ),
                                                  ),
                                                ),
                                              ),
                                              if (!_pinnedToBottom &&
                                                  entries.isNotEmpty)
                                                _buildDraggableJumpOrb(
                                                  context: context,
                                                  entries: entries,
                                                  displayItems: displayItems,
                                                  viewport: viewportConstraints,
                                                ),
                                            ],
                                          ),
                                        );
                                      },
                                    ),
                            ),
                            if (timeline != null &&
                                timeline.pendingPermissions.isNotEmpty)
                              SlideIn(
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxHeight: maxPermHeight,
                                  ),
                                  child: (widget.multiPaneCell &&
                                          timeline.pendingPermissions.length ==
                                              1)
                                      ? InteractionBanner(
                                          key: ValueKey(
                                              'perm_widget_${timeline.pendingPermissions.first.requestId}'),
                                          permission:
                                              timeline.pendingPermissions.first,
                                          strings: s,
                                          busy: _replyingRequestIds.contains(
                                              timeline.pendingPermissions.first
                                                  .requestId),
                                          codeHighlightEnabled:
                                              widget.codeHighlightEnabled,
                                          compactMode: widget.multiPaneCell,
                                          maxCardHeight: widget.multiPaneCell
                                              ? maxPermHeight
                                              : null,
                                          maxDiffHeight: (maxPermHeight -
                                                  (timeline
                                                          .pendingPermissions
                                                          .first
                                                          .options
                                                          .length
                                                          .clamp(1, 3) *
                                                      46.0) -
                                                  132.0)
                                              .clamp(56.0, 200.0),
                                          onOpenFullDiff: (path) =>
                                              _openFullDiff(allDiffs,
                                                  initialPath: path),
                                          onOpenFullPlan: widget.onInspectPlan,
                                          onSelect: (optId) => _replyPermission(
                                            requestId: timeline
                                                .pendingPermissions
                                                .first
                                                .requestId,
                                            outcome: 'selected',
                                            optionId: optId,
                                          ),
                                          onSubmitAnswers: (answers,
                                                  {optionId}) =>
                                              _replyPermission(
                                            requestId: timeline
                                                .pendingPermissions
                                                .first
                                                .requestId,
                                            outcome: 'selected',
                                            optionId: optionId,
                                            answers: answers,
                                          ),
                                          onCancel: () => _replyPermission(
                                            requestId: timeline
                                                .pendingPermissions
                                                .first
                                                .requestId,
                                            outcome: 'cancelled',
                                          ),
                                        )
                                      : SingleChildScrollView(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: timeline
                                                .pendingPermissions
                                                .map(
                                                  (perm) => InteractionBanner(
                                                    key: ValueKey(
                                                        'perm_widget_${perm.requestId}'),
                                                    permission: perm,
                                                    strings: s,
                                                    busy: _replyingRequestIds
                                                        .contains(
                                                            perm.requestId),
                                                    codeHighlightEnabled: widget
                                                        .codeHighlightEnabled,
                                                    compactMode:
                                                        widget.multiPaneCell,
                                                    maxCardHeight: widget
                                                            .multiPaneCell
                                                        ? math.max(
                                                            110.0, maxPermHeight)
                                                        : null,
                                                    maxDiffHeight: (maxPermHeight -
                                                            (perm.options.length
                                                                    .clamp(
                                                                        1, 3) *
                                                                46.0) -
                                                            132.0)
                                                        .clamp(56.0, 200.0),
                                                    onOpenFullDiff: (path) =>
                                                        _openFullDiff(allDiffs,
                                                            initialPath: path),
                                                    onOpenFullPlan:
                                                        widget.onInspectPlan,
                                                    onSelect: (optId) =>
                                                        _replyPermission(
                                                      requestId: perm.requestId,
                                                      outcome: 'selected',
                                                      optionId: optId,
                                                    ),
                                                    onSubmitAnswers: (answers,
                                                            {optionId}) =>
                                                        _replyPermission(
                                                      requestId: perm.requestId,
                                                      outcome: 'selected',
                                                      optionId: optionId,
                                                      answers: answers,
                                                    ),
                                                    onCancel: () =>
                                                        _replyPermission(
                                                      requestId: perm.requestId,
                                                      outcome: 'cancelled',
                                                    ),
                                                  ),
                                                )
                                                .toList(growable: false),
                                          ),
                                        ),
                                ),
                              )
                            else if (unansweredTimelineQuestion != null)
                              SlideIn(
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxHeight: maxPermHeight,
                                  ),
                                  child: SingleChildScrollView(
                                    child: TimelineQuestionBanner(
                                      key: ValueKey(
                                          'timeline_q_${unansweredTimelineQuestion.dismissKey}'),
                                      questionCard: unansweredTimelineQuestion,
                                      strings: s,
                                      busy: _sending,
                                      onSubmitPrompt: (replyText) {
                                        unawaited(
                                          _submitTimelineQuestionReply(
                                            unansweredTimelineQuestion
                                                .dismissKey,
                                            replyText,
                                          ),
                                        );
                                      },
                                      onDismiss: () {
                                        setState(() {
                                          _markTimelineQuestionDismissed(
                                            thread?.threadId,
                                            unansweredTimelineQuestion
                                                .dismissKey,
                                          );
                                        });
                                      },
                                    ),
                                  ),
                                ),
                              ),
                            if (ctrl.sendQueueStore != null &&
                                ctrl.activeHostKey != null &&
                                effectiveTid != null)
                              ListenableBuilder(
                                listenable: ctrl.sendQueueStore!,
                                builder: (context, _) {
                                  final queued = ctrl.sendQueueStore!.itemsFor(
                                      ctrl.activeHostKey!, effectiveTid);
                                  if (queued.isEmpty) {
                                    return const SizedBox.shrink();
                                  }
                                  final boundedHeight = hasQueue
                                      ? maxQueueHeight
                                      : math.min(
                                          148.0,
                                          math.max(
                                              56.0, nonTimelineBudget * 0.28));
                                  return ConstrainedBox(
                                    constraints: BoxConstraints(
                                        maxHeight: boundedHeight),
                                    child: QueueStrip(
                                      items: queued,
                                      autoDrainEnabled: widget.autoDrainQueue,
                                      strings: s,
                                      maxListHeight:
                                          math.max(24.0, boundedHeight - 48.0),
                                      onToggleAutoDrain: () {
                                        widget.onToggleAutoDrain?.call();
                                        if (!widget.autoDrainQueue) {
                                          // Turning auto-drain ON immediately checks whether this thread is idle.
                                          WidgetsBinding.instance
                                              .addPostFrameCallback((_) {
                                            if (mounted) {
                                              unawaited(ctrl.triggerQueueDrain(
                                                  effectiveTid));
                                            }
                                          });
                                        }
                                      },
                                      onEditItem: _editQueuedPrompt,
                                      onRemoveItem: (id) =>
                                          ctrl.sendQueueStore!.remove(id),
                                    ),
                                  );
                                },
                              ),
                            if (!widget.multiPaneCell)
                              ColoredBox(
                                color: composerOuterBg,
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                      maxHeight:
                                          math.max(0.0, composerOuterBudget)),
                                  child: SafeArea(
                                    top: false,
                                    child: SingleChildScrollView(
                                      reverse: true,
                                      child: Center(
                                        heightFactor: 1.0,
                                        child: ConstrainedBox(
                                          constraints: BoxConstraints(
                                            maxWidth: ultraWide
                                                ? kiteonReadingProseMaxWidth
                                                : double.infinity,
                                          ),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                          if (ctrl.supportsCommandsAndContextFor(
                                                  thread) &&
                                              timeline != null &&
                                              timeline.config.availableCommands
                                                  .isNotEmpty)
                                            Padding(
                                              padding:
                                                  const EdgeInsets.fromLTRB(
                                                      12, 4, 12, 0),
                                              child: ValueListenableBuilder<
                                                  TextEditingValue>(
                                                valueListenable:
                                                    widget.promptController,
                                                builder: (context, val, _) {
                                                  final matches =
                                                      filterSlashCommands(
                                                    val.text,
                                                    timeline.config
                                                        .availableCommands,
                                                    cursorOffset: val
                                                            .selection.isValid
                                                        ? val
                                                            .selection.baseOffset
                                                        : null,
                                                  );
                                                  return SlashCommandMenu(
                                                    matches: matches,
                                                    strings: s,
                                                    maxHeight: maxSlashHeight,
                                                    onSelect: (cmd) {
                                                      unawaited(HapticFeedback
                                                          .selectionClick());
                                                      widget.promptController
                                                              .value =
                                                          applySlashCommandSelection(
                                                              widget
                                                                  .promptController
                                                                  .value,
                                                              cmd.name);
                                                      WidgetsBinding.instance
                                                          .addPostFrameCallback(
                                                              (_) {
                                                        if (mounted) {
                                                          _promptFocusNode
                                                              .requestFocus();
                                                        }
                                                      });
                                                    },
                                                  );
                                                },
                                              ),
                                            ),
                                          if (_contextCardOpen &&
                                              timeline != null &&
                                              thread != null)
                                            ComposerContextDetailsCard(
                                              strings: s,
                                              config: timeline.config,
                                              engineId: formatDisplayEngineId(
                                                thread.activeEngineId,
                                                connectorId: thread.connectorId,
                                              ),
                                              workspaceCwd: thread.cwd,
                                              showContextUsage: ctrl
                                                  .supportsCommandsAndContextFor(
                                                      thread),
                                              showModel: ctrl
                                                  .supportsRuntimeControlsFor(
                                                      thread),
                                            ),
                                          if (timeline != null &&
                                              thread != null)
                                            ComposerInfoRow(
                                              strings: s,
                                              connected: ctrl.isConnected,
                                              contextUsed: ctrl
                                                      .supportsCommandsAndContextFor(
                                                          thread)
                                                  ? ctxUsed
                                                  : null,
                                              contextSize: ctrl
                                                      .supportsCommandsAndContextFor(
                                                          thread)
                                                  ? ctxSize
                                                  : null,
                                              modeId: ctrl
                                                      .supportsRuntimeControlsFor(
                                                          thread)
                                                  ? modeId
                                                  : null,
                                              modeLabel: ctrl
                                                      .supportsRuntimeControlsFor(
                                                          thread)
                                                  ? localizedModeLabel
                                                  : null,
                                              onModeTap: ctrl
                                                      .supportsRuntimeControlsFor(
                                                          thread)
                                                  ? () =>
                                                      _openModePicker(thread)
                                                  : null,
                                            ),
                                          UnifiedComposerBar(
                                            controller: widget.promptController,
                                            focusNode: _promptFocusNode,
                                            strings: s,
                                            connected: ctrl.isConnected,
                                            running: isRunning,
                                            sending: _sending || _queueing,
                                            hasAttachments: ctrl
                                                    .supportsImageAttachmentsFor(
                                                        thread) &&
                                                _pendingAttachments.isNotEmpty,
                                            canQueue:
                                                ctrl.sendQueueStore != null,
                                            statusColor:
                                                _composerStatusColor(ctrl, c),
                                            statusProgress: ctrl
                                                    .supportsCommandsAndContextFor(
                                                        thread)
                                                ? contextRatio
                                                : null,
                                            onStatusTap: (timeline != null &&
                                                    thread != null)
                                                ? () => setState(() =>
                                                    _contextCardOpen =
                                                        !_contextCardOpen)
                                                : null,
                                            modelLabel: ctrl
                                                    .supportsRuntimeControlsFor(
                                                        thread)
                                                ? composerModelShortName
                                                : '',
                                            thoughtSubLabel: ctrl
                                                    .supportsRuntimeControlsFor(
                                                        thread)
                                                ? composerThoughtLabel
                                                : null,
                                            modelBrandAsset: ctrl
                                                    .supportsRuntimeControlsFor(
                                                        thread)
                                                ? composerBrandAsset
                                                : null,
                                            onModelTap: (thread != null &&
                                                    ctrl.supportsRuntimeControlsFor(
                                                        thread))
                                                ? () =>
                                                    _openSessionControls(thread)
                                                : null,
                                            attachmentsBar:
                                                _buildPendingAttachmentsBar(c),
                                            onAddTap: (ctrl
                                                        .supportsImageAttachmentsFor(
                                                            thread) ||
                                                    ctrl
                                                        .supportsCommandsAndContextFor(
                                                            thread))
                                                ? _showAddSheet
                                                : null,
                                            onSend: () => unawaited(
                                                _submitPrompt(widget
                                                    .promptController.text)),
                                            onQueue: () => unawaited(
                                                _queueCurrentPrompt(widget
                                                    .promptController.text)),
                                            onStop: () =>
                                                ctrl.cancelTurn(effectiveTid),
                                          ),
                                        ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      if (_tabDropdownOpen && activeWorkspace != null)
                        WorkspaceTabDropdownPanel(
                          workspace: activeWorkspace,
                          tabs: workspaceTabs,
                          activeThreadId: thread?.threadId,
                          maxHeight: dropdownMaxHeight,
                          canMutate: ctrl.isConnected && !ctrl.isBusy,
                          unreadThreadIds: ctrl.unreadThreadIds,
                          strings: s,
                          now: widget.now,
                          onDismiss: () =>
                              setState(() => _setTabDropdownOpen(false)),
                          onSelectTab: (tid) {
                            setState(() => _setTabDropdownOpen(false));
                            unawaited(ctrl.selectThread(tid));
                          },
                          onCreateTab: () {
                            setState(() => _setTabDropdownOpen(false));
                            widget.onCreateTabInWorkspace
                                ?.call(activeWorkspace);
                          },
                          onRenameTab: widget.onRenameThread,
                          onDeleteTab: widget.onDeleteThread,
                          useArchiveSemantics: ctrl.usesArchiveDeleteSemantics,
                          onRenameWorkspace: widget.onRenameWorkspace != null
                              ? () {
                                  setState(() => _setTabDropdownOpen(false));
                                  widget.onRenameWorkspace
                                      ?.call(activeWorkspace);
                                }
                              : null,
                          onArchiveWorkspace: widget.onArchiveWorkspace != null
                              ? () {
                                  setState(() => _setTabDropdownOpen(false));
                                  widget.onArchiveWorkspace
                                      ?.call(activeWorkspace);
                                }
                              : null,
                        ),
                    ],
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }

  GlobalKey _resolveEntryKey(TimelineEntry entry, int index) =>
      _entryKeys.putIfAbsent(_entryKeyId(entry, index), () => GlobalKey());

  Widget _buildCompactMultiPaneHeader({
    required BuildContext context,
    required AppColors c,
    required KiteonStrings s,
    required String headerTitle,
    required bool isRunning,
    required bool isWaitingPerm,
    required bool isError,
    required List<DiffContent> allDiffs,
  }) {
    final idx = widget.paneIndex ?? 0;
    final focused = widget.isFocusedPane;
    return DecoratedBox(
      key: Key('multi_pane_cell_header_$idx'),
      decoration: BoxDecoration(
        color: focused
            ? c.brandAccent.withValues(alpha: AppAlpha.faint)
            : c.header,
        border: Border(
          bottom: BorderSide(
            color: focused
                ? c.brandAccent.withValues(alpha: 0.45)
                : c.border,
          ),
        ),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          child: Row(
            children: [
              Container(
                width: 18,
                height: 18,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: focused ? c.brandAccent : c.surface,
                  borderRadius: BorderRadius.circular(4),
                  border: focused ? null : Border.all(color: c.border),
                ),
                child: Text(
                  '${idx + 1}',
                  textScaler: const TextScaler.linear(1.0),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: focused ? c.onBrandAccent : c.foregroundSubtle,
                  ),
                ),
              ),
              const SizedBox(width: 5),
              if (isWaitingPerm) ...[
                Icon(Icons.front_hand_outlined,
                    size: 13, color: c.interactionAskForeground),
                const SizedBox(width: 4),
              ] else if (isRunning) ...[
                RunningPulseDot(color: c.running, size: 7),
                const SizedBox(width: 4),
              ] else if (isError) ...[
                Icon(Icons.error_outline, size: 13, color: c.destructive),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: focused ? widget.onSwapThread : null,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
                    child: Text(
                      headerTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textScaler: MediaQuery.textScalerOf(context)
                          .clamp(maxScaleFactor: 1.35),
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight:
                            focused ? FontWeight.w700 : FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                  ),
                ),
              ),
              if (widget.onSwapThread != null)
                IconButton(
                  key: Key('pane_swap_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneSwapThreadTooltip,
                  icon: Icon(
                    Icons.unfold_more,
                    size: 16,
                    color: c.foregroundSubtle,
                  ),
                  onPressed: widget.onSwapThread,
                ),
              if (allDiffs.isNotEmpty)
                IconButton(
                  key: Key('pane_diff_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.fullDiffTitle,
                  icon: Icon(Icons.difference_outlined,
                      size: 16, color: c.foregroundSubtle),
                  onPressed: () => _openFullDiff(allDiffs),
                ),
              if (widget.onToggleMaximize != null)
                IconButton(
                  key: Key('pane_maximize_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneMaximizeTooltip,
                  icon: Icon(Icons.open_in_full,
                      size: 15, color: c.foregroundSubtle),
                  onPressed: widget.onToggleMaximize,
                ),
              if (widget.onClosePane != null) ...[
                if (widget.onToggleMaximize != null)
                  Container(
                    width: 1,
                    height: 14,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    color: c.border,
                  ),
                IconButton(
                  key: Key('pane_close_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneClosePaneTooltip,
                  icon: Icon(Icons.close, size: 16, color: c.foregroundSubtlest),
                  onPressed: widget.onClosePane,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  ({TimelineEntry entry, bool turnRunning})? _resolveLiveSubagent(
      TimelineEntry snapshot) {
    final timeline = _effectiveTimeline;
    final thread = _effectiveThread;
    if (timeline == null) return null;
    final effectiveStatus =
        !timeline.isCachedPreview ? timeline.status : thread?.status;
    final turnRunning = effectiveStatus == 'running' &&
        !timeline.isCachedPreview &&
        timeline.pendingPermissions.isEmpty;
    final targetSubId = snapshot.subagent?.id;
    for (var i = timeline.entries.length - 1; i >= 0; i--) {
      final e = timeline.entries[i];
      if (e.kind != TimelineEntryKind.toolCall) continue;
      if (e.id == snapshot.id &&
          (e.seq == snapshot.seq ||
              targetSubId == null ||
              e.subagent?.id == targetSubId)) {
        return (entry: e, turnRunning: turnRunning);
      }
      if (targetSubId != null &&
          targetSubId.isNotEmpty &&
          e.subagent?.id == targetSubId) {
        return (entry: e, turnRunning: turnRunning);
      }
    }
    return null;
  }

  Widget _buildDisplayItem({
    required ConversationDisplayItem displayItem,
    required Set<int> matchIndexSet,
    required int activeEntryIdx,
    required bool activeMatchInThought,
    required List<DiffContent> allDiffs,
  }) {
    final s = widget.strings;
    switch (displayItem) {
      case SegmentDividerDisplayItem(:final item):
        return KeyedSubtree(
          key: _resolveEntryKey(item.entry, item.index),
          child: InlineSegmentDivider(entry: item.entry, strings: s),
        );

      case UserMessageDisplayItem(:final item):
        return KeyedSubtree(
          key: _resolveEntryKey(item.entry, item.index),
          child: LightAnchorUserBubble(
            entry: item.entry,
            isMatched: matchIndexSet.contains(item.index),
            isActiveMatch: item.index == activeEntryIdx,
            formatBytes: _formatBytesLabel,
            onLongPress: item.entry.text.trim().isNotEmpty
                ? () => _showUserMessageActions(item.entry.text)
                : null,
          ),
        );

      case TurnWorkDisplayItem():
        final turnKey = displayItem.turnKey;
        return TurnWorkSection(
          key: ValueKey('turn_section_${_trackedThreadId ?? ''}_$turnKey'),
          turn: displayItem,
          strings: s,
          codeHighlightEnabled: widget.codeHighlightEnabled,
          toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
          groupConsecutiveTools: widget.groupConsecutiveTools,
          groupFailedTools: widget.groupFailedTools,
          allDiffs: allDiffs,
          matchedEntryIndices: matchIndexSet,
          activeSearchEntryIdx: activeEntryIdx,
          activeMatchInThought: activeMatchInThought,
          entryKeyResolver: _resolveEntryKey,
          cachedDiffTotals: _cachedDiffTotals,
          locationsFilter: filterLocationsNotCoveredByDiffs,
          manualTurnOpen: _turnOpenMap[turnKey],
          liveCollapsed: _turnLiveCollapsedMap[turnKey] ?? false,
          toolOpenMap: _toolOpenMap,
          toolGroupOpenMap: _toolGroupOpenMap,
          reasoningOpenMap: _reasoningOpenMap,
          onToggleTurn: (
              {required bool isRunning, required bool nextExpanded}) {
            setState(() {
              if (isRunning) {
                final collapsed = !nextExpanded;
                _turnLiveCollapsedMap[turnKey] = collapsed;
                if (collapsed) {
                  _turnManualLiveCollapsedKeys.add(turnKey);
                } else {
                  _turnManualLiveCollapsedKeys.remove(turnKey);
                }
              } else {
                _turnOpenMap[turnKey] = nextExpanded;
              }
            });
          },
          onTurnCompleted: () {
            if (!mounted) return;
            final manuallyCollapsed =
                _turnManualLiveCollapsedKeys.remove(turnKey);
            final liveCollapsed = _turnLiveCollapsedMap.remove(turnKey);
            if (manuallyCollapsed) {
              setState(() => _turnOpenMap[turnKey] = false);
            } else if (liveCollapsed != null) {
              setState(() => _turnOpenMap[turnKey] = !liveCollapsed);
            }
          },
          onToggleTool: (toolStateKey, nextOpen) =>
              setState(() => _toolOpenMap[toolStateKey] = nextOpen),
          onToggleToolGroup: (groupStateKey, nextOpen) =>
              setState(() => _toolGroupOpenMap[groupStateKey] = nextOpen),
          onToggleReasoning: (entryKey, nextOpen) =>
              setState(() => _reasoningOpenMap[entryKey] = nextOpen),
          onOpenFullDiff: (path) => _openFullDiff(allDiffs, initialPath: path),
          onCopyReply: (text) {
            Clipboard.setData(ClipboardData(text: text))
                .catchError((Object _) {});
            _showNotice(s.replyCopied);
          },
          searchDismissedKeys: _searchDismissedKeys,
          onDismissSearchReveal: (key) =>
              setState(() => _searchDismissedKeys.add(key)),
          subagentLiveListenable: widget.controller,
          subagentLiveResolver: _resolveLiveSubagent,
          onOpenSubagentDetail: widget.onInspectSubagent != null
              ? (entry,
                  {required badge,
                  required headline,
                  required running,
                  required failed}) {
                  widget.onInspectSubagent!(entry);
                }
              : null,
        );
    }
  }
}

class _ConversationLoadingSkeleton extends StatelessWidget {
  const _ConversationLoadingSkeleton({required this.strings});

  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget bar({double widthFactor = 1.0, double height = 12}) =>
        FractionallySizedBox(
          widthFactor: widthFactor,
          alignment: Alignment.centerLeft,
          child: Container(
            height: height,
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: c.borderFaint),
            ),
          ),
        );

    return SingleChildScrollView(
      key: const Key('conversation_loading_skeleton'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  valueColor: AlwaysStoppedAnimation<Color>(c.foregroundSubtle),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  strings.loadingConversation,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: AppType.uiXs, color: c.foregroundSubtle),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Align(
            alignment: Alignment.centerRight,
            child: FractionallySizedBox(
              widthFactor: 0.66,
              alignment: Alignment.centerRight,
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.card,
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  border: Border.all(color: c.borderFaint),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    bar(widthFactor: 0.85, height: 11),
                    const SizedBox(height: 8),
                    bar(widthFactor: 0.55, height: 11),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 18),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              bar(widthFactor: 0.38, height: 10),
              const SizedBox(height: 10),
              bar(height: 12),
              const SizedBox(height: 8),
              bar(height: 12),
              const SizedBox(height: 8),
              bar(widthFactor: 0.72, height: 12),
            ],
          ),
          const SizedBox(height: 22),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              bar(height: 12),
              const SizedBox(height: 8),
              bar(widthFactor: 0.58, height: 12),
            ],
          ),
        ],
      ),
    );
  }
}

class _WorkingIndicatorRow extends StatelessWidget {
  const _WorkingIndicatorRow({required this.strings});

  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      key: const Key('agent_working_indicator'),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
      child: Row(
        children: [
          RunningPulseDot(color: c.running, size: 13),
          const SizedBox(width: 7),
          Expanded(
            child: ShimmerText(
              text: strings.agentWorkingHint,
              maxLines: 1,
              style: TextStyle(
                  fontSize: AppType.uiBase,
                  fontWeight: FontWeight.w500,
                  color: c.running),
            ),
          ),
        ],
      ),
    );
  }
}

class _LoadOlderHistoryRow extends StatelessWidget {
  const _LoadOlderHistoryRow({
    required this.loading,
    required this.enabled,
    required this.strings,
    required this.onTap,
  });

  final bool loading;
  final bool enabled;
  final KiteonStrings strings;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final interactive = !loading && enabled;
    final label =
        loading ? strings.loadingEarlierMessages : strings.loadEarlierMessages;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Center(
        child: Semantics(
          button: true,
          enabled: interactive,
          label: label,
          child: Opacity(
            opacity: enabled || loading ? 1.0 : 0.5,
            child: Material(
              color: c.surface,
              shape: StadiumBorder(side: BorderSide(color: c.borderFaint)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const Key('load_older_history_btn'),
                onTap: interactive ? onTap : null,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 36),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (loading)
                          SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.6,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                  c.foregroundSubtle),
                            ),
                          )
                        else
                          Icon(
                            Icons.history_rounded,
                            size: 14,
                            color: c.foregroundSubtle,
                          ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w500,
                              color: c.foregroundSubtle,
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
      ),
    );
  }
}

class _EmptyThreadStarter extends StatelessWidget {
  const _EmptyThreadStarter({
    required this.thread,
    required this.commands,
    required this.strings,
    required this.onSelectCommand,
  });

  final ThreadSummary thread;
  final List<SlashCommandInfo> commands;
  final KiteonStrings strings;
  final ValueChanged<SlashCommandInfo> onSelectCommand;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visibleCommands = <SlashCommandInfo>[];
    final seen = <String>{};
    for (final cmd in commands) {
      final clean = cmd.name.trim();
      if (clean.isEmpty || !seen.add(clean.toLowerCase())) continue;
      visibleCommands.add(cmd);
      if (visibleCommands.length >= 4) break;
    }

    return Center(
      child: Container(
        key: const Key('empty_thread_starter'),
        margin: const EdgeInsets.only(top: 18),
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: c.borderFaint),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.terminal_outlined,
                    size: 18, color: c.brandAccentBright),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    strings.emptyThreadTitle,
                    style: const TextStyle(
                        fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              thread.cwd,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: c.foregroundSubtlest),
            ),
            const SizedBox(height: 8),
            Text(
              strings.emptyThreadHint,
              style:
                  TextStyle(fontSize: AppType.uiSm, color: c.foregroundSubtle),
            ),
            if (visibleCommands.isNotEmpty) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final cmd in visibleCommands)
                    ActionChip(
                      key: Key('starter_cmd_${cmd.name.trim()}'),
                      visualDensity: VisualDensity.compact,
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 200),
                        child: Text(
                          '/${cmd.name.trim()}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                            color: c.brandAccentBright,
                          ),
                        ),
                      ),
                      onPressed: () => onSelectCommand(cmd),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EngineHandoffSheet extends StatefulWidget {
  const _EngineHandoffSheet({
    required this.controller,
    required this.thread,
    required this.currentEngineId,
    required this.strings,
  });

  final SessionController controller;
  final ThreadSummary thread;
  final String currentEngineId;
  final KiteonStrings strings;

  @override
  State<_EngineHandoffSheet> createState() => _EngineHandoffSheetState();
}

class _EngineHandoffSheetState extends State<_EngineHandoffSheet> {
  final TextEditingController _noteController = TextEditingController();
  final TextEditingController _modelFilterController = TextEditingController();
  String _modelFilter = '';
  String? _selectedEngineId;
  final Map<String, String?> _selectedModelByEngine = {};
  bool _includeContext = true;
  bool _refreshingModels = false;

  @override
  void initState() {
    super.initState();
    for (final eng in widget.controller.enginesForThread(widget.thread)) {
      _selectedModelByEngine[eng.id] = eng.preferredModelId;
      if (_selectedEngineId == null && eng.id != widget.currentEngineId) {
        _selectedEngineId = eng.id;
      }
    }
  }

  @override
  void dispose() {
    _noteController.dispose();
    _modelFilterController.dispose();
    super.dispose();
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

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final maxSheetHeight = MediaQuery.sizeOf(context).height * 0.85;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final engines = widget.controller.enginesForThread(widget.thread);
        final targetEng = _selectedEngineId != null
            ? engines.where((e) => e.id == _selectedEngineId).firstOrNull
            : null;
        final effectiveModelId = _effectiveModelFor(targetEng);

        return Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.switchEngineTitle,
                              style: const TextStyle(
                                  fontSize: AppType.uiLg,
                                  fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              s.switchEngineSubtitle,
                              style: TextStyle(
                                  fontSize: AppType.uiSm,
                                  color: c.foregroundSubtle),
                            ),
                            const SizedBox(height: 12),
                            WideTwoColumnGrid(
                              key: const Key('handoff_engines_grid'),
                              rowSpacing: 6,
                              children: [
                                for (final eng in engines)
                                  Builder(
                                    builder: (context) {
                                      final isCurrent =
                                          eng.id == widget.currentEngineId;
                                      final isSelected =
                                          _selectedEngineId == eng.id;
                                      return Material(
                                        color:
                                            isSelected ? c.selected : c.surface,
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(AppRadius.sm),
                                          side: BorderSide(
                                              color: isSelected
                                                  ? c.brandAccent
                                                  : c.borderFaint),
                                        ),
                                        child: InkWell(
                                          key: Key('handoff_engine_${eng.id}'),
                                          borderRadius:
                                              BorderRadius.circular(AppRadius.sm),
                                          onTap: isCurrent
                                              ? null
                                              : () {
                                                  _modelFilterController.clear();
                                                  setState(() {
                                                    _selectedEngineId = eng.id;
                                                    _modelFilter = '';
                                                    _selectedModelByEngine
                                                        .putIfAbsent(
                                                      eng.id,
                                                      () => eng.preferredModelId,
                                                    );
                                                  });
                                                },
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 12, vertical: 10),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  isCurrent
                                                      ? Icons.check_circle_outline
                                                      : (isSelected
                                                          ? Icons
                                                              .radio_button_checked
                                                          : Icons
                                                              .radio_button_off),
                                                  size: 18,
                                                  color: isCurrent
                                                      ? c.foregroundSubtlest
                                                      : (isSelected
                                                          ? c.brandAccentBright
                                                          : c.foregroundSubtle),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment.start,
                                                    children: [
                                                      Text(
                                                        eng.name,
                                                        maxLines: 1,
                                                        overflow:
                                                            TextOverflow.ellipsis,
                                                        style: TextStyle(
                                                          fontSize:
                                                              AppType.uiBase,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: isCurrent
                                                              ? c.foregroundSubtle
                                                              : c.foreground,
                                                        ),
                                                      ),
                                                      Text(
                                                        [
                                                          formatDisplayEngineId(
                                                            eng.id,
                                                            connectorId:
                                                                eng.connectorId,
                                                          ),
                                                          if (eng.verificationTier !=
                                                              null)
                                                            s.verificationTierLabel(
                                                                eng.verificationTier!),
                                                          if (eng.capabilities
                                                                  ?.supportsImages ==
                                                              false)
                                                            s.engineTextOnlyTag,
                                                        ].join(' · '),
                                                        maxLines: 2,
                                                        overflow:
                                                            TextOverflow.ellipsis,
                                                        style: TextStyle(
                                                          fontSize: AppType.uiXs,
                                                          fontFamily: 'monospace',
                                                          color: c
                                                              .foregroundSubtlest,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                if (isCurrent)
                                                  Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                        horizontal: 7,
                                                        vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: c.card,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              AppRadius.pill),
                                                      border: Border.all(
                                                          color: c.border),
                                                    ),
                                                    child: Text(
                                                      s.activeHostBadge,
                                                      style: TextStyle(
                                                          fontSize: AppType.uiXs,
                                                          color:
                                                              c.foregroundSubtle),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                              ],
                            ),
                            if (targetEng != null) ...[
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      s.targetModelLabel,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                  if (widget.controller.isConnected)
                                    SizedBox(
                                      width: 32,
                                      height: 32,
                                      child: _refreshingModels
                                          ? Padding(
                                              padding: const EdgeInsets.all(7),
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.5,
                                                color: c.brandAccentBright,
                                              ),
                                            )
                                          : IconButton(
                                              key: const Key(
                                                  'handoff_refresh_models_btn'),
                                              padding: EdgeInsets.zero,
                                              visualDensity:
                                                  VisualDensity.compact,
                                              tooltip: s.refreshModelsTooltip,
                                              icon: Icon(Icons.refresh,
                                                  size: 16,
                                                  color: c.foregroundSubtle),
                                              onPressed: () => unawaited(
                                                  _refreshModelsFor(
                                                      targetEng.id)),
                                            ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              if (targetEng.models.length > 8) ...[
                                TextField(
                                  key: const Key('handoff_model_filter_field'),
                                  controller: _modelFilterController,
                                  onChanged: (v) =>
                                      setState(() => _modelFilter = v),
                                  style: const TextStyle(
                                      fontSize: AppType.uiCaption),
                                  decoration: InputDecoration(
                                    hintText: s.filterModelsHint,
                                    isDense: true,
                                    prefixIcon: Icon(Icons.search,
                                        size: 16, color: c.foregroundSubtlest),
                                    prefixIconConstraints: const BoxConstraints(
                                        minWidth: 32, minHeight: 32),
                                    suffixIcon: _modelFilter.isNotEmpty
                                        ? IconButton(
                                            padding: EdgeInsets.zero,
                                            visualDensity:
                                                VisualDensity.compact,
                                            tooltip: s.close,
                                            icon: Icon(Icons.close,
                                                size: 15,
                                                color: c.foregroundSubtlest),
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
                              if (targetEng.models.isNotEmpty)
                                Builder(
                                  builder: (context) {
                                    final needle = targetEng.models.length > 8
                                        ? _modelFilter.trim().toLowerCase()
                                        : '';
                                    final visibleModels = needle.isEmpty
                                        ? targetEng.models
                                        : targetEng.models
                                            .where(
                                              (m) =>
                                                  m.name
                                                      .toLowerCase()
                                                      .contains(needle) ||
                                                  m.value
                                                      .toLowerCase()
                                                      .contains(needle),
                                            )
                                            .toList(growable: false);
                                    if (visibleModels.isEmpty) {
                                      return Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 6),
                                        child: Text(
                                          s.noMatchingModels,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtlest),
                                        ),
                                      );
                                    }
                                    return ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxHeight: 210),
                                      child: SingleChildScrollView(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final m in visibleModels)
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                    bottom: 5),
                                                child: Material(
                                                  color: effectiveModelId ==
                                                          m.value
                                                      ? c.selected
                                                      : c.surface,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            AppRadius.sm),
                                                    side: BorderSide(
                                                      color: effectiveModelId ==
                                                              m.value
                                                          ? c.brandAccent
                                                          : c.borderFaint,
                                                    ),
                                                  ),
                                                  child: InkWell(
                                                    key: Key(
                                                        'handoff_model_${m.value}'),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            AppRadius.sm),
                                                    onTap: () => setState(
                                                      () =>
                                                          _selectedModelByEngine[
                                                                  targetEng
                                                                      .id] =
                                                              m.value,
                                                    ),
                                                    child: Padding(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 10,
                                                          vertical: 8),
                                                      child: Row(
                                                        children: [
                                                          Icon(
                                                            effectiveModelId ==
                                                                    m.value
                                                                ? Icons
                                                                    .radio_button_checked
                                                                : Icons
                                                                    .radio_button_off,
                                                            size: 16,
                                                            color: effectiveModelId ==
                                                                    m.value
                                                                ? c.brandAccentBright
                                                                : c.foregroundSubtle,
                                                          ),
                                                          const SizedBox(
                                                              width: 8),
                                                          Expanded(
                                                            child: Column(
                                                              crossAxisAlignment:
                                                                  CrossAxisAlignment
                                                                      .start,
                                                              children: [
                                                                Text(
                                                                  m.name,
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style:
                                                                      TextStyle(
                                                                    fontSize:
                                                                        AppType
                                                                            .uiSm,
                                                                    fontWeight: effectiveModelId ==
                                                                            m
                                                                                .value
                                                                        ? FontWeight
                                                                            .w600
                                                                        : FontWeight
                                                                            .w500,
                                                                    color: c
                                                                        .foreground,
                                                                  ),
                                                                ),
                                                                if (m.name !=
                                                                    m.value)
                                                                  Text(
                                                                    m.value,
                                                                    maxLines: 1,
                                                                    overflow:
                                                                        TextOverflow
                                                                            .ellipsis,
                                                                    style:
                                                                        TextStyle(
                                                                      fontSize:
                                                                          AppType
                                                                              .uiXs,
                                                                      fontFamily:
                                                                          'monospace',
                                                                      color: c
                                                                          .foregroundSubtlest,
                                                                    ),
                                                                  ),
                                                              ],
                                                            ),
                                                          ),
                                                          if (targetEng
                                                                  .lastModelId ==
                                                              m.value)
                                                            Container(
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration:
                                                                  BoxDecoration(
                                                                color: c.card,
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                        AppRadius
                                                                            .pill),
                                                                border: Border.all(
                                                                    color: c
                                                                        .border),
                                                              ),
                                                              child: Text(
                                                                s.lastUsedModelTag,
                                                                style:
                                                                    TextStyle(
                                                                  fontSize:
                                                                      AppType
                                                                          .uiXs,
                                                                  color: c
                                                                      .foregroundSubtle,
                                                                ),
                                                              ),
                                                            )
                                                          else if (targetEng
                                                                  .defaultModelId ==
                                                              m.value)
                                                            Container(
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration:
                                                                  BoxDecoration(
                                                                color: c.card,
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                        AppRadius
                                                                            .pill),
                                                                border: Border.all(
                                                                    color: c
                                                                        .border),
                                                              ),
                                                              child: Text(
                                                                s.defaultEngineTag,
                                                                style:
                                                                    TextStyle(
                                                                  fontSize:
                                                                      AppType
                                                                          .uiXs,
                                                                  color: c
                                                                      .foregroundSubtlest,
                                                                ),
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                )
                              else
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: c.surface,
                                    borderRadius:
                                        BorderRadius.circular(AppRadius.sm),
                                    border: Border.all(color: c.borderFaint),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          s.engineDefaultModelFallback,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtle),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      TextButton(
                                        key: const Key(
                                            'handoff_fetch_models_btn'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 8),
                                          minimumSize: const Size(0, 32),
                                        ),
                                        onPressed: (_refreshingModels ||
                                                !widget.controller.isConnected)
                                            ? null
                                            : () => unawaited(_refreshModelsFor(
                                                targetEng.id)),
                                        child: Text(
                                          s.fetchModelsAction,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.brandAccentBright),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            const SizedBox(height: 6),
                            SwitchListTile.adaptive(
                              key: const Key('handoff_context_switch'),
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              title: Text(
                                s.includeHandoffContextLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                s.includeHandoffContextSub,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle),
                              ),
                              value: _includeContext,
                              onChanged: (v) =>
                                  setState(() => _includeContext = v),
                            ),
                            if (_includeContext) ...[
                              const SizedBox(height: 6),
                              TextField(
                                key: const Key('handoff_note_field'),
                                controller: _noteController,
                                maxLength: 500,
                                minLines: 1,
                                maxLines: 2,
                                style: const TextStyle(
                                    fontSize: AppType.mobileInputSafe),
                                decoration: InputDecoration(
                                  labelText: s.handoffNoteLabel,
                                  hintText: s.handoffNoteHint,
                                  counterText: '',
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: Text(s.cancel),
                          ),
                          FilledButton.icon(
                            key: const Key('confirm_handoff_btn'),
                            onPressed: (!widget.controller.isConnected ||
                                    targetEng == null ||
                                    targetEng.id == widget.currentEngineId)
                                ? null
                                : () => Navigator.of(context).pop(
                                      (
                                        engineId: targetEng.id,
                                        modelId: effectiveModelId,
                                        includeHandoffContext: _includeContext,
                                        handoffNote: _includeContext
                                            ? _noteController.text.trim()
                                            : '',
                                      ),
                                    ),
                            icon: const Icon(Icons.swap_horiz, size: 17),
                            label: Text(s.switchEngineAction),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
