import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/send_queue_store.dart';
import '../state/session_controller.dart';
import 'brand_logo.dart';
import 'conversation_composer.dart';
import 'conversation_search.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_widgets.dart';
import 'diff_viewer_page.dart';
import 'image_annotator_page.dart';
import 'inline_diff_preview.dart';
import 'motion.dart';
import 'queue_strip.dart';
import 'session_controls_sheet.dart';
import 'slash_command_menu.dart';
import 'task_home_model.dart';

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
  if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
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

bool _isRootedLocationPath(String norm) => norm.startsWith('/') || RegExp(r'^[a-z]:/').hasMatch(norm);

/// Returns [locations] not already represented by a file header in [diffs].
/// Suffix matching is restricted to absolute-vs-relative pairs so distinct
/// sibling files sharing a filename are never hidden.
List<String> filterLocationsNotCoveredByDiffs(List<String> locations, List<DiffContent> diffs) {
  if (locations.isEmpty) return const [];
  if (diffs.isEmpty) return locations;
  final diffPaths = diffs.map((d) => _normLocationPath(d.path)).where((p) => p.isNotEmpty).toList(growable: false);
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
    this.autoDrainQueue = true,
    this.onToggleAutoDrain,
    this.onPickImage,
    this.onRenameThread,
    this.onDeleteThread,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final bool showBackButton;
  final String? hostLabel;
  final bool codeHighlightEnabled;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final ImagePickerCallback? onPickImage;
  final ValueChanged<ThreadSummary>? onRenameThread;
  final ValueChanged<ThreadSummary>? onDeleteThread;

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
  bool _restoringDraft = false;
  final List<_PendingAttachment> _pendingAttachments = [];
  final Set<String> _replyingRequestIds = {};
  final Map<String, bool> _turnOpenMap = {};
  final Map<String, bool> _turnLiveCollapsedMap = {};
  final Set<String> _turnManualLiveCollapsedKeys = {};
  final Map<String, bool> _toolOpenMap = {};
  final Map<String, bool> _toolGroupOpenMap = {};
  final Map<String, bool> _reasoningOpenMap = {};
  Timer? _searchRefineTimer;

  static const double _orbSize = 40.0;
  static const double _orbMargin = 12.0;

  bool _searchOpen = false;
  bool _useRegex = false;
  String _searchQuery = '';
  int _activeMatchPos = 0;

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
  String? _trackedThreadId;
  int _trackedSeq = 0;
  final Map<String, GlobalKey> _entryKeys = {};
  final Map<String, ({int sig, int add, int del})> _diffTotalsCache = {};

  List<TimelineEntry>? _cachedSearchEntries;
  int _cachedSearchSeq = -1;
  int _cachedSearchLen = -1;
  String _cachedSearchQuery = '';
  bool _cachedSearchUseRegex = false;
  TimelineSearchResult _cachedSearchResult =
      const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
  Set<int> _cachedMatchIndexSet = const <int>{};

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    widget.promptController.addListener(_onPromptChanged);
    _trackedThreadId = widget.controller.selectedThreadId;
    _trackedSeq = widget.controller.activeTimeline?.lastSeq ?? 0;
    _restoreDraftForThread(_trackedThreadId);
  }

  @override
  void didUpdateWidget(covariant ConversationPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.promptController != widget.promptController) {
      oldWidget.promptController.removeListener(_onPromptChanged);
      widget.promptController.addListener(_onPromptChanged);
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      final nextThreadId = widget.controller.selectedThreadId;
      final nextSeq = widget.controller.activeTimeline?.lastSeq ?? 0;
      if (nextThreadId != _trackedThreadId) {
        _resetThreadViewState(nextThreadId, nextSeq);
      } else {
        _trackedSeq = nextSeq;
      }
    }
  }

  @override
  void dispose() {
    _searchRefineTimer?.cancel();
    widget.promptController.removeListener(_onPromptChanged);
    widget.controller.removeListener(_onControllerChanged);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    _promptFocusNode.dispose();
    super.dispose();
  }

  void _onPromptChanged() {
    if (_restoringDraft) return;
    final hostKey = widget.controller.activeHostKey;
    final threadId = widget.controller.selectedThreadId;
    if (hostKey == null || threadId == null) return;
    widget.controller.draftStore?.setDraft(hostKey, threadId, widget.promptController.text);
  }

  void _restoreDraftForThread(String? threadId) {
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
    _cachedSearchEntries = null;
    _cachedSearchSeq = -1;
    _cachedSearchLen = -1;
    _cachedSearchQuery = '';
    _cachedSearchResult = const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
    _cachedMatchIndexSet = const <int>{};
  }

  void _resetThreadViewState(String? threadId, int seq) {
    _trackedThreadId = threadId;
    _trackedSeq = seq;
    _searchOpen = false;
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
    _pendingAttachments.clear();
    _entryKeys.clear();
    _diffTotalsCache.clear();
    _invalidateSearchCache();
    _pinnedToBottom = true;
    // Restore prompt draft synchronously before any IME/user edit can land on the new thread
    _restoreDraftForThread(threadId);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrollToBottom(animate: false);
    });
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final threadId = widget.controller.selectedThreadId;
    final seq = widget.controller.activeTimeline?.lastSeq ?? 0;
    if (threadId != _trackedThreadId) {
      setState(() => _resetThreadViewState(threadId, seq));
      return;
    }
    if (seq > _trackedSeq) {
      _trackedSeq = seq;
      if (_pinnedToBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pinnedToBottom) _scrollToBottom(animate: true);
        });
      }
    }
  }

  ({TimelineSearchResult result, Set<int> indexSet}) _memoizedSearch(
    List<TimelineEntry> entries,
    int timelineSeq,
  ) {
    if (!_searchOpen || _searchQuery.trim().isEmpty) {
      return (
        result: const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0),
        indexSet: const <int>{},
      );
    }
    if (identical(_cachedSearchEntries, entries) &&
        _cachedSearchSeq == timelineSeq &&
        _cachedSearchLen == entries.length &&
        _cachedSearchQuery == _searchQuery &&
        _cachedSearchUseRegex == _useRegex) {
      return (result: _cachedSearchResult, indexSet: _cachedMatchIndexSet);
    }
    final res = searchTimelineEntries(entries, _searchQuery, useRegex: _useRegex);
    _cachedSearchEntries = entries;
    _cachedSearchSeq = timelineSeq;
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
    final totals = entry.diffs.fold<({int add, int del})>((add: 0, del: 0), (acc, d) {
      final u = computeUnifiedDiff(d.oldText, d.newText);
      return (add: acc.add + u.additions, del: acc.del + u.deletions);
    });
    if (_diffTotalsCache.length >= 256) {
      _diffTotalsCache.remove(_diffTotalsCache.keys.first);
    }
    _diffTotalsCache[cacheKey] = (sig: sig, add: totals.add, del: totals.del);
    return totals;
  }

  String _entryKeyId(TimelineEntry entry, int index) => '${entry.kind.name}:${entry.id}:$index';

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final atBottom = (pos.maxScrollExtent - pos.pixels) <= 80.0;
    // Never unpin purely from streaming growth mid-programmatic scroll animation.
    if (!atBottom && _animatingToBottom) return;
    if (atBottom != _pinnedToBottom) {
      setState(() => _pinnedToBottom = atBottom);
    }
  }

  void _scrollToBottom({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    final target = _scrollController.position.maxScrollExtent;
    if (animate && !MediaQuery.disableAnimationsOf(context)) {
      _animatingToBottom = true;
      unawaited(
        _scrollController
            .animateTo(
              target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            )
            .catchError((Object _) {})
            .whenComplete(() => _animatingToBottom = false),
      );
    } else {
      _scrollController.jumpTo(target);
    }
  }

  List<DiffContent> _collectThreadDiffs(ThreadTimelineState? timeline) {
    if (timeline == null) return const [];
    final out = <DiffContent>[];
    for (final e in timeline.entries) {
      if (e.diffs.isNotEmpty) out.addAll(e.diffs);
    }
    for (final p in timeline.pendingPermissions) {
      if (p.diffs.isNotEmpty) out.addAll(p.diffs);
    }
    return out;
  }

  void _openFullDiff(List<DiffContent> diffs, {String? initialPath}) {
    FocusManager.instance.primaryFocus?.unfocus();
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
    if (!ctrl.isConnected || ctrl.availableEngines.length < 2) return;
    final origHostKey = ctrl.activeHostKey;
    final origThreadId = thread.threadId;
    final res = await showModalBottomSheet<
        ({String engineId, String? modelId, bool includeHandoffContext, String handoffNote})>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _EngineHandoffSheet(
        controller: ctrl,
        currentEngineId: thread.activeEngineId,
        strings: widget.strings,
      ),
    );
    if (!mounted ||
        res == null ||
        ctrl.activeHostKey != origHostKey ||
        ctrl.selectedThreadId != origThreadId) {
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
          final live = widget.controller.activeThread;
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
    final s = widget.strings;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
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
                style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  AddActionTile(
                    key: const Key('attach_image_btn'),
                    icon: Icons.photo_library_outlined,
                    label: s.addPhotoLabel,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(_pickImage());
                    },
                  ),
                  AddActionTile(
                    key: const Key('add_slash_command_btn'),
                    icon: Icons.terminal,
                    label: s.addSlashCommandLabel,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      _insertIntoComposer('/', prependIfNonEmpty: true);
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
        int? startIdx = item.entries.isNotEmpty ? item.entries.first.index : null;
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

  bool _isTurnExpanded(TurnWorkDisplayItem turn) {
    if (turn.isRunning) {
      return !(_turnLiveCollapsedMap[turn.turnKey] ?? false);
    }
    return _turnOpenMap[turn.turnKey] ?? turn.defaultOpen;
  }

  void _toggleTurnFromQuickAction(TurnWorkDisplayItem turn) {
    final nextExpanded = !_isTurnExpanded(turn);
    setState(() {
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

  void _jumpToEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    final keyId = _entryKeyId(entries[entryIdx], entryIdx);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final ctx = _entryKeys[keyId]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
        alignment: 0.08,
      );
      return;
    }
    if (!_scrollController.hasClients || displayItems.length <= 1) return;
    final displayIdx = displayItemIndexForEntry(displayItems, entryIdx);
    final frac = displayIdx >= 0
        ? (displayIdx / (displayItems.length - 1))
        : (entries.length > 1 ? entryIdx / (entries.length - 1) : 0.0);
    final target = (_scrollController.position.maxScrollExtent * frac).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    void refine() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final mountedCtx = _entryKeys[keyId]?.currentContext;
        if (mountedCtx != null) {
          Scrollable.ensureVisible(
            mountedCtx,
            duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 160),
            alignment: 0.08,
          );
        }
      });
    }

    if (reduceMotion) {
      _scrollController.jumpTo(target);
      refine();
    } else {
      _scrollController
          .animateTo(target, duration: const Duration(milliseconds: 220), curve: Curves.easeOut)
          .whenComplete(refine);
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
    if (jumpIdx == null && (turn == null || !turn.hasCollapsibleWork)) return;
    unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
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
                  _isTurnExpanded(turn) ? Icons.unfold_less : Icons.unfold_more,
                  size: 19,
                ),
                title: Text(
                  _isTurnExpanded(turn) ? s.collapseTurnOutputAction : s.expandTurnOutputAction,
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _toggleTurnFromQuickAction(turn);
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
                  child: Icon(Icons.arrow_downward, size: 18, color: c.foreground),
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
                    child: Icon(Icons.more_horiz, size: 10, color: c.foregroundSubtle),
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
          final snapRight = (dragged.dx + _orbSize / 2) >= viewport.maxWidth / 2;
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
    if (_pendingAttachments.isEmpty) return null;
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
                          child: const Icon(Icons.edit, size: 11, color: Colors.white),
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
      if (!mounted || !_searchOpen || _activeMatchPos != expectedMatchPos) return;
      final reduceMotion = MediaQuery.disableAnimationsOf(context);

      void ensureNow({required bool allowPostExpandRefine}) {
        final ctx = _entryKeys[keyId]?.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
            alignment: 0.25,
          );
        }
        if (allowPostExpandRefine && !reduceMotion) {
          _searchRefineTimer?.cancel();
          _searchRefineTimer = Timer(const Duration(milliseconds: 320), () {
            if (!mounted || !_searchOpen || _activeMatchPos != expectedMatchPos) return;
            final settledCtx = _entryKeys[keyId]?.currentContext;
            if (settledCtx != null) {
              Scrollable.ensureVisible(
                settledCtx,
                duration: const Duration(milliseconds: 140),
                alignment: 0.25,
              );
            }
          });
        }
      }

      if (_entryKeys[keyId]?.currentContext != null) {
        ensureNow(allowPostExpandRefine: true);
        return;
      }

      if (_scrollController.hasClients && displayItems.length > 1) {
        final displayIdx = displayItemIndexForEntry(displayItems, entryIdx);
        final frac = displayIdx >= 0
            ? (displayIdx / (displayItems.length - 1))
            : (entries.length > 1 ? entryIdx / (entries.length - 1) : 0.0);
        final target = (_scrollController.position.maxScrollExtent * frac).clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        );
        void refineVisible() {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_searchOpen || _activeMatchPos != expectedMatchPos) return;
            ensureNow(allowPostExpandRefine: true);
          });
        }

        if (reduceMotion) {
          _scrollController.jumpTo(target);
          refineVisible();
        } else {
          _scrollController
              .animateTo(
                target,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
              )
              .whenComplete(refineVisible);
        }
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

  void _showUserMessageActions(String promptText) {
    if (promptText.trim().isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final s = widget.strings;
    unawaited(HapticFeedback.selectionClick());
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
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
                _insertIntoComposer(promptText);
              },
            ),
            ListTile(
              key: const Key('user_action_copy'),
              dense: true,
              leading: const Icon(Icons.copy_outlined, size: 19),
              title: Text(s.copyPromptAction),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                Clipboard.setData(ClipboardData(text: promptText)).catchError((Object _) {});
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
    final s = widget.strings;
    if (_pendingAttachments.length >= maxPromptAttachments) {
      _showNotice(s.attachmentLimitError);
      return;
    }
    final origHostKey = widget.controller.activeHostKey;
    final origThreadId = widget.controller.selectedThreadId;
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
        picked = PickedImageData(bytes: bytes, mimeType: detected, fileName: xfile.name);
      }
    } catch (_) {
      return;
    }
    if (!mounted ||
        picked == null ||
        widget.controller.activeHostKey != origHostKey ||
        widget.controller.selectedThreadId != origThreadId) {
      return;
    }

    final detectedMime = detectAllowedImageMime(picked.bytes) ??
        (allowedImageMimeTypes.contains(picked.mimeType) ? picked.mimeType : null);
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
    final origThreadId = widget.controller.selectedThreadId;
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
        widget.controller.selectedThreadId != origThreadId) {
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

    final protocolAtts =
        _pendingAttachments.map((a) => a.toProtocolAttachment()).toList(growable: false);
    final hostKey = widget.controller.activeHostKey;
    final threadId = widget.controller.selectedThreadId;

    setState(() => _sending = true);
    try {
      final ok = await widget.controller.sendPrompt(text, attachments: protocolAtts);
      if (ok) {
        // Always clear persisted draft and matching promptController even if the
        // user navigated back before sendPrompt resolved.
        if (hostKey != null && threadId != null) {
          widget.controller.draftStore?.clearDraft(hostKey, threadId);
        }
        final stillSameThread = widget.controller.activeHostKey == hostKey &&
            widget.controller.selectedThreadId == threadId;
        if (stillSameThread && widget.promptController.text == text) {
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
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _queueCurrentPrompt(String text) async {
    final hasText = text.trim().isNotEmpty;
    final hasAtts = _pendingAttachments.isNotEmpty;
    if (!hasText && !hasAtts) return;
    final protocolAtts =
        _pendingAttachments.map((a) => a.toProtocolAttachment()).toList(growable: false);
    final hostKey = widget.controller.activeHostKey;
    final threadId = widget.controller.selectedThreadId;

    final queued = await widget.controller.enqueuePrompt(text, attachments: protocolAtts);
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
        widget.controller.selectedThreadId == threadId;
    if (stillSameThread && widget.promptController.text == text) {
      widget.promptController.clear();
    }
    if (mounted && stillSameThread) {
      setState(() => _pendingAttachments.clear());
    }
  }

  Future<void> _editQueuedPrompt(QueuedPrompt item) async {
    final queue = widget.controller.sendQueueStore;
    if (queue == null) return;
    final origHostKey = widget.controller.activeHostKey;
    final origThreadId = widget.controller.selectedThreadId;
    await queue.remove(item.id);
    if (!mounted ||
        widget.controller.activeHostKey != origHostKey ||
        widget.controller.selectedThreadId != origThreadId) {
      await queue.requeueFront(item);
      return;
    }
    widget.promptController.value = TextEditingValue(
      text: item.text,
      selection: TextSelection.collapsed(offset: item.text.length),
    );
    final restored = <_PendingAttachment>[];
    for (final a in item.attachments) {
      try {
        restored.add(_PendingAttachment(
          bytes: Uint8List.fromList(base64Decode(a.data)),
          mimeType: a.mimeType,
          fileName: _sanitizeAttachmentName(a.fileName, a.mimeType),
        ));
      } catch (_) {
        // ignore malformed cached base64
      }
    }
    setState(() {
      _pendingAttachments
        ..clear()
        ..addAll(restored.take(maxPromptAttachments));
    });
  }

  Future<void> _replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
  }) async {
    if (_replyingRequestIds.contains(requestId)) return;
    unawaited(HapticFeedback.lightImpact());
    setState(() => _replyingRequestIds.add(requestId));
    try {
      await widget.controller.replyPermission(
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
      );
    } finally {
      if (mounted) {
        setState(() => _replyingRequestIds.remove(requestId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final timeline = ctrl.activeTimeline;
    final thread = ctrl.activeThread;
    final entries = timeline?.entries ?? const <TimelineEntry>[];
    final effectiveStatus =
        (timeline != null && !timeline.isCachedPreview) ? timeline.status : thread?.status;
    final isRunning = effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';

    final allDiffs = _collectThreadDiffs(timeline);
    final memoSearch = _memoizedSearch(entries, timeline?.lastSeq ?? 0);
    final searchResult = memoSearch.result;
    final matchIndices = searchResult.matchingEntryIndices;
    final clampedPos = matchIndices.isEmpty ? 0 : _activeMatchPos.clamp(0, matchIndices.length - 1);
    final activeEntryIdx = matchIndices.isEmpty ? -1 : matchIndices[clampedPos];
    final matchIndexSet = memoSearch.indexSet;
    final modeId = timeline?.config.currentModeId?.trim();
    final ctxUsed = timeline?.config.contextUsed;
    final ctxSize = timeline?.config.contextSize;
    final hasContextMeter = ctxUsed != null && ctxSize != null && ctxSize > 0;
    final contextRatio = hasContextMeter ? (ctxUsed / ctxSize).clamp(0.0, 1.0) : null;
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
        ? formatShortModelName(timeline.config.currentModelId, timeline.config.configOptions)
        : '';
    final composerThoughtLabel = timeline != null
        ? formatShortThoughtLevel(timeline.config.configOptions, s)
        : null;
    final effectiveModelId = (timeline?.config.currentModelId?.trim().isNotEmpty == true)
        ? timeline!.config.currentModelId!.trim()
        : (thread?.activeEngineId ?? '');
    final composerBrandAsset = effectiveModelId.isNotEmpty
        ? (brandLogoAsset(effectiveModelId) ??
            (thread != null ? brandLogoAsset(thread.activeEngineId) : null))
        : null;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final composerOuterBg = isDark ? c.background : c.header;

    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null ? threadDisplayTitle(thread, fallback: s.otherWorkspace) : '');

    final showStarterCard = thread != null &&
        !isRunning &&
        timeline != null &&
        !timeline.isCachedPreview &&
        timeline.lastSeq >= thread.latestSeq &&
        entries.every((e) => e.kind == TimelineEntryKind.segmentDivider);
    final hasPerms = timeline != null && timeline.pendingPermissions.isNotEmpty;
    final isWaitingPerm = hasPerms || effectiveStatus == 'waiting_permission';
    final displayItems = buildConversationDisplayItems(
      entries,
      threadIsRunning: isRunning,
      waitingPermission: isWaitingPerm,
    );
    final hasActiveTurnWork =
        displayItems.isNotEmpty && displayItems.last is TurnWorkDisplayItem && (displayItems.last as TurnWorkDisplayItem).isRunning;
    final showWorkingRow = ctrl.isConnected &&
        timeline != null &&
        !timeline.isCachedPreview &&
        effectiveStatus == 'running' &&
        !hasPerms &&
        !hasActiveTurnWork;
    final activeMatchInThought = activeEntryIdx >= 0 &&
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
    final listItemCount = displayItems.length + (showStarterCard ? 1 : 0) + (showWorkingRow ? 1 : 0);

    return LayoutBuilder(
      builder: (context, paneConstraints) {
        final paneWidth = paneConstraints.maxWidth.isFinite
            ? paneConstraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final paneHeight = paneConstraints.maxHeight.isFinite
            ? paneConstraints.maxHeight
            : MediaQuery.sizeOf(context).height;
        final isNarrowHeader = paneWidth < 440;
        final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final headerScale = math.min(1.4, textScale);
        final isCachedPreview = timeline != null && timeline.isCachedPreview;
        final headerReserve = (widget.showBackButton || thread != null ? 56.0 * headerScale : 0.0) +
            (_searchOpen ? (52.0 + (searchResult.errorCode != null ? 24.0 : 0.0)) * headerScale : 0.0);
        final queuedNow = (ctrl.sendQueueStore != null &&
                ctrl.activeHostKey != null &&
                ctrl.selectedThreadId != null)
            ? ctrl.sendQueueStore!.itemsFor(ctrl.activeHostKey!, ctrl.selectedThreadId!)
            : const <QueuedPrompt>[];
        final hasQueue = queuedNow.isNotEmpty;
        // Divide remaining vertical height strictly across QueueStrip,
        // PermissionBanner, and the unified Composer block so tight viewports +
        // IME + 1.4x text scale never overflow the root Column.
        final availableBottom = math.max(0.0, paneHeight - headerReserve - 20.0);
        final prefQueue = hasQueue ? math.min(148.0, math.max(56.0, availableBottom * 0.28)) : 0.0;
        final permCap = paneHeight >= 700 ? 360.0 : 280.0;
        final prefPerm = hasPerms
            ? math.min(permCap, math.max(64.0, (availableBottom - prefQueue) * (hasQueue ? 0.44 : 0.52)))
            : 0.0;
        final prefComposerOuter = math.min(360.0, math.max(96.0, availableBottom - prefQueue - prefPerm));
        final totalPref = prefQueue + prefPerm + prefComposerOuter;
        final scale = (totalPref > availableBottom && totalPref > 0) ? (availableBottom / totalPref) : 1.0;

        final maxQueueHeight = prefQueue * scale;
        final maxPermHeight = prefPerm * scale;
        final composerOuterBudget = prefComposerOuter * scale;
        final maxSlashHeight = math.min(180.0, math.max(48.0, composerOuterBudget - 128.0));
        final nonTimelineBudget = availableBottom;

        final cleanHostLabel = widget.hostLabel?.trim() ?? '';
        final headerSubtitle = thread == null
            ? ''
            : (cleanHostLabel.isNotEmpty
                ? '$cleanHostLabel · ${thread.activeEngineId}'
                : thread.activeEngineId);

        return Column(
      children: [
        if (widget.showBackButton || thread != null)
          DecoratedBox(
            decoration: BoxDecoration(
              color: c.header,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 52),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: isNarrowHeader ? 6 : 10, vertical: 6),
                child: Row(
                  children: [
                    if (widget.showBackButton)
                      IconButton(
                        key: const Key('back_to_threads_btn'),
                        visualDensity: VisualDensity.compact,
                        constraints: BoxConstraints(
                          minWidth: isNarrowHeader ? 32 : 36,
                          minHeight: 34,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.arrow_back, size: 19),
                        tooltip: s.backToThreads,
                        onPressed: () => ctrl.selectThread(null),
                      ),
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(left: widget.showBackButton ? 2 : 4),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              headerTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiBase),
                            ),
                            if (isCachedPreview || headerSubtitle.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: Row(
                                  children: [
                                    if (ctrl.isConnected && isRunning && !hasPerms && timeline != null && !isCachedPreview) ...[
                                      RunningPulseDot(
                                        key: const Key('header_running_pulse'),
                                        color: c.running,
                                        size: 8,
                                      ),
                                      const SizedBox(width: 5),
                                    ] else if (cleanHostLabel.isNotEmpty && !isCachedPreview) ...[
                                      Icon(Icons.computer, size: 11, color: c.foregroundSubtlest),
                                      const SizedBox(width: 4),
                                    ],
                                    Expanded(
                                      child: Text(
                                        isCachedPreview ? s.cachedPreviewBadge : headerSubtitle,
                                        key: isCachedPreview ? const Key('cached_preview_badge') : null,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    IconButton(
                      key: const Key('toggle_search_btn'),
                      visualDensity: VisualDensity.compact,
                      constraints: BoxConstraints(
                        minWidth: isNarrowHeader ? 32 : 34,
                        minHeight: 34,
                      ),
                      padding: EdgeInsets.zero,
                      tooltip: s.searchInThread,
                      icon: Icon(
                        Icons.search,
                        size: 19,
                        color: _searchOpen ? c.brandAccentBright : c.foregroundSubtle,
                      ),
                      onPressed: () {
                        setState(() {
                          _searchOpen = !_searchOpen;
                          if (!_searchOpen) {
                            _searchQuery = '';
                            _searchController.clear();
                            _activeMatchPos = 0;
                          }
                        });
                      },
                    ),
                    if (allDiffs.isNotEmpty)
                      IconButton(
                        key: const Key('open_thread_diffs_btn'),
                        visualDensity: VisualDensity.compact,
                        constraints: BoxConstraints(
                          minWidth: isNarrowHeader ? 32 : 34,
                          minHeight: 34,
                        ),
                        padding: EdgeInsets.zero,
                        tooltip: s.fullDiffTitle,
                        icon: Icon(Icons.difference_outlined, size: 19, color: c.foregroundSubtle),
                        onPressed: () => _openFullDiff(allDiffs),
                      ),
                    if (thread != null && ctrl.availableEngines.length >= 2)
                      IconButton(
                        key: const Key('engine_picker_btn'),
                        visualDensity: VisualDensity.compact,
                        constraints: BoxConstraints(
                          minWidth: isNarrowHeader ? 32 : 34,
                          minHeight: 34,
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
                        onPressed: (!ctrl.isConnected || ctrl.isSwitchingEngine)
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
                        icon: Icon(Icons.more_vert, size: 19, color: c.foregroundSubtle),
                        onSelected: (action) {
                          if (action == 'rename') {
                            widget.onRenameThread?.call(thread);
                          } else if (action == 'copy_id') {
                            Clipboard.setData(ClipboardData(text: thread.threadId))
                                .catchError((Object _) {});
                            _showNotice(s.threadIdCopied);
                          } else if (action == 'delete') {
                            widget.onDeleteThread?.call(thread);
                          }
                        },
                        itemBuilder: (menuCtx) {
                          final mc = menuCtx.colors;
                          final canMutate = ctrl.isConnected && !ctrl.isBusy;
                          return [
                            if (widget.onRenameThread != null)
                              PopupMenuItem<String>(
                                value: 'rename',
                                enabled: canMutate,
                                child: Row(
                                  children: [
                                    const Icon(Icons.edit_outlined, size: 17),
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
                                      Icons.delete_outline,
                                      size: 17,
                                      color: canMutate ? mc.destructive : mc.foregroundSubtlest,
                                    ),
                                    const SizedBox(width: 10),
                                    Text(
                                      s.deleteThreadAction,
                                      style: TextStyle(
                                        color: canMutate ? mc.destructive : mc.foregroundSubtlest,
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
            }),
            onToggleRegex: () => setState(() {
              _useRegex = !_useRegex;
              _activeMatchPos = 0;
            }),
            onPrev: () {
              if (matchIndices.isEmpty) return;
              final nextPos = (clampedPos - 1 + matchIndices.length) % matchIndices.length;
              setState(() => _activeMatchPos = nextPos);
              _scrollToEntryIndex(entries, displayItems, matchIndices[nextPos], nextPos);
            },
            onNext: () {
              if (matchIndices.isEmpty) return;
              final nextPos = (clampedPos + 1) % matchIndices.length;
              setState(() => _activeMatchPos = nextPos);
              _scrollToEntryIndex(entries, displayItems, matchIndices[nextPos], nextPos);
            },
            onClose: () {
              _searchRefineTimer?.cancel();
              setState(() {
                _searchOpen = false;
                _searchQuery = '';
                _searchController.clear();
                _activeMatchPos = 0;
              });
            },
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, viewportConstraints) {
              return GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _contextCardOpen ? () => setState(() => _contextCardOpen = false) : null,
                onVerticalDragEnd: (_) => _promptFocusNode.unfocus(),
                child: Stack(
                  children: [
                    NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        // Ignore nested horizontal code blocks or inline diff scrollers
                        if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
                          return false;
                        }
                        final m = notification.metrics;
                        final atBottom = (m.maxScrollExtent - m.pixels) <= 80.0;
                        if (notification is ScrollMetricsNotification) {
                          // Content shrink can re-pin to bottom; never unpin purely from streaming growth
                          if (atBottom && !_pinnedToBottom) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted && !_pinnedToBottom) {
                                setState(() => _pinnedToBottom = true);
                              }
                            });
                          }
                        } else if (notification is UserScrollNotification) {
                          if (atBottom != _pinnedToBottom) {
                            setState(() => _pinnedToBottom = atBottom);
                          }
                        }
                        return false;
                      },
                      child: ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        itemCount: listItemCount,
                        itemBuilder: (context, idx) {
                          if (showStarterCard && idx == displayItems.length) {
                            return _EmptyThreadStarter(
                              thread: thread,
                              commands: timeline.config.availableCommands,
                              strings: s,
                              onSelectCommand: (cmd) {
                                unawaited(HapticFeedback.selectionClick());
                                _insertIntoComposer('/${cmd.name.trim()} ', prependIfNonEmpty: true);
                              },
                            );
                          }
                          if (showWorkingRow && idx == displayItems.length + (showStarterCard ? 1 : 0)) {
                            return _WorkingIndicatorRow(strings: s);
                          }
                          final displayItem = displayItems[idx];
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 14),
                            child: _buildDisplayItem(
                              displayItem: displayItem,
                              matchIndexSet: matchIndexSet,
                              activeEntryIdx: activeEntryIdx,
                              activeMatchInThought: activeMatchInThought,
                              allDiffs: allDiffs,
                            ),
                          );
                        },
                      ),
                    ),
                    if (!_pinnedToBottom && entries.isNotEmpty)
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
        if (timeline != null && timeline.pendingPermissions.isNotEmpty)
          SlideIn(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: maxPermHeight,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: timeline.pendingPermissions
                      .map(
                        (perm) => _PermissionBanner(
                          key: ValueKey('perm_widget_${perm.requestId}'),
                          permission: perm,
                          strings: s,
                          busy: _replyingRequestIds.contains(perm.requestId),
                          codeHighlightEnabled: widget.codeHighlightEnabled,
                          maxDiffHeight: (maxPermHeight - 128.0).clamp(100.0, 220.0),
                          onOpenFullDiff: (path) => _openFullDiff(allDiffs, initialPath: path),
                          onSelect: (optId) => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'selected',
                            optionId: optId,
                          ),
                          onCancel: () => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'cancelled',
                          ),
                        ),
                      )
                      .toList(growable: false),
                ),
              ),
            ),
          ),
        if (ctrl.sendQueueStore != null && ctrl.activeHostKey != null && ctrl.selectedThreadId != null)
          ListenableBuilder(
            listenable: ctrl.sendQueueStore!,
            builder: (context, _) {
              final queued = ctrl.sendQueueStore!.itemsFor(ctrl.activeHostKey!, ctrl.selectedThreadId!);
              if (queued.isEmpty) return const SizedBox.shrink();
              final boundedHeight = hasQueue ? maxQueueHeight : math.min(148.0, math.max(56.0, nonTimelineBudget * 0.28));
              return ConstrainedBox(
                constraints: BoxConstraints(maxHeight: boundedHeight),
                child: QueueStrip(
                  items: queued,
                  autoDrainEnabled: widget.autoDrainQueue,
                  strings: s,
                  maxListHeight: math.max(24.0, boundedHeight - 48.0),
                  onToggleAutoDrain: () {
                    widget.onToggleAutoDrain?.call();
                    if (!widget.autoDrainQueue) {
                      // Turning auto-drain ON immediately checks whether active thread is idle.
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) unawaited(ctrl.triggerQueueDrain());
                      });
                    }
                  },
                  onEditItem: _editQueuedPrompt,
                  onRemoveItem: (id) => ctrl.sendQueueStore!.remove(id),
                ),
              );
            },
          ),
        ColoredBox(
          color: composerOuterBg,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: math.max(0.0, composerOuterBudget)),
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                reverse: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (timeline != null && timeline.config.availableCommands.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                        child: ValueListenableBuilder<TextEditingValue>(
                          valueListenable: widget.promptController,
                          builder: (context, val, _) {
                            final matches = filterSlashCommands(
                              val.text,
                              timeline.config.availableCommands,
                            );
                            return SlashCommandMenu(
                              matches: matches,
                              strings: s,
                              maxHeight: maxSlashHeight,
                              onSelect: (cmd) {
                                unawaited(HapticFeedback.selectionClick());
                                _insertIntoComposer('/${cmd.name.trim()} ');
                              },
                            );
                          },
                        ),
                      ),
                    if (_contextCardOpen && timeline != null && thread != null)
                      ComposerContextDetailsCard(
                        strings: s,
                        config: timeline.config,
                        engineId: thread.activeEngineId,
                        workspaceCwd: thread.cwd,
                      ),
                    if (timeline != null && thread != null)
                      ComposerInfoRow(
                        strings: s,
                        connected: ctrl.isConnected,
                        contextUsed: ctxUsed,
                        contextSize: ctxSize,
                        modeId: modeId,
                        modeLabel: localizedModeLabel,
                        onModeTap: () => _openModePicker(thread),
                      ),
                    UnifiedComposerBar(
                      controller: widget.promptController,
                      focusNode: _promptFocusNode,
                      strings: s,
                      connected: ctrl.isConnected,
                      running: isRunning,
                      sending: _sending,
                      hasAttachments: _pendingAttachments.isNotEmpty,
                      canQueue: ctrl.sendQueueStore != null,
                      statusColor: _composerStatusColor(ctrl, c),
                      statusProgress: contextRatio,
                      onStatusTap: (timeline != null && thread != null)
                          ? () => setState(() => _contextCardOpen = !_contextCardOpen)
                          : null,
                      modelLabel: composerModelShortName,
                      thoughtSubLabel: composerThoughtLabel,
                      modelBrandAsset: composerBrandAsset,
                      onModelTap: thread != null ? () => _openSessionControls(thread) : null,
                      attachmentsBar: _buildPendingAttachmentsBar(c),
                      onAddTap: _showAddSheet,
                      onSend: () => unawaited(_submitPrompt(widget.promptController.text)),
                      onQueue: () => unawaited(_queueCurrentPrompt(widget.promptController.text)),
                      onStop: () => ctrl.cancelTurn(),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
        );
      },
    );
  }

  GlobalKey _resolveEntryKey(TimelineEntry entry, int index) =>
      _entryKeys.putIfAbsent(_entryKeyId(entry, index), () => GlobalKey());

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
          onToggleTurn: ({required bool isRunning, required bool nextExpanded}) {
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
            final manuallyCollapsed = _turnManualLiveCollapsedKeys.remove(turnKey);
            final hadLiveState = _turnLiveCollapsedMap.remove(turnKey) != null;
            if (manuallyCollapsed) {
              setState(() => _turnOpenMap[turnKey] = false);
            } else if (hadLiveState) {
              setState(() {});
            }
          },
          onToggleTool: (toolStateKey, nextOpen) => setState(() => _toolOpenMap[toolStateKey] = nextOpen),
          onToggleToolGroup: (groupStateKey, nextOpen) =>
              setState(() => _toolGroupOpenMap[groupStateKey] = nextOpen),
          onToggleReasoning: (entryKey, nextOpen) => setState(() => _reasoningOpenMap[entryKey] = nextOpen),
          onOpenFullDiff: (path) => _openFullDiff(allDiffs, initialPath: path),
          onCopyReply: (text) {
            Clipboard.setData(ClipboardData(text: text)).catchError((Object _) {});
            _showNotice(s.replyCopied);
          },
        );
    }
  }
}

class _PermissionBanner extends StatefulWidget {
  const _PermissionBanner({
    super.key,
    required this.permission,
    required this.strings,
    required this.busy,
    required this.codeHighlightEnabled,
    required this.maxDiffHeight,
    required this.onOpenFullDiff,
    required this.onSelect,
    required this.onCancel,
  });

  final PendingPermission permission;
  final KiteonStrings strings;
  final bool busy;
  final bool codeHighlightEnabled;
  final double maxDiffHeight;
  final void Function(String filePath) onOpenFullDiff;
  final void Function(String optionId) onSelect;
  final VoidCallback onCancel;

  @override
  State<_PermissionBanner> createState() => _PermissionBannerState();
}

class _PermissionBannerState extends State<_PermissionBanner> {
  bool _minimized = false;
  bool _detailsExpanded = true;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final perm = widget.permission;
    final extraLocations = filterLocationsNotCoveredByDiffs(perm.locations, perm.diffs);
    final hasDetails = extraLocations.isNotEmpty || perm.diffs.isNotEmpty;
    final borderColor = c.interactionConfirmForeground.withValues(alpha: 0.45);

    if (_minimized) {
      return Container(
        key: Key('permission_banner_${perm.requestId}'),
        margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.card),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: c.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.card),
            side: BorderSide(color: borderColor, width: 1.2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: Key('permission_minimized_bar_${perm.requestId}'),
            borderRadius: BorderRadius.circular(AppRadius.card),
            onTap: () => setState(() => _minimized = false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  Icon(Icons.privacy_tip_outlined, size: 17, color: c.interactionConfirmForeground),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.minimizedApprovalHint(perm.title),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                    ),
                  ),
                  Icon(Icons.expand_less, size: 18, color: c.foregroundSubtle),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      key: Key('permission_banner_${perm.requestId}'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: borderColor, width: 1.5),
        boxShadow: context.shadows.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.privacy_tip_outlined, size: 17, color: c.interactionConfirmForeground),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '${s.permissionRequired}: ${perm.title}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: AppType.uiCaption),
                ),
              ),
              if (hasDetails)
                IconButton(
                  key: Key('permission_toggle_details_${perm.requestId}'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  tooltip: _detailsExpanded ? s.collapseDetailsTooltip : s.expandDetailsTooltip,
                  icon: Icon(
                    _detailsExpanded ? Icons.expand_more : Icons.chevron_right,
                    size: 18,
                    color: c.foregroundSubtle,
                  ),
                  onPressed: () => setState(() => _detailsExpanded = !_detailsExpanded),
                ),
              IconButton(
                key: Key('permission_minimize_${perm.requestId}'),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
                tooltip: s.minimizeBannerTooltip,
                icon: Icon(Icons.remove, size: 18, color: c.foregroundSubtle),
                onPressed: () => setState(() => _minimized = true),
              ),
            ],
          ),
          if (hasDetails && _detailsExpanded) ...[
            if (extraLocations.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                extraLocations.join(', '),
                key: Key('permission_locations_${perm.requestId}'),
                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
              ),
            ],
            if (perm.diffs.isNotEmpty) ...[
              const SizedBox(height: 4),
              InlineDiffPreview(
                diffs: perm.diffs,
                strings: s,
                collapsible: true,
                codeHighlightEnabled: widget.codeHighlightEnabled,
                maxHeight: widget.maxDiffHeight,
                onOpenFullDiff: widget.onOpenFullDiff,
              ),
            ],
          ],
          const SizedBox(height: 8),
          for (final (idx, opt) in perm.options.indexed)
            Builder(
              builder: (_) {
                final isAllow = opt.kind.startsWith('allow');
                final isReject = opt.kind.startsWith('reject') || opt.kind == 'deny';
                final isPrimaryAllow = isAllow && idx == 0;
                final rowBg = isPrimaryAllow
                    ? c.interactionConfirmSurface
                    : (isReject ? c.destructive.withValues(alpha: 0.06) : c.surface);
                final rowBorder = isPrimaryAllow
                    ? c.interactionConfirmForeground.withValues(alpha: 0.40)
                    : (isReject ? c.destructive.withValues(alpha: 0.35) : c.borderFaint);
                final textColor = isPrimaryAllow
                    ? c.interactionConfirmForeground
                    : (isReject ? c.destructive : c.foreground);

                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Material(
                    color: rowBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(color: rowBorder),
                    ),
                    child: InkWell(
                      key: Key('perm_opt_${opt.optionId}'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: widget.busy ? null : () => widget.onSelect(opt.optionId),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 38),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                          child: Row(
                            children: [
                              Text(
                                '${idx + 1}.',
                                style: TextStyle(
                                  fontSize: AppType.uiSm,
                                  fontWeight: FontWeight.w700,
                                  fontFamily: 'monospace',
                                  color: textColor.withValues(alpha: 0.8),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  opt.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiSm,
                                    fontWeight: isPrimaryAllow ? FontWeight.w600 : FontWeight.w500,
                                    color: textColor,
                                  ),
                                ),
                              ),
                              if (isPrimaryAllow)
                                Icon(Icons.check_circle_outline, size: 16, color: textColor)
                              else if (isReject)
                                Icon(Icons.close, size: 16, color: textColor),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: const Size(0, 28),
              ),
              onPressed: widget.busy ? null : widget.onCancel,
              child: Text(s.cancel, style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle)),
            ),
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
              style: TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w500, color: c.running),
            ),
          ),
        ],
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
                Icon(Icons.terminal_outlined, size: 18, color: c.brandAccentBright),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    strings.emptyThreadTitle,
                    style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              thread.cwd,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: AppType.uiXs, fontFamily: 'monospace', color: c.foregroundSubtlest),
            ),
            const SizedBox(height: 8),
            Text(
              strings.emptyThreadHint,
              style: TextStyle(fontSize: AppType.uiSm, color: c.foregroundSubtle),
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
    required this.currentEngineId,
    required this.strings,
  });

  final SessionController controller;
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
    for (final eng in widget.controller.availableEngines) {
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
    if (chosen != null && (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller.probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines.where((e) => e.id == engineId).firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null || (refreshed.models.isNotEmpty && !refreshed.models.any((m) => m.value == cur))) {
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
        final engines = widget.controller.availableEngines;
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
                              style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              s.switchEngineSubtitle,
                              style: TextStyle(fontSize: AppType.uiSm, color: c.foregroundSubtle),
                            ),
                            const SizedBox(height: 12),
                            for (final eng in engines) ...[
                              Builder(
                                builder: (context) {
                                  final isCurrent = eng.id == widget.currentEngineId;
                                  final isSelected = _selectedEngineId == eng.id;
                                  return Padding(
                                    padding: const EdgeInsets.only(bottom: 6),
                                    child: Material(
                                      color: isSelected ? c.selected : c.surface,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(AppRadius.sm),
                                        side: BorderSide(color: isSelected ? c.brandAccent : c.borderFaint),
                                      ),
                                      child: InkWell(
                                        key: Key('handoff_engine_${eng.id}'),
                                        borderRadius: BorderRadius.circular(AppRadius.sm),
                                        onTap: isCurrent
                                            ? null
                                            : () {
                                                _modelFilterController.clear();
                                                setState(() {
                                                  _selectedEngineId = eng.id;
                                                  _modelFilter = '';
                                                  _selectedModelByEngine.putIfAbsent(
                                                    eng.id,
                                                    () => eng.preferredModelId,
                                                  );
                                                });
                                              },
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                          child: Row(
                                            children: [
                                              Icon(
                                                isCurrent
                                                    ? Icons.check_circle_outline
                                                    : (isSelected
                                                        ? Icons.radio_button_checked
                                                        : Icons.radio_button_off),
                                                size: 18,
                                                color: isCurrent
                                                    ? c.foregroundSubtlest
                                                    : (isSelected ? c.brandAccentBright : c.foregroundSubtle),
                                              ),
                                              const SizedBox(width: 10),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      eng.name,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: AppType.uiBase,
                                                        fontWeight: FontWeight.w600,
                                                        color: isCurrent ? c.foregroundSubtle : c.foreground,
                                                      ),
                                                    ),
                                                    Text(
                                                      eng.id,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: AppType.uiXs,
                                                        fontFamily: 'monospace',
                                                        color: c.foregroundSubtlest,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              if (isCurrent)
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: c.card,
                                                    borderRadius: BorderRadius.circular(AppRadius.pill),
                                                    border: Border.all(color: c.border),
                                                  ),
                                                  child: Text(
                                                    s.activeHostBadge,
                                                    style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ],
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
                                              key: const Key('handoff_refresh_models_btn'),
                                              padding: EdgeInsets.zero,
                                              visualDensity: VisualDensity.compact,
                                              tooltip: s.refreshModelsTooltip,
                                              icon: Icon(Icons.refresh, size: 16, color: c.foregroundSubtle),
                                              onPressed: () => unawaited(_refreshModelsFor(targetEng.id)),
                                            ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              if (targetEng.models.length > 8) ...[
                                TextField(
                                  key: const Key('handoff_model_filter_field'),
                                  controller: _modelFilterController,
                                  onChanged: (v) => setState(() => _modelFilter = v),
                                  style: const TextStyle(fontSize: AppType.uiCaption),
                                  decoration: InputDecoration(
                                    hintText: s.filterModelsHint,
                                    isDense: true,
                                    prefixIcon: Icon(Icons.search, size: 16, color: c.foregroundSubtlest),
                                    prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                    suffixIcon: _modelFilter.isNotEmpty
                                        ? IconButton(
                                            padding: EdgeInsets.zero,
                                            visualDensity: VisualDensity.compact,
                                            tooltip: s.close,
                                            icon: Icon(Icons.close, size: 15, color: c.foregroundSubtlest),
                                            onPressed: () {
                                              _modelFilterController.clear();
                                              setState(() => _modelFilter = '');
                                            },
                                          )
                                        : null,
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  ),
                                ),
                                const SizedBox(height: 8),
                              ],
                              if (targetEng.models.isNotEmpty)
                                Builder(
                                  builder: (context) {
                                    final needle = targetEng.models.length > 8 ? _modelFilter.trim().toLowerCase() : '';
                                    final visibleModels = needle.isEmpty
                                        ? targetEng.models
                                        : targetEng.models
                                            .where(
                                              (m) =>
                                                  m.name.toLowerCase().contains(needle) ||
                                                  m.value.toLowerCase().contains(needle),
                                            )
                                            .toList(growable: false);
                                    if (visibleModels.isEmpty) {
                                      return Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 6),
                                        child: Text(
                                          s.noMatchingModels,
                                          style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                                        ),
                                      );
                                    }
                                    return ConstrainedBox(
                                      constraints: const BoxConstraints(maxHeight: 210),
                                      child: SingleChildScrollView(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final m in visibleModels)
                                              Padding(
                                                padding: const EdgeInsets.only(bottom: 5),
                                                child: Material(
                                                  color: effectiveModelId == m.value ? c.selected : c.surface,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius: BorderRadius.circular(AppRadius.sm),
                                                    side: BorderSide(
                                                      color: effectiveModelId == m.value ? c.brandAccent : c.borderFaint,
                                                    ),
                                                  ),
                                                  child: InkWell(
                                                    key: Key('handoff_model_${m.value}'),
                                                    borderRadius: BorderRadius.circular(AppRadius.sm),
                                                    onTap: () => setState(
                                                      () => _selectedModelByEngine[targetEng.id] = m.value,
                                                    ),
                                                    child: Padding(
                                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                                      child: Row(
                                                        children: [
                                                          Icon(
                                                            effectiveModelId == m.value
                                                                ? Icons.radio_button_checked
                                                                : Icons.radio_button_off,
                                                            size: 16,
                                                            color: effectiveModelId == m.value
                                                                ? c.brandAccentBright
                                                                : c.foregroundSubtle,
                                                          ),
                                                          const SizedBox(width: 8),
                                                          Expanded(
                                                            child: Column(
                                                              crossAxisAlignment: CrossAxisAlignment.start,
                                                              children: [
                                                                Text(
                                                                  m.name,
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize: AppType.uiSm,
                                                                    fontWeight: effectiveModelId == m.value
                                                                        ? FontWeight.w600
                                                                        : FontWeight.w500,
                                                                    color: c.foreground,
                                                                  ),
                                                                ),
                                                                if (m.name != m.value)
                                                                  Text(
                                                                    m.value,
                                                                    maxLines: 1,
                                                                    overflow: TextOverflow.ellipsis,
                                                                    style: TextStyle(
                                                                      fontSize: AppType.uiXs,
                                                                      fontFamily: 'monospace',
                                                                      color: c.foregroundSubtlest,
                                                                    ),
                                                                  ),
                                                              ],
                                                            ),
                                                          ),
                                                          if (targetEng.lastModelId == m.value)
                                                            Container(
                                                              padding: const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration: BoxDecoration(
                                                                color: c.card,
                                                                borderRadius: BorderRadius.circular(AppRadius.pill),
                                                                border: Border.all(color: c.border),
                                                              ),
                                                              child: Text(
                                                                s.lastUsedModelTag,
                                                                style: TextStyle(
                                                                  fontSize: AppType.uiXs,
                                                                  color: c.foregroundSubtle,
                                                                ),
                                                              ),
                                                            )
                                                          else if (targetEng.defaultModelId == m.value)
                                                            Container(
                                                              padding: const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration: BoxDecoration(
                                                                color: c.card,
                                                                borderRadius: BorderRadius.circular(AppRadius.pill),
                                                                border: Border.all(color: c.border),
                                                              ),
                                                              child: Text(
                                                                s.defaultEngineTag,
                                                                style: TextStyle(
                                                                  fontSize: AppType.uiXs,
                                                                  color: c.foregroundSubtlest,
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
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: c.surface,
                                    borderRadius: BorderRadius.circular(AppRadius.sm),
                                    border: Border.all(color: c.borderFaint),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          s.engineDefaultModelFallback,
                                          style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      TextButton(
                                        key: const Key('handoff_fetch_models_btn'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          minimumSize: const Size(0, 32),
                                        ),
                                        onPressed: (_refreshingModels || !widget.controller.isConnected)
                                            ? null
                                            : () => unawaited(_refreshModelsFor(targetEng.id)),
                                        child: Text(
                                          s.fetchModelsAction,
                                          style: TextStyle(fontSize: AppType.uiXs, color: c.brandAccentBright),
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
                                style: const TextStyle(fontSize: AppType.uiCaption, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                s.includeHandoffContextSub,
                                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                              ),
                              value: _includeContext,
                              onChanged: (v) => setState(() => _includeContext = v),
                            ),
                            if (_includeContext) ...[
                              const SizedBox(height: 6),
                              TextField(
                                key: const Key('handoff_note_field'),
                                controller: _noteController,
                                maxLength: 500,
                                minLines: 1,
                                maxLines: 2,
                                style: const TextStyle(fontSize: AppType.mobileInputSafe),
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
                                        handoffNote: _includeContext ? _noteController.text.trim() : '',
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
