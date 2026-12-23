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
import '../state/workspace_diff_controller.dart';
import 'brand_logo.dart';
import 'companion_inspector_pane.dart';
import 'composer_dual_control_pills.dart';
import 'conversation_composer.dart';
import 'conversation_handoff_sheet.dart';
import 'conversation_helpers.dart';
import 'conversation_search.dart';
import 'conversation_timeline_caches.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_widgets.dart';
import 'conversation_widgets.dart';
import 'diff_viewer_page.dart';
import 'image_annotator_page.dart';
import 'interaction_cards.dart';
import 'interaction_receipt_row.dart';
import 'motion.dart';
import 'async_question_card.dart';
import 'queue_strip.dart';
import 'server_queue_section.dart';
import '../state/server_queue_controller.dart';
import 'session_controls_sheet.dart';
import 'slash_command_menu.dart';
import 'activity_card_widgets.dart';
import 'activity_update_group_row.dart';
import 'task_home_model.dart';
import 'work_item_banner.dart';
import 'work_item_detail_sheet.dart';
import 'workspace_diff_sheet.dart';
import 'workspace_tab_dropdown.dart';

export 'conversation_helpers.dart'
    show
        PickedImageData,
        ImagePickerCallback,
        detectAllowedImageMime,
        filterLocationsNotCoveredByDiffs;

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
    this.onInspectWorkItem,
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
    this.onReplyAsyncQuestion,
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
  final void Function(String? itemRef)? onInspectWorkItem;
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
  final VoidCallback? onReplyAsyncQuestion;
  final DateTime? now;

  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _promptFocusNode = FocusNode();
  final GlobalKey _listViewportKey = GlobalKey();
  final ConversationTimelineCaches _caches = ConversationTimelineCaches();
  final ScrollController _scrollController = ScrollController();
  final ScrollController _bottomPanelsScrollController = ScrollController();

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
  bool _suppressFallbackExtentGrowth = false;
  int _programmaticScrollDepth = 0;
  int _lastListItemCount = 0;
  int _lastOlderHeaderCount = 0;

  String? _lastAutoOlderLoadThreadId;
  String? _lastAutoOlderLoadCursor;
  DateTime? _lastAutoOlderLoadAt;
  String? _failedAutoOlderLoadThreadId;
  String? _failedAutoOlderLoadCursor;

  bool _sending = false;
  bool _queueing = false;
  bool _restoringDraft = false;
  final List<PendingAttachment> _pendingAttachments = [];
  final Set<String> _replyingRequestIds = {};
  final Map<String, bool> _turnOpenMap = {};
  final Map<String, bool> _turnLiveCollapsedMap = {};
  final Set<String> _turnManualLiveCollapsedKeys = {};
  final Map<String, bool> _toolOpenMap = {};
  final Map<String, bool> _toolGroupOpenMap = {};
  final Map<String, bool> _reasoningOpenMap = {};
  final Set<String> _searchDismissedKeys = {};
  final Set<String> _openUpdateGroupKeys = {};

  bool _searchOpen = false;
  bool _localTabDropdownOpen = false;
  bool _lastReportedInPaneOverlay = false;
  bool _useRegex = false;
  String _searchQuery = '';
  int _activeMatchPos = 0;

  bool _contextCardOpen = false;
  bool _fabSnapRight = true;
  double? _fabTop;

  String? _trackedThreadId;
  String? _trackedWorkspaceId;

  bool get _tabDropdownOpen => widget.tabDropdownOpen ?? _localTabDropdownOpen;

  void _setTabDropdownOpen(bool open) {
    _localTabDropdownOpen = open;
    widget.onTabDropdownOpenChanged?.call(open);
  }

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
    _scrollController.addListener(_onScroll);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    widget.controller.addListener(_onControllerChanged);
    widget.promptController.addListener(_onPromptChanged);
    _trackedThreadId = _effectiveThreadId;
    _trackedWorkspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
    _initScrollFromTimeline(_effectiveTimeline);
    if (!widget.multiPaneCell) {
      _restoreDraftForThread(_trackedThreadId);
    }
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
        _syncTrackedTimeline(activeTl, nextSeq);
      }
    }
    if (oldWidget.multiPaneCell && !widget.multiPaneCell) {
      _restoreDraftForThread(_effectiveThreadId);
    }
    if (oldWidget.followStreamingOutput != widget.followStreamingOutput) {
      _handleFollowStreamingChanged(
        nextFollow: widget.followStreamingOutput,
      );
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
    widget.promptController.removeListener(_onPromptChanged);
    widget.controller.removeListener(_onControllerChanged);
    _disposeScrollState();
    _bottomPanelsScrollController.dispose();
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

  void _resetThreadViewState(String? threadId, int seq) {
    final activeTl = _effectiveTimeline;
    _trackedThreadId = threadId;
    _trackedWorkspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
    _searchOpen = false;
    _setTabDropdownOpen(false);
    _searchQuery = '';
    _searchController.clear();
    _activeMatchPos = 0;
    _contextCardOpen = false;
    _turnOpenMap.clear();
    _turnLiveCollapsedMap.clear();
    _turnManualLiveCollapsedKeys.clear();
    _toolOpenMap.clear();
    _toolGroupOpenMap.clear();
    _reasoningOpenMap.clear();
    _searchDismissedKeys.clear();
    _pendingAttachments.clear();
    _caches.resetForThreadSwitch();
    _resetScrollForThread(activeTl, seq);
    // Restore prompt draft synchronously before any IME/user edit can land on the new thread
    _restoreDraftForThread(threadId);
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
    _handleTimelineUpdate(tl);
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
    final res = await showEngineHandoffSheet(
      context,
      controller: ctrl,
      thread: thread,
      strings: widget.strings,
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
    final ctrl = widget.controller;
    final thread = _effectiveThread;
    showComposerAddSheet(
      context,
      strings: widget.strings,
      allowImages: ctrl.supportsImageAttachmentsFor(thread),
      allowSlash: ctrl.supportsCommandsAndContextFor(thread),
      onPickImage: () => unawaited(_pickImage()),
      onInsertSlash: _insertSlashTriggerIntoComposer,
    );
  }

  Color _composerStatusColor(SessionController ctrl, AppColors c) {
    if (ctrl.isConnected) return c.success;
    if (ctrl.isBusy || ctrl.isAutoReconnecting) return c.warning;
    return c.destructive;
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

  void _showTurnQuickActions(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
  ) {
    final ctxInfo = resolveLatestTurnContext(displayItems);
    final turn = ctxInfo.turn;
    final jumpIdx = ctxInfo.jumpEntryIdx;
    var searchReveal = false;
    if (turn != null && _searchOpen && _searchQuery.trim().isNotEmpty) {
      final indices = _caches.lastSearchResult.matchingEntryIndices;
      if (indices.isNotEmpty) {
        final activePos = _activeMatchPos.clamp(0, indices.length - 1);
        final activeEntryIdx = indices[activePos];
        searchReveal = turn.shouldRevealForSearch(
              activeEntryIdx,
              activeMatchInThought: activeSearchMatchIsThought(
                entries,
                activeEntryIdx,
                searchQuery: _searchQuery,
                useRegex: _useRegex,
              ),
            ) &&
            !_searchDismissedKeys.contains('turn::${turn.turnKey}');
      }
    }
    showTurnQuickActionsSheet(
      context,
      strings: widget.strings,
      hasJumpAction: jumpIdx != null,
      hasToggleTurnAction: turn != null && turn.hasCollapsibleWork,
      isTurnExpanded:
          turn != null && _isTurnExpanded(turn, searchReveal: searchReveal),
      onJumpTurnStart: () {
        if (jumpIdx != null) {
          _jumpToEntry(entries, displayItems, jumpIdx);
        }
      },
      onToggleTurnWork: () {
        if (turn != null) {
          _toggleTurnFromQuickAction(turn, searchReveal: searchReveal);
        }
      },
    );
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
    final s = widget.strings;
    showUserMessageActionsSheet(
      context,
      promptText: promptText,
      strings: s,
      onReuse: () {
        if (widget.multiPaneCell && widget.onReuseUserPrompt != null) {
          widget.onReuseUserPrompt!(promptText);
          return;
        }
        final origHostKey = widget.controller.activeHostKey;
        final origThreadId = _effectiveThreadId;
        final prevDraft = widget.promptController.text;
        _insertIntoComposer(promptText);
        if (prevDraft.trim().isNotEmpty && prevDraft != promptText && mounted) {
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
                  if (widget.controller.activeHostKey == origHostKey &&
                      _effectiveThreadId == origThreadId) {
                    _insertIntoComposer(prevDraft);
                  } else if (origHostKey != null && origThreadId != null) {
                    widget.controller.draftStore
                        ?.setDraft(origHostKey, origThreadId, prevDraft);
                  }
                },
              ),
            ),
          );
        }
      },
      onCopy: () {
        unawaited(Clipboard.setData(ClipboardData(text: promptText))
            .catchError((Object _) {}));
        _showNotice(s.promptCopied);
      },
    );
  }

  Future<void> _pickImage() async {
    final ctrl = widget.controller;
    if (!ctrl.supportsImageAttachmentsFor(_effectiveThread)) return;
    if (_pendingAttachments.length >= maxPromptAttachments) {
      _showNotice(widget.strings.attachmentLimitError);
      return;
    }
    final origHostKey = ctrl.activeHostKey;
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
          _showNotice(widget.strings.attachmentUnsupportedError);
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
        ctrl.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId) {
      return;
    }

    final detectedMime = detectAllowedImageMime(picked.bytes) ??
        (allowedImageMimeTypes.contains(picked.mimeType)
            ? picked.mimeType
            : null);
    if (detectedMime == null) {
      _showNotice(widget.strings.attachmentUnsupportedError);
      return;
    }
    final b64Len = ((picked.bytes.length + 2) ~/ 3) * 4;
    if (b64Len == 0 || b64Len > maxAttachmentBase64Chars) {
      _showNotice(widget.strings.attachmentTooLargeError);
      return;
    }
    final currentTotal = _pendingAttachments.fold<int>(
      0,
      (sum, a) => sum + ((a.bytes.length + 2) ~/ 3) * 4,
    );
    if (currentTotal + b64Len > maxTotalAttachmentsBase64Chars) {
      _showNotice(widget.strings.attachmentTooLargeError);
      return;
    }
    final added = PendingAttachment(
      bytes: picked.bytes,
      mimeType: detectedMime,
      fileName: sanitizeAttachmentName(picked.fileName, detectedMime),
    );
    setState(() => _pendingAttachments.add(added));
  }

  Future<void> _annotateAttachment(int index) async {
    if (index < 0 || index >= _pendingAttachments.length) return;
    final ctrl = widget.controller;
    final origHostKey = ctrl.activeHostKey;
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
        ctrl.activeHostKey != origHostKey ||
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
    final updated = PendingAttachment(
      bytes: annotated,
      mimeType: mime,
      fileName: sanitizeAttachmentName(nextName, mime),
    );
    setState(() {
      if (index < _pendingAttachments.length) {
        _pendingAttachments[index] = updated;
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
      final activeThread =
          threadId != null ? widget.controller.threadById(threadId) : null;
      final activeTimeline =
          threadId != null ? widget.controller.timelineFor(threadId) : null;
      final effectiveStatus =
          (activeTimeline != null && !activeTimeline.isCachedPreview)
              ? activeTimeline.status
              : activeThread?.status;
      final delivery = resolvePromptDelivery(
        isConnected: widget.controller.isConnected,
        effectiveStatus: effectiveStatus,
        supportsServerQueue:
            widget.controller.supportsServerQueueFor(activeThread),
        supportsTurnSteering:
            widget.controller.supportsTurnSteeringFor(activeThread),
        preferQueue: false,
      );
      final ok = await widget.controller.sendPrompt(
        text,
        attachments: protocolAtts,
        threadId: threadId,
        delivery: delivery,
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
      final activeThread =
          threadId != null ? widget.controller.threadById(threadId) : null;
      final activeTimeline =
          threadId != null ? widget.controller.timelineFor(threadId) : null;
      final effectiveStatus =
          (activeTimeline != null && !activeTimeline.isCachedPreview)
              ? activeTimeline.status
              : activeThread?.status;
      final queueDelivery = resolvePromptDelivery(
        isConnected: widget.controller.isConnected,
        effectiveStatus: effectiveStatus,
        supportsServerQueue:
            widget.controller.supportsServerQueueFor(activeThread),
        supportsTurnSteering:
            widget.controller.supportsTurnSteeringFor(activeThread),
        preferQueue: true,
      );
      if (queueDelivery == 'queue') {
        final ok = await widget.controller.sendPrompt(
          text,
          attachments: protocolAtts,
          threadId: threadId,
          delivery: 'queue',
        );
        if (!ok) {
          if (mounted) {
            final rawErr = widget.controller.lastError;
            _showNotice(
              rawErr != null && rawErr.trim().isNotEmpty
                  ? formatUserFriendlyError(rawErr, widget.strings)
                  : widget.strings.sendPromptFailedError,
            );
          }
          return;
        }
        if (hostKey != null && threadId != null) {
          widget.controller.draftStore?.clearDraft(hostKey, threadId);
        }
        final same = widget.controller.activeHostKey == hostKey &&
            _effectiveThreadId == threadId;
        if (!widget.multiPaneCell && same && widget.promptController.text == text) {
          widget.promptController.clear();
        }
        if (mounted && same) setState(() => _pendingAttachments.clear());
        return;
      }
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
    final ctrl = widget.controller;
    final queue = ctrl.sendQueueStore;
    if (queue == null) return;
    final origHostKey = ctrl.activeHostKey;
    final origThreadId = _effectiveThreadId;
    final preThread = _effectiveThread;
    if (preThread == null) return;
    if (item.attachments.isNotEmpty &&
        !ctrl.supportsImageAttachmentsFor(preThread)) {
      if (mounted) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    await queue.remove(item.id);
    final postThread = _effectiveThread;
    if (!mounted ||
        ctrl.activeHostKey != origHostKey ||
        _effectiveThreadId != origThreadId ||
        postThread == null ||
        (item.attachments.isNotEmpty &&
            !ctrl.supportsImageAttachmentsFor(postThread))) {
      await queue.requeueFront(item);
      if (mounted &&
          item.attachments.isNotEmpty &&
          postThread != null &&
          !ctrl.supportsImageAttachmentsFor(postThread)) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    final restored = <PendingAttachment>[];
    for (final a in item.attachments) {
      try {
        restored.add(PendingAttachment(
          bytes: Uint8List.fromList(base64Decode(a.data)),
          mimeType: a.mimeType,
          fileName: sanitizeAttachmentName(a.fileName, a.mimeType),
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
            _caches.markTimelineQuestionDismissed(threadId, dismissKey);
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
    _caches.refreshEntryKeyIds(timeline, entries);
    final isCachedPreview = timeline != null && timeline.isCachedPreview;
    final effectiveStatus = (timeline != null && !isCachedPreview)
        ? timeline.status
        : thread?.status;
    final isRunning =
        effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';

    final allDiffs =
        _caches.collectThreadDiffs(timeline, entries, pendingPermissions);
    final memoSearch = _caches.memoizedSearch(
      searchOpen: _searchOpen,
      searchQuery: _searchQuery,
      useRegex: _useRegex,
      timeline: timeline,
      entries: entries,
    );
    final searchResult = memoSearch.result;
    final matchIndices = searchResult.matchingEntryIndices;
    final clampedMatchPos = matchIndices.isEmpty
        ? 0
        : _activeMatchPos.clamp(0, matchIndices.length - 1);
    final activeEntryIdx =
        matchIndices.isEmpty ? -1 : matchIndices[clampedMatchPos];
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

    final activeWorkspace = widget.multiPaneCell ? null : ctrl.activeWorkspace;
    final workspaceTabs = widget.multiPaneCell
        ? const <ThreadSummary>[]
        : ctrl.activeWorkspaceThreads;
    final isEmptyWorkspaceMode =
        !widget.multiPaneCell && thread == null && activeWorkspace != null;
    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null
            ? threadDisplayTitle(thread, fallback: s.otherWorkspace)
            : (activeWorkspace?.title ?? ''));
    final cleanHostLabel = widget.hostLabel?.trim() ?? '';
    final headerSubtitle = thread == null
        ? ''
        : (cleanHostLabel.isNotEmpty
            ? '$cleanHostLabel · $displayThreadEngineId'
            : displayThreadEngineId);

    final isThreadLoading =
        thread != null && ctrl.isThreadLoading(thread.threadId);
    final showLoadingSkeleton =
        thread != null && entries.isEmpty && isThreadLoading;
    final showStarterCard = thread != null &&
        !isThreadLoading &&
        !isRunning &&
        timeline != null &&
        !isCachedPreview &&
        !timeline.hasOlderHistory &&
        timeline.lastSeq >= thread.latestSeq &&
        entries.every((e) => e.kind == TimelineEntryKind.segmentDivider);
    final showOlderHistoryHeader = thread != null &&
        timeline != null &&
        ctrl.supportsHistoryPaginationFor(thread) &&
        !isCachedPreview &&
        timeline.hasOlderHistory;
    final olderHeaderCount = showOlderHistoryHeader ? 1 : 0;
    final isLoadingOlder =
        thread != null && ctrl.isLoadingOlderHistory(thread.threadId);
    final hasPerms = pendingPermissions.isNotEmpty;
    final dismissedThreadId = thread?.threadId ?? timeline?.threadId;
    final threadDismissedKeys =
        _caches.dismissedQuestionKeysFor(dismissedThreadId);
    final unansweredTimelineQuestion = (!hasPerms &&
            ctrl.isConnected &&
            timeline != null &&
            !isCachedPreview &&
            !isRunning)
        ? _caches.memoizedTimelineQuestion(
            timeline, entries, threadDismissedKeys)
        : null;
    final hasInteractionBanner = hasPerms || unansweredTimelineQuestion != null;
    final isWaitingPerm = hasPerms || effectiveStatus == 'waiting_permission';
    final displayItems = _caches.memoizedDisplayItems(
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
        !isCachedPreview &&
        effectiveStatus == 'running' &&
        !hasPerms &&
        !hasActiveTurnWork;
    final activeMatchInThought = activeSearchMatchIsThought(
      entries,
      activeEntryIdx,
      searchQuery: _searchQuery,
      useRegex: _useRegex,
    );
    final listItemCount = olderHeaderCount +
        displayItems.length +
        (showStarterCard ? 1 : 0) +
        (showWorkingRow ? 1 : 0);

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final composerOuterBg = isDark ? c.background : c.header;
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
        final isCompactHeader = paneWidth < 380;
        final useInlineWorkspaceTabs = activeWorkspace != null &&
            workspaceTabs.isNotEmpty &&
            paneWidth >= kiteonInlineTabStripMinWidth;
        final ultraWide = isUltraWideLayout(paneWidth);
        final horizontalListPad =
            paneWidth >= kiteonWideBreakpoint ? 18.0 : 14.0;
        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final headerScale = math.min(1.4, textScale);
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
        final hasServerQueue = effectiveTid != null &&
            thread != null &&
            timeline != null &&
            ctrl.supportsServerQueueFor(thread) &&
            timeline.serverQueue != null &&
            !timeline.serverQueue!.isEmpty;
        final hasAsyncQuestion = effectiveTid != null &&
            thread != null &&
            timeline != null &&
            ctrl.supportsAsyncQuestionsFor(thread) &&
            timeline.asyncQuestion != null;
        final hasLocalQueueStore = ctrl.sendQueueStore != null &&
            ctrl.activeHostKey != null &&
            effectiveTid != null;
        final hasAnyBottomPanel = hasInteractionBanner ||
            hasServerQueue ||
            hasAsyncQuestion ||
            hasQueue;
        final renderBottomPanelArea = hasAnyBottomPanel || hasLocalQueueStore;
        final searchReserve = _searchOpen
            ? (52.0 + (searchResult.errorCode != null ? 24.0 : 0.0)) *
                headerScale
            : 0.0;
        final syncingReserve =
            (isThreadLoading && entries.isNotEmpty) ? 2.0 : 0.0;

        return Column(
          children: [
            if (widget.multiPaneCell)
              _buildCompactMultiPaneHeader(
                context,
                headerTitle: headerTitle,
                isRunning: isRunning,
                isWaitingPerm: isWaitingPerm,
                isError: effectiveStatus == 'error',
                allDiffs: allDiffs,
              )
            else if (widget.showBackButton ||
                thread != null ||
                activeWorkspace != null)
              _buildHeaderBar(
                context,
                isNarrowHeader: isNarrowHeader,
                isCompactHeader: isCompactHeader,
                headerTitle: headerTitle,
                headerSubtitle: headerSubtitle,
                cleanHostLabel: cleanHostLabel,
                displayThreadEngineId: displayThreadEngineId,
                activeWorkspace: activeWorkspace,
                workspaceTabs: workspaceTabs,
                useInlineWorkspaceTabs: useInlineWorkspaceTabs,
                isEmptyWorkspaceMode: isEmptyWorkspaceMode,
                thread: thread,
                timeline: timeline,
                isCachedPreview: isCachedPreview,
                isRunning: isRunning,
                hasPerms: hasPerms,
                allDiffs: allDiffs,
              ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, stackBox) {
                  final availH = stackBox.maxHeight.isFinite
                      ? stackBox.maxHeight
                      : math.max(0.0, paneHeight - headerReserve);
                  // Allocate from actual rendered stackBox height so the
                  // composer never overflows even at 2.0x text scale or IME.
                  final bodyOuterBudget = math.max(
                    0.0,
                    availH - searchReserve - syncingReserve,
                  );
                  final composerOuterBudget = widget.multiPaneCell
                      ? 0.0
                      : math.min(
                          360.0,
                          math.max(
                            0.0,
                            bodyOuterBudget - (hasAnyBottomPanel ? 48.0 : 0.0),
                          ),
                        );
                  final maxSlashHeight = math.min(
                    180.0,
                    math.max(48.0, composerOuterBudget - 128.0),
                  );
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
                            if (thread != null &&
                                ctrl.supportsWorkItemsFor(thread))
                              ListenableBuilder(
                                listenable: ctrl.workItemController,
                                builder: (_, __) {
                                  final wsId = thread.workspaceId ?? '';
                                  final count = ctrl.workItemController
                                      .needsAttentionForWorkspace(wsId);
                                  if (count <= 0) return const SizedBox.shrink();
                                  final cached = ctrl.workItemController
                                      .listForWorkspace(wsId);
                                  final firstItem = cached?.items
                                      .where((i) => i.needsAttention)
                                      .firstOrNull;
                                  return WorkItemBanner(
                                    count: count,
                                    firstItemTitle: firstItem?.title,
                                    strings: s,
                                    onEnsureLoaded: cached == null
                                        ? () => unawaited(ctrl.workItemController
                                            .loadList(
                                              workspaceId: wsId,
                                              threadId: thread.threadId,
                                            ))
                                        : null,
                                    onOpen: () => _openWorkItem(
                                      firstItem?.itemId,
                                      thread,
                                    ),
                                  );
                                },
                              ),
                            if (_searchOpen)
                              ConversationSearchBar(
                                controller: _searchController,
                                strings: s,
                                useRegex: _useRegex,
                                activeMatchPosition: clampedMatchPos,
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
                                  final nextPos = (clampedMatchPos -
                                          1 +
                                          matchIndices.length) %
                                      matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scrollToSearchEntry(
                                    entries,
                                    displayItems,
                                    matchIndices[nextPos],
                                    nextPos,
                                  );
                                },
                                onNext: () {
                                  if (matchIndices.isEmpty) return;
                                  final nextPos = (clampedMatchPos + 1) %
                                      matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scrollToSearchEntry(
                                    entries,
                                    displayItems,
                                    matchIndices[nextPos],
                                    nextPos,
                                  );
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
                              child: LayoutBuilder(
                                builder: (context, bodyBox) {
                                  final bodyH = bodyBox.maxHeight.isFinite
                                      ? bodyBox.maxHeight
                                      : math.max(
                                          0.0,
                                          availH -
                                              searchReserve -
                                              syncingReserve -
                                              composerOuterBudget,
                                        );
                                  final minTimeline = bodyH >= 280.0
                                      ? 84.0
                                      : math.max(0.0, bodyH * 0.22);
                                  final sharedAccessoryBudget =
                                      math.max(0.0, bodyH - minTimeline);
                                  final permCap =
                                      paneHeight >= 560 ? 404.0 : 292.0;
                                  final hasOtherBottomPanels = hasServerQueue ||
                                      hasAsyncQuestion ||
                                      hasQueue;
                                  final maxPermHeight = math.min(
                                    sharedAccessoryBudget,
                                    widget.multiPaneCell
                                        ? math.max(
                                            math.min(
                                                sharedAccessoryBudget, 116.0),
                                            sharedAccessoryBudget *
                                                (hasOtherBottomPanels
                                                    ? 0.56
                                                    : 0.72),
                                          )
                                        : (hasOtherBottomPanels
                                            ? math.min(
                                                permCap,
                                                math.max(
                                                  96.0,
                                                  sharedAccessoryBudget * 0.58,
                                                ),
                                              )
                                            : permCap),
                                  );
                                  final maxQueueHeight = hasQueue
                                      ? math.min(
                                          148.0,
                                          math.min(
                                            sharedAccessoryBudget,
                                            math.max(
                                              56.0,
                                              sharedAccessoryBudget * 0.28,
                                            ),
                                          ),
                                        )
                                      : 0.0;
                                  final maxServerQueueListH = math.max(
                                    48.0,
                                    math.min(
                                      140.0,
                                      sharedAccessoryBudget * 0.35,
                                    ),
                                  );
                                  return Column(
                                    children: [
                                      Expanded(
                                        child: _buildTimelineViewport(
                                          thread: thread,
                                          timeline: timeline,
                                          entries: entries,
                                          displayItems: displayItems,
                                          showLoadingSkeleton:
                                              showLoadingSkeleton,
                                          showOlderHistoryHeader:
                                              showOlderHistoryHeader,
                                          isLoadingOlder: isLoadingOlder,
                                          olderHeaderCount: olderHeaderCount,
                                          showStarterCard: showStarterCard,
                                          showWorkingRow: showWorkingRow,
                                          listItemCount: listItemCount,
                                          horizontalListPad: horizontalListPad,
                                          ultraWide: ultraWide,
                                          textScale: textScale,
                                          matchIndexSet: matchIndexSet,
                                          activeEntryIdx: activeEntryIdx,
                                          activeMatchInThought:
                                              activeMatchInThought,
                                          allDiffs: allDiffs,
                                        ),
                                      ),
                                      if (renderBottomPanelArea)
                                        ConstrainedBox(
                                          key: const Key(
                                            'conversation_bottom_panels_scroll',
                                          ),
                                          constraints: BoxConstraints(
                                            maxHeight: sharedAccessoryBudget,
                                          ),
                                          child: Scrollbar(
                                            key: const Key(
                                              'conversation_bottom_panels_scrollbar',
                                            ),
                                            controller:
                                                _bottomPanelsScrollController,
                                            thumbVisibility: true,
                                            thickness: 3.0,
                                            radius: const Radius.circular(2),
                                            child: SingleChildScrollView(
                                              key: const Key(
                                                'conversation_bottom_panels_scroll_view',
                                              ),
                                              controller:
                                                  _bottomPanelsScrollController,
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (hasInteractionBanner)
                                                    _buildInteractionBanners(
                                                      thread: thread,
                                                      pendingPermissions:
                                                          pendingPermissions,
                                                      unansweredTimelineQuestion:
                                                          unansweredTimelineQuestion,
                                                      maxPermHeight:
                                                          maxPermHeight,
                                                      allDiffs: allDiffs,
                                                    ),
                                                  if (hasServerQueue)
                                                    ServerQueueSection(
                                                      threadId: effectiveTid,
                                                      snapshot:
                                                          timeline.serverQueue!,
                                                      controller: ctrl
                                                          .serverQueueController,
                                                      strings: widget.strings,
                                                      activeHostKey:
                                                          ctrl.activeHostKey,
                                                      getCurrentHostKey: () =>
                                                          ctrl.activeHostKey,
                                                      maxListHeight:
                                                          maxServerQueueListH,
                                                      embedInOuterScroll: true,
                                                    ),
                                                  if (hasAsyncQuestion)
                                                    ListenableBuilder(
                                                      listenable: ctrl
                                                          .serverQueueController,
                                                      builder: (context, _) {
                                                        final aq = timeline
                                                            .asyncQuestion!;
                                                        final aqErr = ctrl
                                                            .serverQueueController
                                                            .asyncErrorFor(
                                                          effectiveTid,
                                                        );
                                                        return AsyncQuestionCard(
                                                          question: aq,
                                                          strings:
                                                              widget.strings,
                                                          skipBusy: ctrl
                                                              .serverQueueController
                                                              .isAsyncSkipBusy(
                                                            effectiveTid,
                                                            aq.itemId,
                                                          ),
                                                          errorText: aqErr !=
                                                                  null
                                                              ? formatUserFriendlyError(
                                                                  aqErr,
                                                                  widget
                                                                      .strings,
                                                                )
                                                              : null,
                                                          onDismissError: () =>
                                                              ctrl.serverQueueController
                                                                  .clearAsyncError(
                                                            effectiveTid,
                                                          ),
                                                          onReply: () => widget
                                                                      .onReplyAsyncQuestion !=
                                                                  null
                                                              ? widget
                                                                  .onReplyAsyncQuestion!()
                                                              : _promptFocusNode
                                                                  .requestFocus(),
                                                          onSkip: () =>
                                                              unawaited(
                                                            ctrl.serverQueueController
                                                                .skipAsyncQuestion(
                                                              effectiveTid,
                                                              aq.itemId,
                                                            ),
                                                          ),
                                                        );
                                                      },
                                                    ),
                                                  if (hasLocalQueueStore)
                                                    _buildQueueSection(
                                                      effectiveThreadId:
                                                          effectiveTid,
                                                      hasQueue: hasQueue,
                                                      maxQueueHeight:
                                                          maxQueueHeight,
                                                      nonTimelineBudget:
                                                          sharedAccessoryBudget,
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  );
                                },
                              ),
                            ),
                            if (!widget.multiPaneCell)
                              _buildComposerDock(
                                context,
                                thread: thread,
                                timeline: timeline,
                                effectiveThreadId: effectiveTid,
                                composerOuterBg: composerOuterBg,
                                composerOuterBudget: composerOuterBudget,
                                maxSlashHeight: maxSlashHeight,
                                ultraWide: ultraWide,
                                ctxUsed: ctxUsed,
                                ctxSize: ctxSize,
                                contextRatio: contextRatio,
                                modeId: modeId,
                                localizedModeLabel: localizedModeLabel,
                                composerModelShortName: composerModelShortName,
                                composerThoughtLabel: composerThoughtLabel,
                                displayThreadEngineId: displayThreadEngineId,
                                composerBrandAsset: composerBrandAsset,
                                isRunning: isRunning,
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

  Widget _buildHeaderBar(
    BuildContext context, {
    required bool isNarrowHeader,
    required bool isCompactHeader,
    required String headerTitle,
    required String headerSubtitle,
    required String cleanHostLabel,
    required String displayThreadEngineId,
    required WorkspaceDescriptor? activeWorkspace,
    required List<ThreadSummary> workspaceTabs,
    required bool useInlineWorkspaceTabs,
    required bool isEmptyWorkspaceMode,
    required ThreadSummary? thread,
    required ThreadTimelineState? timeline,
    required bool isCachedPreview,
    required bool isRunning,
    required bool hasPerms,
    required List<DiffContent> allDiffs,
  }) {
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final ws = activeWorkspace;
    final currentThread = thread;

    void toggleTabDropdown() {
      FocusManager.instance.primaryFocus?.unfocus();
      final nextOpen = !_tabDropdownOpen;
      setState(() {
        _setTabDropdownOpen(nextOpen);
        if (nextOpen) {
          _searchOpen = false;
          _contextCardOpen = false;
        }
      });
    }

    void toggleSearch() {
      setState(() {
        _searchOpen = !_searchOpen;
        _searchDismissedKeys.clear();
        if (_searchOpen) {
          _setTabDropdownOpen(false);
        } else {
          _searchRefineTimer?.cancel();
          _searchQuery = '';
          _searchController.clear();
          _activeMatchPos = 0;
        }
      });
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.header,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 52),
        child: Padding(
          padding: EdgeInsets.symmetric(
              horizontal: isNarrowHeader ? 6 : 10, vertical: 6),
          child: ListenableBuilder(
            listenable: ctrl.workItemController,
            builder: (context, _) {
              final showItemsBtn = !isEmptyWorkspaceMode &&
                  currentThread != null &&
                  ctrl.showsWorkItemsPanelFor(currentThread);
              final isCompactBotHeader = isCompactHeader && showItemsBtn;
              final engineSuffix = ' · $displayThreadEngineId';
              final effectiveTitle = (isCompactBotHeader &&
                      displayThreadEngineId.isNotEmpty &&
                      headerTitle.endsWith(engineSuffix))
                  ? headerTitle.substring(
                      0, headerTitle.length - engineSuffix.length)
                  : headerTitle;
              return Row(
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
                  padding: EdgeInsets.only(left: widget.showBackButton ? 2 : 4),
                  child: ws != null
                      ? (useInlineWorkspaceTabs
                          ? WorkspaceInlineTabBar(
                              workspace: ws,
                              tabs: workspaceTabs,
                              activeThreadId: currentThread?.threadId,
                              expanded: _tabDropdownOpen,
                              isCachedPreview: isCachedPreview,
                              canMutate: ctrl.isConnected && !ctrl.isBusy,
                              strings: s,
                              unreadThreadIds: ctrl.unreadThreadIds,
                              onToggleDropdown: toggleTabDropdown,
                              onSelectTab: (tid) {
                                if (_tabDropdownOpen) {
                                  setState(() => _setTabDropdownOpen(false));
                                }
                                unawaited(ctrl.selectThread(tid));
                              },
                              onCreateTab: widget.onCreateTabInWorkspace != null
                                  ? () => widget.onCreateTabInWorkspace!(ws)
                                  : null,
                            )
                          : WorkspaceHeaderTrigger(
                              title: effectiveTitle,
                              workspace: ws,
                              tabs: workspaceTabs,
                              activeThreadId: currentThread?.threadId,
                              expanded: _tabDropdownOpen,
                              isCachedPreview: isCachedPreview,
                              isCurrentRunning: isRunning,
                              showRunningPulse: ctrl.isConnected &&
                                  isRunning &&
                                  !hasPerms &&
                                  timeline != null &&
                                  !isCachedPreview,
                              engineId: displayThreadEngineId.isNotEmpty
                                  ? displayThreadEngineId
                                  : null,
                              unreadThreadIds: ctrl.unreadThreadIds,
                              compactEngine: isCompactBotHeader,
                              strings: s,
                              onTap: toggleTabDropdown,
                            ))
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              effectiveTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: AppType.uiBase,
                              ),
                            ),
                            if (isCachedPreview || headerSubtitle.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: Row(
                                  children: [
                                    if (ctrl.isConnected &&
                                        isRunning &&
                                        !hasPerms &&
                                        timeline != null &&
                                        !isCachedPreview) ...[
                                      RunningPulseDot(
                                        key: const Key('header_running_pulse'),
                                        color: c.running,
                                        size: 8,
                                      ),
                                      const SizedBox(width: 5),
                                    ] else if (cleanHostLabel.isNotEmpty &&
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
                                            ? const Key('cached_preview_badge')
                                            : null,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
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
                          color: c.brandAccent.withValues(alpha: 0.5)),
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
              if (showItemsBtn)
                _buildWorkItemsHeaderButton(
                  context,
                  currentThread: currentThread,
                  isNarrowHeader: isNarrowHeader,
                ),
              if (!isEmptyWorkspaceMode && !isCompactBotHeader)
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
                    color:
                        _searchOpen ? c.brandAccentBright : c.foregroundSubtle,
                  ),
                  onPressed: toggleSearch,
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
              if (currentThread != null &&
                  ctrl.supportsCrossEngineHandoffFor(currentThread) &&
                  ctrl.enginesForThread(currentThread).length >= 2)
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
                  onPressed: (!ctrl.isConnected || ctrl.isSwitchingEngine)
                      ? null
                      : () {
                          if (isRunning) {
                            _showNotice(s.engineBusyHint);
                            return;
                          }
                          unawaited(_openEngineHandoffSheet(currentThread));
                        },
                ),
              if (currentThread != null)
                SizedBox(
                  width: isNarrowHeader ? 34 : 36,
                  height: 36,
                  child: PopupMenuButton<String>(
                  key: const Key('conversation_more_menu'),
                  tooltip: s.moreActionsTooltip,
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert,
                      size: 19, color: c.foregroundSubtle),
                  onSelected: (action) {
                    if (action == 'search') {
                      toggleSearch();
                    } else if (action == 'workspace_diff') {
                      unawaited(showWorkspaceDiffSheet(
                        context: context,
                        controller: ctrl.workspaceDiffController,
                        targetKey: WorkspaceDiffController.targetKey(
                          hostKey: ctrl.activeHostKey,
                          workspaceId: currentThread.workspaceId,
                          threadId: currentThread.threadId,
                        ),
                        strings: s,
                        workspaceId: currentThread.workspaceId,
                        threadId: currentThread.threadId,
                        title: currentThread.workspaceTitle ?? currentThread.title,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                      ));
                    } else if (action == 'rename') {
                      widget.onRenameThread?.call(currentThread);
                    } else if (action == 'copy_id') {
                      unawaited(Clipboard.setData(
                              ClipboardData(text: currentThread.threadId))
                          .catchError((Object _) {}));
                      _showNotice(s.threadIdCopied);
                    } else if (action == 'delete') {
                      widget.onDeleteThread?.call(currentThread);
                    }
                  },
                  itemBuilder: (menuCtx) {
                    final mc = menuCtx.colors;
                    final canMutate = ctrl.isConnected && !ctrl.isBusy;
                    return [
                      if (isCompactBotHeader)
                        PopupMenuItem<String>(
                          value: 'search',
                          child: Row(
                            children: [
                              const Icon(Icons.search, size: 17),
                              const SizedBox(width: 10),
                              Text(s.searchInThread),
                            ],
                          ),
                        ),
                      if (ctrl.supportsWorkspaceDiffFor(currentThread))
                        PopupMenuItem<String>(
                          value: 'workspace_diff',
                          child: Row(
                            children: [
                              const Icon(Icons.difference_outlined, size: 17),
                              const SizedBox(width: 10),
                              Text(s.workspaceDiffAction),
                            ],
                          ),
                        ),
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
                ),
                )
              else if (isEmptyWorkspaceMode && ws != null)
                PopupMenuButton<String>(
                  key: const Key('empty_workspace_more_menu'),
                  tooltip: s.moreActionsTooltip,
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert,
                      size: 19, color: c.foregroundSubtle),
                  onSelected: (action) {
                    if (action == 'new_tab') {
                      widget.onCreateTabInWorkspace?.call(ws);
                    } else if (action == 'rename') {
                      widget.onRenameWorkspace?.call(ws);
                    } else if (action == 'copy_path') {
                      unawaited(Clipboard.setData(ClipboardData(text: ws.cwd))
                          .catchError((Object _) {}));
                      _showNotice(s.workspacePathCopied);
                    } else if (action == 'archive') {
                      widget.onArchiveWorkspace?.call(ws);
                    }
                  },
                  itemBuilder: (menuCtx) {
                    final mc = menuCtx.colors;
                    final canMutate = ctrl.isConnected && !ctrl.isBusy;
                    return [
                      if (widget.onCreateTabInWorkspace != null)
                        PopupMenuItem<String>(
                          value: 'new_tab',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              const Icon(Icons.add_comment_outlined, size: 17),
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
                              const Icon(Icons.drive_file_rename_outline,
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
          );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildCompactMultiPaneHeader(
    BuildContext context, {
    required String headerTitle,
    required bool isRunning,
    required bool isWaitingPerm,
    required bool isError,
    required List<DiffContent> allDiffs,
  }) {
    final c = context.colors;
    final s = widget.strings;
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
            color: focused ? c.brandAccent.withValues(alpha: 0.45) : c.border,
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
                flex: 2,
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
                        fontWeight: focused ? FontWeight.w700 : FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                  ),
                ),
              ),
              if (isWaitingPerm) ...[
                const SizedBox(width: 4),
                Flexible(
                  child: Container(
                    key: Key('multi_pane_needs_input_$idx'),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: c.interactionAskForeground,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                    child: Text(
                      s.multiPaneNeedsInputBadge,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textScaler: MediaQuery.textScalerOf(context)
                          .clamp(maxScaleFactor: 1.35),
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        color: c.onBrand,
                      ),
                    ),
                  ),
                ),
              ],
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
                  icon:
                      Icon(Icons.close, size: 16, color: c.foregroundSubtlest),
                  onPressed: widget.onClosePane,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTimelineViewport({
    required ThreadSummary? thread,
    required ThreadTimelineState? timeline,
    required List<TimelineEntry> entries,
    required List<ConversationDisplayItem> displayItems,
    required bool showLoadingSkeleton,
    required bool showOlderHistoryHeader,
    required bool isLoadingOlder,
    required int olderHeaderCount,
    required bool showStarterCard,
    required bool showWorkingRow,
    required int listItemCount,
    required double horizontalListPad,
    required bool ultraWide,
    required double textScale,
    required Set<int> matchIndexSet,
    required int activeEntryIdx,
    required bool activeMatchInThought,
    required List<DiffContent> allDiffs,
  }) {
    final s = widget.strings;
    final ctrl = widget.controller;
    if (showLoadingSkeleton) {
      return ConversationLoadingSkeleton(strings: s);
    }
    return LayoutBuilder(
      builder: (context, viewportConstraints) {
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _contextCardOpen
              ? () => setState(() => _contextCardOpen = false)
              : null,
          onVerticalDragEnd: (_) => _promptFocusNode.unfocus(),
          child: Stack(
            key: _listViewportKey,
            children: [
              NotificationListener<ScrollMetricsNotification>(
                onNotification: _handleScrollMetricsNotification,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _handleScrollNotification,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ListView.builder(
                      key: ValueKey('conv_list_${thread?.threadId ?? 'none'}'),
                      reverse: true,
                      shrinkWrap: shouldCompactTopAlignConversation(
                        items: displayItems,
                        viewportWidth: viewportConstraints.maxWidth,
                        viewportHeight: viewportConstraints.maxHeight,
                        textScale: textScale,
                        latchedFullViewport: _latchedFullViewport,
                        hasScrollableOverflow: _hasScrollableOverflow,
                        turnOpenMap: _turnOpenMap,
                        turnLiveCollapsedMap: _turnLiveCollapsedMap,
                        reasoningOpenMap: _reasoningOpenMap,
                        hasOlderHeader: showOlderHistoryHeader,
                        showWorkingRow: showWorkingRow,
                      ),
                      controller: _scrollController,
                      padding: EdgeInsets.symmetric(
                        horizontal: horizontalListPad,
                        vertical: 12,
                      ),
                      itemCount: listItemCount,
                      itemBuilder: (context, revIdx) {
                        final rawIdx = listItemCount - 1 - revIdx;
                        if (showOlderHistoryHeader && rawIdx == 0) {
                          return LoadOlderHistoryRow(
                            loading: isLoadingOlder,
                            enabled: ctrl.isConnected,
                            strings: s,
                            onTap: () {
                              _clearFailedAutoOlderLoad();
                              unawaited(
                                ctrl.loadOlderHistory(thread!.threadId),
                              );
                            },
                          );
                        }
                        final idx = rawIdx - olderHeaderCount;
                        if (showStarterCard && idx == displayItems.length) {
                          return EmptyThreadStarter(
                            thread: thread!,
                            commands: ctrl.supportsCommandsAndContextFor(thread)
                                ? timeline!.config.availableCommands
                                : const [],
                            strings: s,
                            onSelectCommand: (cmd) {
                              unawaited(HapticFeedback.selectionClick());
                              final inserted = '/${cmd.name.trim()} ';
                              if (widget.multiPaneCell) {
                                widget.onInsertStarterCommand?.call(inserted);
                              } else {
                                _insertIntoComposer(inserted,
                                    prependIfNonEmpty: true);
                              }
                            },
                          );
                        }
                        if (showWorkingRow &&
                            idx ==
                                displayItems.length +
                                    (showStarterCard ? 1 : 0)) {
                          return WorkingIndicatorRow(strings: s);
                        }
                        final displayItem = displayItems[idx];
                        final itemWidget = _buildDisplayItem(
                          displayItem: displayItem,
                          matchIndexSet: matchIndexSet,
                          activeEntryIdx: activeEntryIdx,
                          activeMatchInThought: activeMatchInThought,
                          allDiffs: allDiffs,
                        );
                        final sizedItem = (ultraWide &&
                                !displayItemNeedsFullWidth(displayItem))
                            ? Center(
                                heightFactor: 1.0,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: kiteonReadingProseMaxWidth,
                                  ),
                                  child: SizedBox(
                                    width: double.infinity,
                                    child: itemWidget,
                                  ),
                                ),
                              )
                            : itemWidget;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: sizedItem,
                        );
                      },
                    ),
                  ),
                ),
              ),
              if (!_pinnedToBottom && entries.isNotEmpty)
                DraggableJumpOrb(
                  threadId: _trackedThreadId,
                  strings: s,
                  viewport: viewportConstraints,
                  snapRight: _fabSnapRight,
                  top: _fabTop,
                  onSnapped: (snapRight, top) => setState(() {
                    _fabSnapRight = snapRight;
                    _fabTop = top;
                  }),
                  onTapJumpToBottom: () {
                    setState(() => _pinnedToBottom = true);
                    _scrollToBottom(animate: true);
                  },
                  onLongPressQuickActions: () =>
                      _showTurnQuickActions(entries, displayItems),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildInteractionBanners({
    required ThreadSummary? thread,
    required List<PendingPermission> pendingPermissions,
    required UnansweredTimelineQuestion? unansweredTimelineQuestion,
    required double maxPermHeight,
    required List<DiffContent> allDiffs,
  }) {
    final s = widget.strings;
    if (pendingPermissions.isNotEmpty) {
      return SlideIn(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxPermHeight),
          child: (widget.multiPaneCell && pendingPermissions.length == 1)
              ? InteractionBanner(
                  key: ValueKey(
                      'perm_widget_${pendingPermissions.first.requestId}'),
                  permission: pendingPermissions.first,
                  strings: s,
                  busy: _replyingRequestIds
                      .contains(pendingPermissions.first.requestId),
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                  compactMode: widget.multiPaneCell,
                  maxCardHeight: widget.multiPaneCell ? maxPermHeight : null,
                  maxDiffHeight: (maxPermHeight -
                          (pendingPermissions.first.options.length.clamp(1, 3) *
                              46.0) -
                          132.0)
                      .clamp(56.0, 200.0),
                  onOpenFullDiff: (path) =>
                      _openFullDiff(allDiffs, initialPath: path),
                  onOpenFullPlan: widget.onInspectPlan,
                  onSelect: (optId) => _replyPermission(
                    requestId: pendingPermissions.first.requestId,
                    outcome: 'selected',
                    optionId: optId,
                  ),
                  onSubmitAnswers: (answers, {optionId}) => _replyPermission(
                    requestId: pendingPermissions.first.requestId,
                    outcome: 'selected',
                    optionId: optionId,
                    answers: answers,
                  ),
                  onCancel: () => _replyPermission(
                    requestId: pendingPermissions.first.requestId,
                    outcome: 'cancelled',
                  ),
                )
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: pendingPermissions
                        .map(
                          (perm) => InteractionBanner(
                            key: ValueKey('perm_widget_${perm.requestId}'),
                            permission: perm,
                            strings: s,
                            busy: _replyingRequestIds.contains(perm.requestId),
                            codeHighlightEnabled: widget.codeHighlightEnabled,
                            compactMode: widget.multiPaneCell,
                            maxCardHeight: widget.multiPaneCell
                                ? math.max(110.0, maxPermHeight)
                                : null,
                            maxDiffHeight: (maxPermHeight -
                                    (perm.options.length.clamp(1, 3) * 46.0) -
                                    132.0)
                                .clamp(56.0, 200.0),
                            onOpenFullDiff: (path) =>
                                _openFullDiff(allDiffs, initialPath: path),
                            onOpenFullPlan: widget.onInspectPlan,
                            onSelect: (optId) => _replyPermission(
                              requestId: perm.requestId,
                              outcome: 'selected',
                              optionId: optId,
                            ),
                            onSubmitAnswers: (answers, {optionId}) =>
                                _replyPermission(
                              requestId: perm.requestId,
                              outcome: 'selected',
                              optionId: optionId,
                              answers: answers,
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
      );
    }

    final question = unansweredTimelineQuestion;
    if (question == null) return const SizedBox.shrink();
    return SlideIn(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxPermHeight),
        child: SingleChildScrollView(
          child: TimelineQuestionBanner(
            key: ValueKey('timeline_q_${question.dismissKey}'),
            questionCard: question,
            strings: s,
            busy: _sending,
            onSubmitPrompt: (replyText) => unawaited(
              _submitTimelineQuestionReply(question.dismissKey, replyText),
            ),
            onDismiss: () {
              setState(() {
                _caches.markTimelineQuestionDismissed(
                  thread?.threadId,
                  question.dismissKey,
                );
              });
            },
          ),
        ),
      ),
    );
  }

  Widget _buildQueueSection({
    required String effectiveThreadId,
    required bool hasQueue,
    required double maxQueueHeight,
    required double nonTimelineBudget,
  }) {
    final ctrl = widget.controller;
    final store = ctrl.sendQueueStore!;
    final activeHostKey = ctrl.activeHostKey!;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final queued = store.itemsFor(activeHostKey, effectiveThreadId);
        if (queued.isEmpty) {
          return const SizedBox.shrink();
        }
        final boundedHeight = hasQueue
            ? maxQueueHeight
            : math.min(148.0, math.max(56.0, nonTimelineBudget * 0.28));
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: boundedHeight),
          child: QueueStrip(
            items: queued,
            autoDrainEnabled: widget.autoDrainQueue,
            strings: widget.strings,
            maxListHeight: math.max(24.0, boundedHeight - 48.0),
            onToggleAutoDrain: () {
              widget.onToggleAutoDrain?.call();
              if (!widget.autoDrainQueue) {
                // Turning auto-drain ON immediately checks whether this thread is idle.
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    unawaited(ctrl.triggerQueueDrain(effectiveThreadId));
                  }
                });
              }
            },
            onEditItem: _editQueuedPrompt,
            onRemoveItem: (id) => store.remove(id),
          ),
        );
      },
    );
  }

  Widget _buildComposerDock(
    BuildContext context, {
    required ThreadSummary? thread,
    required ThreadTimelineState? timeline,
    required String? effectiveThreadId,
    required Color composerOuterBg,
    required double composerOuterBudget,
    required double maxSlashHeight,
    required bool ultraWide,
    required int? ctxUsed,
    required int? ctxSize,
    required double? contextRatio,
    required String? modeId,
    required String localizedModeLabel,
    required String composerModelShortName,
    required String? composerThoughtLabel,
    required String displayThreadEngineId,
    required String? composerBrandAsset,
    required bool isRunning,
  }) {
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final currentThread = thread;
    final currentTimeline = timeline;
    return ColoredBox(
      color: composerOuterBg,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: math.max(0.0, composerOuterBudget),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            reverse: true,
            child: Center(
              heightFactor: 1.0,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth:
                      ultraWide ? kiteonReadingProseMaxWidth : double.infinity,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (ctrl.supportsCommandsAndContextFor(currentThread) &&
                        currentTimeline != null &&
                        currentTimeline.config.availableCommands.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                        child: ValueListenableBuilder<TextEditingValue>(
                          valueListenable: widget.promptController,
                          builder: (context, val, _) {
                            final matches = filterSlashCommands(
                              val.text,
                              currentTimeline.config.availableCommands,
                              cursorOffset: val.selection.isValid
                                  ? val.selection.baseOffset
                                  : null,
                            );
                            return SlashCommandMenu(
                              matches: matches,
                              strings: s,
                              maxHeight: maxSlashHeight,
                              onSelect: (cmd) {
                                unawaited(HapticFeedback.selectionClick());
                                widget.promptController.value =
                                    applySlashCommandSelection(
                                  widget.promptController.value,
                                  cmd.name,
                                );
                                WidgetsBinding.instance
                                    .addPostFrameCallback((_) {
                                  if (mounted) {
                                    _promptFocusNode.requestFocus();
                                  }
                                });
                              },
                            );
                          },
                        ),
                      ),
                    if (_contextCardOpen &&
                        currentTimeline != null &&
                        currentThread != null)
                      ComposerContextDetailsCard(
                        strings: s,
                        config: currentTimeline.config,
                        engineId: displayThreadEngineId,
                        workspaceCwd: currentThread.cwd,
                        showContextUsage:
                            ctrl.supportsCommandsAndContextFor(currentThread),
                        showModel:
                            ctrl.supportsRuntimeControlsFor(currentThread),
                      ),
                    if (currentTimeline != null && currentThread != null)
                      ComposerInfoRow(
                        strings: s,
                        connected: ctrl.isConnected,
                        contextUsed:
                            ctrl.supportsCommandsAndContextFor(currentThread)
                                ? ctxUsed
                                : null,
                        contextSize:
                            ctrl.supportsCommandsAndContextFor(currentThread)
                                ? ctxSize
                                : null,
                        modeId: ctrl.supportsRuntimeControlsFor(currentThread)
                            ? modeId
                            : null,
                        modeLabel:
                            ctrl.supportsRuntimeControlsFor(currentThread)
                                ? localizedModeLabel
                                : null,
                        onModeTap:
                            ctrl.supportsRuntimeControlsFor(currentThread)
                                ? () => _openModePicker(currentThread)
                                : null,
                        planOption:
                            ctrl.supportsRuntimeControlsFor(currentThread) &&
                                    hasDualPlanPermissionControls(
                                        currentTimeline.config)
                                ? findPlanConfigOption(currentTimeline.config)
                                : null,
                        permissionOption:
                            ctrl.supportsRuntimeControlsFor(currentThread) &&
                                    hasDualPlanPermissionControls(
                                        currentTimeline.config)
                                ? findPermissionConfigOption(
                                    currentTimeline.config)
                                : null,
                        onTogglePlan:
                            ctrl.supportsRuntimeControlsFor(currentThread) &&
                                    hasDualPlanPermissionControls(
                                        currentTimeline.config)
                                ? () {
                                    final planOpt = findPlanConfigOption(
                                        currentTimeline.config);
                                    if (planOpt == null) return;
                                    final next = nextPlanToggleValue(planOpt);
                                    unawaited(ctrl.setConfigOption(
                                      planOpt.id,
                                      next,
                                      threadId: currentThread.threadId,
                                    ));
                                  }
                                : null,
                      ),
                    UnifiedComposerBar(
                      controller: widget.promptController,
                      focusNode: _promptFocusNode,
                      strings: s,
                      connected: ctrl.isConnected,
                      running: isRunning,
                      sending: _sending || _queueing,
                      hasAttachments:
                          ctrl.supportsImageAttachmentsFor(currentThread) &&
                              _pendingAttachments.isNotEmpty,
                      canQueue: currentThread != null &&
                          (ctrl.sendQueueStore != null ||
                              (ctrl.isConnected &&
                                  ctrl.supportsServerQueueFor(currentThread))),
                      canSteer: ctrl.isConnected &&
                          ctrl.supportsTurnSteeringFor(currentThread),
                      onSteer: () => unawaited(
                          _submitPrompt(widget.promptController.text)),
                      statusColor: _composerStatusColor(ctrl, c),
                      statusProgress:
                          ctrl.supportsCommandsAndContextFor(currentThread)
                              ? contextRatio
                              : null,
                      onStatusTap:
                          (currentTimeline != null && currentThread != null)
                              ? () => setState(
                                  () => _contextCardOpen = !_contextCardOpen)
                              : null,
                      modelLabel: ctrl.supportsRuntimeControlsFor(currentThread)
                          ? composerModelShortName
                          : '',
                      thoughtSubLabel:
                          ctrl.supportsRuntimeControlsFor(currentThread)
                              ? composerThoughtLabel
                              : null,
                      modelBrandAsset:
                          ctrl.supportsRuntimeControlsFor(currentThread)
                              ? composerBrandAsset
                              : null,
                      onModelTap: (currentThread != null &&
                              ctrl.supportsRuntimeControlsFor(currentThread))
                          ? () => _openSessionControls(currentThread)
                          : null,
                      attachmentsBar:
                          (ctrl.supportsImageAttachmentsFor(currentThread) &&
                                  _pendingAttachments.isNotEmpty)
                              ? PendingAttachmentsBar(
                                  attachments: _pendingAttachments,
                                  onAnnotate: _annotateAttachment,
                                  onRemove: (i) => setState(
                                      () => _pendingAttachments.removeAt(i)),
                                )
                              : null,
                      onAddTap: (ctrl
                                  .supportsImageAttachmentsFor(currentThread) ||
                              ctrl.supportsCommandsAndContextFor(currentThread))
                          ? _showAddSheet
                          : null,
                      onSend: () => unawaited(
                          _submitPrompt(widget.promptController.text)),
                      onQueue: () => unawaited(
                          _queueCurrentPrompt(widget.promptController.text)),
                      onStop: () => ctrl.cancelTurn(effectiveThreadId),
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
          key: _caches.resolveEntryKey(item.entry, item.index),
          child: InlineSegmentDivider(entry: item.entry, strings: s),
        );

      case InteractionReceiptDisplayItem(:final item):
        final trackedTid = _trackedThreadId;
        final inspectables =
            item.entry.receiptInteractionType == 'plan' && trackedTid != null
                ? summarizeThreadInspectables(
                    widget.controller.timelineFor(trackedTid),
                  )
                : null;
        final activePlanMd = inspectables?.activePlanMarkdown?.trim();
        final activePlanTitle = inspectables?.activePlanTitle;
        final canOpenPlan =
            widget.onInspectPlan != null &&
            activePlanMd != null &&
            activePlanMd.isNotEmpty;
        return KeyedSubtree(
          key: _caches.resolveEntryKey(item.entry, item.index),
          child: InteractionReceiptRow(
            entry: item.entry,
            strings: s,
            onViewPlan: canOpenPlan
                ? () => widget.onInspectPlan!(
                      activePlanTitle ?? item.entry.title ?? s.inspectorTabPlan,
                      activePlanMd,
                    )
                : null,
          ),
        );

      case UserMessageDisplayItem(:final item):
        return KeyedSubtree(
          key: _caches.resolveEntryKey(item.entry, item.index),
          child: LightAnchorUserBubble(
            entry: item.entry,
            isMatched: matchIndexSet.contains(item.index),
            isActiveMatch: item.index == activeEntryIdx,
            formatBytes: formatBytesLabel,
            onLongPress: item.entry.text.trim().isNotEmpty
                ? () => _showUserMessageActions(item.entry.text)
                : null,
          ),
        );

      case ActivityCardDisplayItem(:final item):
        final card = item.entry.activityCard;
        if (card == null) return const SizedBox.shrink();
        return KeyedSubtree(
          key: _caches.resolveEntryKey(item.entry, item.index),
          child: ActivityCardWidget(
            card: card,
            strings: s,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            onOpenWorkItem: (_effectiveThread != null &&
                    widget.controller.supportsWorkItemsFor(_effectiveThread))
                ? (ref) => _openWorkItem(ref, _effectiveThread)
                : null,
            onOpenThread: (tid) => unawaited(widget.controller.selectThread(tid)),
          ),
        );

      case CollapsedUpdatesDisplayItem(:final groupKey, :final entries):
        final expanded = _openUpdateGroupKeys.contains(groupKey);
        return ActivityUpdateGroupRow(
          key: ValueKey('group_$groupKey'),
          groupKey: groupKey,
          entries: entries.map((e) => e.entry).toList(growable: false),
          expanded: expanded,
          strings: s,
          onToggle: () => setState(() {
            if (!_openUpdateGroupKeys.remove(groupKey)) {
              _openUpdateGroupKeys.add(groupKey);
            }
          }),
          itemBuilder: (_, entry) {
            final card = entry.activityCard;
            if (card == null) return const SizedBox.shrink();
            return ActivityCardWidget(
              card: card,
              strings: s,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              onOpenWorkItem: (_effectiveThread != null &&
                      widget.controller.supportsWorkItemsFor(_effectiveThread))
                  ? (ref) => _openWorkItem(ref, _effectiveThread)
                  : null,
              onOpenThread: (tid) =>
                  unawaited(widget.controller.selectThread(tid)),
            );
          },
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
          entryKeyResolver: _caches.resolveEntryKey,
          cachedDiffTotals: _caches.cachedDiffTotals,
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
            unawaited(Clipboard.setData(ClipboardData(text: text))
                .catchError((Object _) {}));
            _showNotice(s.replyCopied);
          },
          searchDismissedKeys: _searchDismissedKeys,
          onDismissSearchReveal: (key) =>
              setState(() => _searchDismissedKeys.add(key)),
          subagentLiveListenable: widget.controller,
          subagentLiveResolver: (snapshot) => resolveLiveSubagentEntry(
            timeline: _effectiveTimeline,
            thread: _effectiveThread,
            snapshot: snapshot,
          ),
          onOpenSubagentDetail: widget.onInspectSubagent != null
              ? (entry,
                  {required badge,
                  required headline,
                  required running,
                  required failed}) {
                  widget.onInspectSubagent!(entry);
                }
              : null,
          onOpenWorkItem: (_effectiveThread != null &&
                  widget.controller.supportsWorkItemsFor(_effectiveThread))
              ? (itemNum) => _openWorkItem(itemNum, _effectiveThread)
              : null,
        );
    }
  }

  void _openWorkItem(String? itemRef, ThreadSummary? thread) {
    final wsId = thread?.workspaceId ?? '';
    if (widget.onInspectWorkItem != null && thread != null) {
      widget.onInspectWorkItem!(itemRef);
      return;
    }
    if (thread == null || wsId.isEmpty) return;
    if (itemRef != null && itemRef.isNotEmpty) {
      unawaited(widget.controller.workItemController.openItem(
        itemRef: itemRef,
        workspaceId: wsId,
        threadId: thread.threadId,
        force: true,
      ));
    }
    unawaited(showWorkItemDetailSheet(
      context: context,
      controller: widget.controller.workItemController,
      workspaceId: wsId,
      threadId: thread.threadId,
      strings: widget.strings,
      initialItemRef: itemRef,
      onOpenThread: (tid) => unawaited(widget.controller.selectThread(tid)),
      codeHighlightEnabled: widget.codeHighlightEnabled,
    ));
  }

  Widget _buildWorkItemsHeaderButton(
    BuildContext context, {
    required ThreadSummary currentThread,
    required bool isNarrowHeader,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final count = widget.controller.workItemController
        .needsAttentionForWorkspace(currentThread.workspaceId);
    if (count > 0) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return Padding(
        padding: const EdgeInsets.only(right: 2),
        child: Tooltip(
          message: s.workItemsTitle,
          child: Material(
            color: c.warning.withValues(alpha: isDark ? 0.16 : 0.10),
            borderRadius: BorderRadius.circular(AppRadius.pill),
            child: InkWell(
              key: const Key('header_work_items_btn'),
              borderRadius: BorderRadius.circular(AppRadius.pill),
              onTap: () => _openWorkItem(null, currentThread),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Center(
                  widthFactor: 1.0,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(
                        color: c.warning.withValues(alpha: isDark ? 0.5 : 0.35),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.checklist_rounded,
                            size: 14, color: c.warning),
                        const SizedBox(width: 3),
                        Text(
                          '$count',
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w700,
                            color: c.warning,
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
    return IconButton(
      key: const Key('header_work_items_btn'),
      visualDensity: VisualDensity.compact,
      constraints: BoxConstraints(
        minWidth: isNarrowHeader ? 32 : 36,
        minHeight: 36,
      ),
      padding: EdgeInsets.zero,
      tooltip: s.workItemsTitle,
      icon: Icon(Icons.checklist_rounded, size: 19, color: c.foregroundSubtle),
      onPressed: () => _openWorkItem(null, currentThread),
    );
  }

  // ---------------------------------------------------------------------------
  // Scroll, bottom-pinning, anti-jump growth anchoring & entry jumps
  // ---------------------------------------------------------------------------

  bool get _hasScrollableOverflow =>
      _scrollController.hasClients &&
      _scrollController.position.maxScrollExtent > 0.5;

  bool _isSearchStillValid(int expectedMatchPos) =>
      mounted && _searchOpen && _activeMatchPos == expectedMatchPos;

  void _initScrollFromTimeline(ThreadTimelineState? activeTl) {
    _trackedSeq = activeTl?.lastSeq ?? 0;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
    _captureInitialExtentBaseline();
  }

  void _syncTrackedTimeline(ThreadTimelineState? activeTl, int nextSeq) {
    _trackedSeq = nextSeq;
    _trackedEarliestSeq = activeTl?.earliestLoadedSeq ?? 0;
    _trackedResetGeneration = activeTl?.resetGeneration ?? 0;
    _trackedHadEntries = (activeTl?.entryCount ?? 0) > 0;
  }

  void _resetScrollForThread(ThreadTimelineState? activeTl, int seq) {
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
    _captureInitialExtentBaseline();
  }

  void _disposeScrollState() {
    _searchRefineTimer?.cancel();
    _layoutSettleTimer?.cancel();
    _unfollowedGrowthTimer?.cancel();
    _bottomAnimationGeneration++;
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
  }

  void _clearFailedAutoOlderLoad() {
    _failedAutoOlderLoadThreadId = null;
    _failedAutoOlderLoadCursor = null;
  }

  void _handleFollowStreamingChanged({required bool nextFollow}) {
    if (nextFollow && _pinnedToBottom) {
      _scheduleBottomAlign();
    } else if (!nextFollow) {
      _bottomAlignSettlePasses = 0;
      _schedulePinnedSync();
    }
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
    for (final key in _caches.entryKeys.values) {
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

  void _clearUnfollowedGrowthTracking() {
    _unfollowedGrowthActive = false;
    _unfollowedGrowthTimer?.cancel();
    _unfollowedAnchorKey = null;
    _unfollowedAnchorTopDy = null;
    _pendingUnfollowedFallbackDelta = 0.0;
  }

  void _handleTimelineUpdate(ThreadTimelineState? tl) {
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
    final ctrl = widget.controller;
    if (_programmaticScrollDepth > 0 || !ctrl.isConnected) return;
    final tid = _effectiveThreadId;
    final tl = _effectiveTimeline;
    final nearTopTrigger = pos.maxScrollExtent > 80.0
        ? (!atBottom && pos.pixels >= pos.maxScrollExtent - 160.0)
        : (pos.maxScrollExtent > 0 &&
            pos.pixels > 0.5 &&
            pos.pixels >= pos.maxScrollExtent - 8.0);
    if (tid != null &&
        tl != null &&
        ctrl.supportsHistoryPaginationFor(_effectiveThread) &&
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
            if (!mounted) return;
            _lastAutoOlderLoadThreadId = tid;
            _lastAutoOlderLoadCursor = cursor;
            _lastAutoOlderLoadAt = DateTime.now();
            if (!loaded && _effectiveTimeline?.olderHistoryCursor == cursor) {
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

  bool _handleScrollMetricsNotification(ScrollMetricsNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final m = notification.metrics;
    final prevMax = _lastObservedMaxScrollExtent;
    final curMax = m.maxScrollExtent;
    if (!_latchedFullViewport && curMax > 0.5) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_latchedFullViewport) {
          setState(() => _latchedFullViewport = true);
        }
      });
    }
    _lastObservedMaxScrollExtent = curMax;
    final delta = prevMax != null ? (curMax - prevMax) : 0.0;

    if (_userScrollActive) {
      _schedulePinnedSync();
    } else if (_animatingToBottom) {
      // Let smooth animateTo(0.0) finish; its completion callback aligns any
      // residual growth.
      return false;
    } else if (_unfollowedGrowthActive &&
        !_explicitBottomAlign &&
        delta > 0.5 &&
        (!widget.followStreamingOutput || !_pinnedToBottom)) {
      // Compensate bottom-edge streaming growth so the visible lines stay
      // stationary and the jump orb appears.
      _scheduleUnfollowedGrowthCompensation(
          _suppressFallbackExtentGrowth ? 0.0 : delta);
    } else if (_bottomAlignPending ||
        (_pinnedToBottom && widget.followStreamingOutput)) {
      if (m.pixels > 0.5) {
        _scheduleBottomAlign();
      } else {
        _schedulePinnedSync();
      }
    } else {
      // Includes disabled-follow growth and content shrink: derive orb
      // visibility from actual post-layout metrics.
      _schedulePinnedSync();
    }
    return false;
  }

  bool _handleScrollNotification(ScrollNotification notification) {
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
    // Reversed list: rawIdx 0 (LoadOlderHistoryRow when shown) is at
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
    final keyId = _caches.entryKeyId(entries[entryIdx], entryIdx);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final ctx = _caches.entryKeys[keyId]?.currentContext;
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
      isStillValid: () => mounted,
      onFound: () {
        final mountedCtx = _caches.entryKeys[keyId]?.currentContext;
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

  void _scrollToSearchEntry(
    List<TimelineEntry> entries,
    List<ConversationDisplayItem> displayItems,
    int entryIdx,
    int expectedMatchPos,
  ) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    _searchRefineTimer?.cancel();
    final keyId = _caches.entryKeyId(entries[entryIdx], entryIdx);
    // Defer until after the current setState frame has mounted any newly
    // auto-revealed collapsed turn / tool group / reasoning body.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_isSearchStillValid(expectedMatchPos)) {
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
        final ctx = _caches.entryKeys[keyId]?.currentContext;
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
            if (!_isSearchStillValid(expectedMatchPos)) {
              return;
            }
            final settledCtx = _caches.entryKeys[keyId]?.currentContext;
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

      if (_caches.entryKeys[keyId]?.currentContext != null) {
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
          isStillValid: () => _isSearchStillValid(expectedMatchPos),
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
        if (_caches.entryKeys[keyId]?.currentContext != null) {
          onFound();
          return;
        }
        if (remainingHops > 0 && _scrollController.hasClients) {
          int? minMountedIdx;
          int? maxMountedIdx;
          for (var i = 0; i < entries.length; i++) {
            final k = _caches.entryKeys[_caches.entryKeyId(entries[i], i)];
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
}
