import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/send_queue_store.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'conversation_actions.dart';
import 'conversation_bottom_dock.dart';
import 'conversation_headers.dart';
import 'conversation_helpers.dart';
import 'conversation_scroll_coordinator.dart';
import 'conversation_search.dart';
import 'conversation_timeline_caches.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_widgets.dart';
import 'conversation_widgets.dart';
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

class _ConversationPaneState extends State<ConversationPane> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _promptFocusNode = FocusNode();
  final GlobalKey _listViewportKey = GlobalKey();
  final ConversationTimelineCaches _caches = ConversationTimelineCaches();
  late final ConversationScrollCoordinator _scroll;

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
    _scroll = ConversationScrollCoordinator(
      isMounted: () => mounted,
      notifyStateChanged: () {
        if (mounted) setState(() {});
      },
      disableAnimations: () => MediaQuery.disableAnimationsOf(context),
      getController: () => widget.controller,
      getEffectiveThreadId: () => _effectiveThreadId,
      getEffectiveThread: () => _effectiveThread,
      getEffectiveTimeline: () => _effectiveTimeline,
      getFollowStreamingOutput: () => widget.followStreamingOutput,
      getViewportKey: () => _listViewportKey,
      getEntryKey: (keyId) => _caches.entryKeys[keyId],
      getEntryKeys: () => _caches.entryKeys.values,
      getEntryKeyId: _caches.entryKeyId,
      isSearchStillValid: (expectedMatchPos) =>
          mounted && _searchOpen && _activeMatchPos == expectedMatchPos,
    );
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    widget.controller.addListener(_onControllerChanged);
    widget.promptController.addListener(_onPromptChanged);
    _trackedThreadId = _effectiveThreadId;
    _trackedWorkspaceId = widget.threadId != null
        ? _effectiveThread?.workspaceId
        : widget.controller.selectedWorkspaceId;
    _scroll.initFromTimeline(_effectiveTimeline);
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
        _scroll.syncTrackedTimeline(activeTl, nextSeq);
      }
    }
    if (oldWidget.multiPaneCell && !widget.multiPaneCell) {
      _restoreDraftForThread(_effectiveThreadId);
    }
    if (oldWidget.followStreamingOutput != widget.followStreamingOutput) {
      _scroll.handleFollowStreamingChanged(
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
    _scroll.dispose();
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
      _scroll.cancelSearchRefine();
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
    _scroll.resetForThread(activeTl, seq);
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
    _scroll.handleTimelineUpdate(tl);
  }

  void _openFullDiff(List<DiffContent> diffs, {String? initialPath}) =>
      openConversationFullDiff(
        context,
        diffs: diffs,
        strings: widget.strings,
        codeHighlightEnabled: widget.codeHighlightEnabled,
        initialPath: initialPath,
        onInspectDiff: widget.onInspectDiff,
      );

  Future<void> _openEngineHandoffSheet(ThreadSummary thread) =>
      runEngineHandoffFlow(
        context,
        controller: widget.controller,
        thread: thread,
        strings: widget.strings,
        getEffectiveThreadId: () => _effectiveThreadId,
      );

  void _openSessionControls(ThreadSummary thread) =>
      openConversationSessionControls(
        context,
        controller: widget.controller,
        thread: thread,
        strings: widget.strings,
        getEffectiveThread: () => _effectiveThread,
        onOpenEngineHandoff: _openEngineHandoffSheet,
      );

  void _openModePicker(ThreadSummary thread) => openConversationModePicker(
        context,
        controller: widget.controller,
        thread: thread,
        strings: widget.strings,
      );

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
          _scroll.jumpToEntry(entries, displayItems, jumpIdx);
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
    final added = await pickAndValidateAttachment(
      controller: widget.controller,
      effectiveThread: _effectiveThread,
      getEffectiveThreadId: () => _effectiveThreadId,
      isMounted: () => mounted,
      existingAttachments: _pendingAttachments,
      strings: widget.strings,
      onNotice: _showNotice,
      onPickImage: widget.onPickImage,
    );
    if (added != null && mounted) {
      setState(() => _pendingAttachments.add(added));
    }
  }

  Future<void> _annotateAttachment(int index) async {
    final updated = await annotateAndValidateAttachment(
      context,
      index: index,
      controller: widget.controller,
      getEffectiveThreadId: () => _effectiveThreadId,
      existingAttachments: _pendingAttachments,
      strings: widget.strings,
      onNotice: _showNotice,
    );
    if (updated != null && mounted) {
      setState(() {
        if (index < _pendingAttachments.length) {
          _pendingAttachments[index] = updated;
        }
      });
    }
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
              _scroll.markPinnedToBottom();
            });
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _scroll.scrollToBottom(animate: true);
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
    final restored = await restoreQueuedPromptForEdit(
      item: item,
      controller: widget.controller,
      getEffectiveThreadId: () => _effectiveThreadId,
      getEffectiveThread: () => _effectiveThread,
      isMounted: () => mounted,
      strings: widget.strings,
      onNotice: _showNotice,
    );
    if (restored == null || !mounted) return;
    widget.promptController.value = TextEditingValue(
      text: restored.text,
      selection: TextSelection.collapsed(offset: restored.text.length),
    );
    setState(() {
      _pendingAttachments
        ..clear()
        ..addAll(restored.attachments);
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
            _scroll.markPinnedToBottom();
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scroll.scrollToBottom(animate: true);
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
    final vm = ConversationPaneViewModel.compute(
      controller: ctrl,
      strings: s,
      caches: _caches,
      timeline: timeline,
      thread: thread,
      hostLabel: widget.hostLabel,
      multiPaneCell: widget.multiPaneCell,
      searchOpen: _searchOpen,
      searchQuery: _searchQuery,
      useRegex: _useRegex,
      activeMatchPos: _activeMatchPos,
    );
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final composerOuterBg = isDark ? c.background : c.header;
    _scroll.lastListItemCount = vm.listItemCount;
    _scroll.lastOlderHeaderCount = vm.olderHeaderCount;

    return LayoutBuilder(
      builder: (context, paneConstraints) {
        final paneWidth = paneConstraints.maxWidth.isFinite
            ? paneConstraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final paneHeight = paneConstraints.maxHeight.isFinite
            ? paneConstraints.maxHeight
            : MediaQuery.sizeOf(context).height;
        final isNarrowHeader = paneWidth < 440;
        final useInlineWorkspaceTabs = vm.activeWorkspace != null &&
            vm.workspaceTabs.isNotEmpty &&
            paneWidth >= kiteonInlineTabStripMinWidth;
        final ultraWide = isUltraWideLayout(paneWidth);
        final horizontalListPad = paneWidth >= kiteonWideBreakpoint ? 18.0 : 14.0;
        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final headerScale = math.min(1.4, textScale);
        final headerReserve = widget.multiPaneCell
            ? (36.0 * headerScale)
            : ((widget.showBackButton ||
                        thread != null ||
                        vm.activeWorkspace != null
                    ? 56.0 * headerScale
                    : 0.0) +
                (_searchOpen
                    ? (52.0 + (vm.searchResult.errorCode != null ? 24.0 : 0.0)) *
                        headerScale
                    : 0.0));
        final queuedNow = (ctrl.sendQueueStore != null &&
                ctrl.activeHostKey != null &&
                effectiveTid != null)
            ? ctrl.sendQueueStore!.itemsFor(ctrl.activeHostKey!, effectiveTid)
            : const <QueuedPrompt>[];
        final hasQueue = queuedNow.isNotEmpty;
        final budget = ConversationBottomLayoutBudget.compute(
          paneHeight: paneHeight,
          headerReserve: headerReserve,
          multiPaneCell: widget.multiPaneCell,
          hasQueue: hasQueue,
          hasInteractionBanner: vm.hasInteractionBanner,
        );

        return Column(
          children: [
            if (widget.multiPaneCell)
              CompactMultiPaneHeader(
                paneIndex: widget.paneIndex ?? 0,
                focused: widget.isFocusedPane,
                strings: s,
                headerTitle: vm.headerTitle,
                isRunning: vm.isRunning,
                isWaitingPerm: vm.isWaitingPerm,
                isError: vm.effectiveStatus == 'error',
                hasDiffs: vm.allDiffs.isNotEmpty,
                onSwapThread: widget.onSwapThread,
                onOpenFullDiff: () => _openFullDiff(vm.allDiffs),
                onToggleMaximize: widget.onToggleMaximize,
                onClosePane: widget.onClosePane,
              )
            else if (widget.showBackButton ||
                thread != null ||
                vm.activeWorkspace != null)
              ConversationHeaderBar(
                controller: ctrl,
                strings: s,
                showBackButton: widget.showBackButton,
                isNarrowHeader: isNarrowHeader,
                headerTitle: vm.headerTitle,
                headerSubtitle: vm.headerSubtitle,
                cleanHostLabel: vm.cleanHostLabel,
                displayThreadEngineId: vm.displayThreadEngineId,
                activeWorkspace: vm.activeWorkspace,
                workspaceTabs: vm.workspaceTabs,
                useInlineWorkspaceTabs: useInlineWorkspaceTabs,
                isEmptyWorkspaceMode: vm.isEmptyWorkspaceMode,
                thread: thread,
                timeline: timeline,
                isCachedPreview: vm.isCachedPreview,
                isRunning: vm.isRunning,
                hasPerms: vm.hasPerms,
                tabDropdownOpen: _tabDropdownOpen,
                searchOpen: _searchOpen,
                showRestoreGridButton: widget.showRestoreGridButton,
                allDiffs: vm.allDiffs,
                onToggleMaximize: widget.onToggleMaximize,
                onToggleTabDropdown: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  final nextOpen = !_tabDropdownOpen;
                  setState(() {
                    _setTabDropdownOpen(nextOpen);
                    if (nextOpen) {
                      _searchOpen = false;
                      _contextCardOpen = false;
                    }
                  });
                },
                onSelectWorkspaceTab: (tid) {
                  if (_tabDropdownOpen) {
                    setState(() => _setTabDropdownOpen(false));
                  }
                  unawaited(ctrl.selectThread(tid));
                },
                onCreateTabInWorkspace: widget.onCreateTabInWorkspace,
                onToggleSearch: () {
                  setState(() {
                    _searchOpen = !_searchOpen;
                    _searchDismissedKeys.clear();
                    if (_searchOpen) {
                      _setTabDropdownOpen(false);
                    } else {
                      _scroll.cancelSearchRefine();
                      _searchQuery = '';
                      _searchController.clear();
                      _activeMatchPos = 0;
                    }
                  });
                },
                onOpenFullDiff: () => _openFullDiff(vm.allDiffs),
                onOpenEngineHandoff: (t) =>
                    unawaited(_openEngineHandoffSheet(t)),
                onRenameThread: widget.onRenameThread,
                onDeleteThread: widget.onDeleteThread,
                onRenameWorkspace: widget.onRenameWorkspace,
                onArchiveWorkspace: widget.onArchiveWorkspace,
                onShowNotice: _showNotice,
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
                      if (vm.isEmptyWorkspaceMode)
                        EmptyWorkspaceView(
                          workspace: vm.activeWorkspace!,
                          canMutate: ctrl.isConnected && !ctrl.isBusy,
                          strings: s,
                          onCreateTab: () => widget.onCreateTabInWorkspace
                              ?.call(vm.activeWorkspace!),
                          onRenameWorkspace: widget.onRenameWorkspace != null
                              ? () => widget.onRenameWorkspace
                                  ?.call(vm.activeWorkspace!)
                              : null,
                          onArchiveWorkspace: widget.onArchiveWorkspace != null
                              ? () => widget.onArchiveWorkspace
                                  ?.call(vm.activeWorkspace!)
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
                                activeMatchPosition: vm.clampedMatchPos,
                                matchCount: vm.matchIndices.length,
                                errorCode: vm.searchResult.errorCode,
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
                                  if (vm.matchIndices.isEmpty) return;
                                  final nextPos = (vm.clampedMatchPos -
                                          1 +
                                          vm.matchIndices.length) %
                                      vm.matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scroll.scrollToSearchEntry(
                                    vm.entries,
                                    vm.displayItems,
                                    vm.matchIndices[nextPos],
                                    nextPos,
                                  );
                                },
                                onNext: () {
                                  if (vm.matchIndices.isEmpty) return;
                                  final nextPos = (vm.clampedMatchPos + 1) %
                                      vm.matchIndices.length;
                                  setState(() {
                                    _activeMatchPos = nextPos;
                                    _searchDismissedKeys.clear();
                                  });
                                  _scroll.scrollToSearchEntry(
                                    vm.entries,
                                    vm.displayItems,
                                    vm.matchIndices[nextPos],
                                    nextPos,
                                  );
                                },
                                onClose: () {
                                  _scroll.cancelSearchRefine();
                                  setState(() {
                                    _searchOpen = false;
                                    _searchQuery = '';
                                    _searchController.clear();
                                    _activeMatchPos = 0;
                                    _searchDismissedKeys.clear();
                                  });
                                },
                              ),
                            if (vm.isThreadLoading && vm.entries.isNotEmpty)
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
                              child: ConversationTimelineViewport(
                                controller: ctrl,
                                scroll: _scroll,
                                strings: s,
                                listViewportKey: _listViewportKey,
                                thread: thread,
                                timeline: timeline,
                                trackedThreadId: _trackedThreadId,
                                entries: vm.entries,
                                displayItems: vm.displayItems,
                                showLoadingSkeleton: vm.showLoadingSkeleton,
                                showOlderHistoryHeader:
                                    vm.showOlderHistoryHeader,
                                isLoadingOlder: vm.isLoadingOlder,
                                olderHeaderCount: vm.olderHeaderCount,
                                showStarterCard: vm.showStarterCard,
                                showWorkingRow: vm.showWorkingRow,
                                listItemCount: vm.listItemCount,
                                horizontalListPad: horizontalListPad,
                                ultraWide: ultraWide,
                                textScale: textScale,
                                contextCardOpen: _contextCardOpen,
                                turnOpenMap: _turnOpenMap,
                                turnLiveCollapsedMap: _turnLiveCollapsedMap,
                                reasoningOpenMap: _reasoningOpenMap,
                                fabSnapRight: _fabSnapRight,
                                fabTop: _fabTop,
                                onDismissContextCard: () =>
                                    setState(() => _contextCardOpen = false),
                                onUnfocusPrompt: _promptFocusNode.unfocus,
                                onSelectStarterCommand: (cmd) {
                                  unawaited(HapticFeedback.selectionClick());
                                  final inserted = '/${cmd.name.trim()} ';
                                  if (widget.multiPaneCell) {
                                    widget.onInsertStarterCommand
                                        ?.call(inserted);
                                  } else {
                                    _insertIntoComposer(inserted,
                                        prependIfNonEmpty: true);
                                  }
                                },
                                buildDisplayItem: (displayItem) =>
                                    _buildDisplayItem(
                                  displayItem: displayItem,
                                  matchIndexSet: vm.matchIndexSet,
                                  activeEntryIdx: vm.activeEntryIdx,
                                  activeMatchInThought: vm.activeMatchInThought,
                                  allDiffs: vm.allDiffs,
                                ),
                                onFabSnapped: (snapRight, top) => setState(() {
                                  _fabSnapRight = snapRight;
                                  _fabTop = top;
                                }),
                                onTapJumpToBottom: () {
                                  setState(() => _scroll.markPinnedToBottom());
                                  _scroll.scrollToBottom(animate: true);
                                },
                                onLongPressQuickActions: () =>
                                    _showTurnQuickActions(
                                        vm.entries, vm.displayItems),
                              ),
                            ),
                            if (vm.hasInteractionBanner)
                              ConversationInteractionBanners(
                                pendingPermissions: vm.pendingPermissions,
                                unansweredTimelineQuestion:
                                    vm.unansweredTimelineQuestion,
                                strings: s,
                                multiPaneCell: widget.multiPaneCell,
                                maxPermHeight: budget.maxPermHeight,
                                replyingRequestIds: _replyingRequestIds,
                                sending: _sending,
                                codeHighlightEnabled:
                                    widget.codeHighlightEnabled,
                                onOpenFullDiff: (path) => _openFullDiff(
                                    vm.allDiffs,
                                    initialPath: path),
                                onOpenFullPlan: widget.onInspectPlan,
                                onReplyPermission: ({
                                  required requestId,
                                  required outcome,
                                  optionId,
                                  answers,
                                }) =>
                                    _replyPermission(
                                  requestId: requestId,
                                  outcome: outcome,
                                  optionId: optionId,
                                  answers: answers,
                                ),
                                onSubmitTimelineQuestionReply:
                                    (dismissKey, replyText) => unawaited(
                                  _submitTimelineQuestionReply(
                                      dismissKey, replyText),
                                ),
                                onDismissTimelineQuestion: (dismissKey) {
                                  setState(() {
                                    _caches.markTimelineQuestionDismissed(
                                      thread?.threadId,
                                      dismissKey,
                                    );
                                  });
                                },
                              ),
                            if (ctrl.sendQueueStore != null &&
                                ctrl.activeHostKey != null &&
                                effectiveTid != null)
                              ConversationQueueSection(
                                sendQueueStore: ctrl.sendQueueStore!,
                                activeHostKey: ctrl.activeHostKey!,
                                effectiveThreadId: effectiveTid,
                                hasQueue: hasQueue,
                                maxQueueHeight: budget.maxQueueHeight,
                                nonTimelineBudget: budget.nonTimelineBudget,
                                autoDrainEnabled: widget.autoDrainQueue,
                                strings: s,
                                onToggleAutoDrain: () {
                                  widget.onToggleAutoDrain?.call();
                                  if (!widget.autoDrainQueue) {
                                    // Turning auto-drain ON immediately checks whether this thread is idle.
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                      if (mounted) {
                                        unawaited(ctrl
                                            .triggerQueueDrain(effectiveTid));
                                      }
                                    });
                                  }
                                },
                                onEditItem: _editQueuedPrompt,
                                onRemoveItem: (id) =>
                                    ctrl.sendQueueStore!.remove(id),
                              ),
                            if (!widget.multiPaneCell)
                              ConversationComposerDock(
                                controller: ctrl,
                                promptController: widget.promptController,
                                promptFocusNode: _promptFocusNode,
                                strings: s,
                                thread: thread,
                                timeline: timeline,
                                composerOuterBg: composerOuterBg,
                                composerOuterBudget: budget.composerOuterBudget,
                                maxSlashHeight: budget.maxSlashHeight,
                                ultraWide: ultraWide,
                                contextCardOpen: _contextCardOpen,
                                contextUsed: vm.ctxUsed,
                                contextSize: vm.ctxSize,
                                contextRatio: vm.contextRatio,
                                modeId: vm.modeId,
                                localizedModeLabel: vm.localizedModeLabel,
                                composerModelShortName:
                                    vm.composerModelShortName,
                                composerThoughtLabel: vm.composerThoughtLabel,
                                composerBrandAsset: vm.composerBrandAsset,
                                statusColor: _composerStatusColor(ctrl, c),
                                isRunning: vm.isRunning,
                                sending: _sending || _queueing,
                                hasPendingAttachments:
                                    _pendingAttachments.isNotEmpty,
                                attachmentsBar:
                                    (ctrl.supportsImageAttachmentsFor(thread) &&
                                            _pendingAttachments.isNotEmpty)
                                        ? PendingAttachmentsBar(
                                            attachments: _pendingAttachments,
                                            onAnnotate: _annotateAttachment,
                                            onRemove: (i) => setState(() =>
                                                _pendingAttachments
                                                    .removeAt(i)),
                                          )
                                        : null,
                                onToggleContextCard: () => setState(
                                    () => _contextCardOpen = !_contextCardOpen),
                                onOpenModePicker: _openModePicker,
                                onOpenSessionControls: _openSessionControls,
                                onShowAddSheet: _showAddSheet,
                                onRequestFocusAfterSlash: () {
                                  WidgetsBinding.instance
                                      .addPostFrameCallback((_) {
                                    if (mounted) {
                                      _promptFocusNode.requestFocus();
                                    }
                                  });
                                },
                                onSend: () => unawaited(
                                    _submitPrompt(widget.promptController.text)),
                                onQueue: () => unawaited(_queueCurrentPrompt(
                                    widget.promptController.text)),
                                onStop: () => ctrl.cancelTurn(effectiveTid),
                              ),
                          ],
                        ),
                      if (_tabDropdownOpen && vm.activeWorkspace != null)
                        WorkspaceTabDropdownPanel(
                          workspace: vm.activeWorkspace!,
                          tabs: vm.workspaceTabs,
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
                                ?.call(vm.activeWorkspace!);
                          },
                          onRenameTab: widget.onRenameThread,
                          onDeleteTab: widget.onDeleteThread,
                          useArchiveSemantics: ctrl.usesArchiveDeleteSemantics,
                          onRenameWorkspace: widget.onRenameWorkspace != null
                              ? () {
                                  setState(() => _setTabDropdownOpen(false));
                                  widget.onRenameWorkspace
                                      ?.call(vm.activeWorkspace!);
                                }
                              : null,
                          onArchiveWorkspace: widget.onArchiveWorkspace != null
                              ? () {
                                  setState(() => _setTabDropdownOpen(false));
                                  widget.onArchiveWorkspace
                                      ?.call(vm.activeWorkspace!);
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
        );
    }
  }
}
