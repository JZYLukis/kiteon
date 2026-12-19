import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/send_queue_store.dart';
import '../state/server_queue_controller.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'brand_logo.dart';
import 'composer_dual_control_pills.dart';
import 'conversation_composer.dart';
import 'conversation_pane.dart';
import 'image_annotator_page.dart';
import 'session_controls_sheet.dart';
import 'slash_command_menu.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';

/// Supported wide-screen concurrent multi-pane layouts (ADR 0009).
enum MultiPaneLayoutMode {
  single,
  split2,
  split3TopTwo,
  split3BottomTwo,
  grid4;

  int get slotCount => switch (this) {
        MultiPaneLayoutMode.single => 1,
        MultiPaneLayoutMode.split2 => 2,
        MultiPaneLayoutMode.split3TopTwo => 3,
        MultiPaneLayoutMode.split3BottomTwo => 3,
        MultiPaneLayoutMode.grid4 => 4,
      };

  bool get isMultiPane => this != MultiPaneLayoutMode.single;

  bool get hasVerticalRowSplit =>
      this == MultiPaneLayoutMode.split3TopTwo ||
      this == MultiPaneLayoutMode.split3BottomTwo ||
      this == MultiPaneLayoutMode.grid4;

  bool isSlotInTopRow(int index) => switch (this) {
        MultiPaneLayoutMode.split3TopTwo => index == 0 || index == 1,
        MultiPaneLayoutMode.split3BottomTwo => index == 0,
        MultiPaneLayoutMode.grid4 => index == 0 || index == 1,
        MultiPaneLayoutMode.single || MultiPaneLayoutMode.split2 => false,
      };

  bool isSlotInBottomRow(int index) => switch (this) {
        MultiPaneLayoutMode.split3TopTwo => index == 2,
        MultiPaneLayoutMode.split3BottomTwo => index == 1 || index == 2,
        MultiPaneLayoutMode.grid4 => index == 2 || index == 3,
        MultiPaneLayoutMode.single || MultiPaneLayoutMode.split2 => false,
      };

  MultiPaneLayoutMode get nextExpandedMode => switch (this) {
        MultiPaneLayoutMode.single => MultiPaneLayoutMode.split2,
        MultiPaneLayoutMode.split2 => MultiPaneLayoutMode.split3TopTwo,
        MultiPaneLayoutMode.split3TopTwo => MultiPaneLayoutMode.grid4,
        MultiPaneLayoutMode.split3BottomTwo => MultiPaneLayoutMode.grid4,
        MultiPaneLayoutMode.grid4 => MultiPaneLayoutMode.grid4,
      };

  MultiPaneLayoutMode get shrunkModeAfterClose => switch (this) {
        MultiPaneLayoutMode.grid4 => MultiPaneLayoutMode.split3TopTwo,
        MultiPaneLayoutMode.split3TopTwo => MultiPaneLayoutMode.split2,
        MultiPaneLayoutMode.split3BottomTwo => MultiPaneLayoutMode.split2,
        MultiPaneLayoutMode.split2 => MultiPaneLayoutMode.single,
        MultiPaneLayoutMode.single => MultiPaneLayoutMode.single,
      };

  String localizedLabel(KiteonStrings s) => switch (this) {
        MultiPaneLayoutMode.single => s.multiPaneLayoutSingle,
        MultiPaneLayoutMode.split2 => s.multiPaneLayoutSplit2,
        MultiPaneLayoutMode.split3TopTwo => s.multiPaneLayoutSplit3TopTwo,
        MultiPaneLayoutMode.split3BottomTwo => s.multiPaneLayoutSplit3BottomTwo,
        MultiPaneLayoutMode.grid4 => s.multiPaneLayoutGrid4,
      };
}

/// Wide AppBar button + menu for switching between `1`, `2`, `3 (2+1)`,
/// `3 (1+2)`, and `4 (2x2)` concurrent agent panes.
class MultiPaneLayoutPickerButton extends StatelessWidget {
  const MultiPaneLayoutPickerButton({
    super.key,
    required this.mode,
    required this.strings,
    required this.onSelected,
    this.suspendedByOverlay = false,
  });

  final MultiPaneLayoutMode mode;
  final KiteonStrings strings;
  final ValueChanged<MultiPaneLayoutMode> onSelected;
  final bool suspendedByOverlay;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final showActiveAccent = mode.isMultiPane && !suspendedByOverlay;
    return PopupMenuButton<MultiPaneLayoutMode>(
      key: const Key('multi_pane_layout_btn'),
      tooltip: strings.multiPaneLayoutTooltip,
      position: PopupMenuPosition.under,
      onSelected: onSelected,
      icon: _LayoutGlyph(
        mode: suspendedByOverlay ? MultiPaneLayoutMode.single : mode,
        size: 19,
        color: showActiveAccent ? c.brandAccent : c.foreground,
      ),
      itemBuilder: (menuCtx) {
        final mc = menuCtx.colors;
        return MultiPaneLayoutMode.values.map((candidate) {
          final active = candidate == mode;
          return PopupMenuItem<MultiPaneLayoutMode>(
            key: Key('multi_pane_mode_${candidate.name}'),
            value: candidate,
            child: Row(
              children: [
                _LayoutGlyph(
                  mode: candidate,
                  size: 17,
                  color: active ? mc.brandAccent : mc.foregroundSubtle,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    candidate.localizedLabel(strings),
                    style: TextStyle(
                      fontSize: AppType.uiSm,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      color: active ? mc.brandAccent : mc.foreground,
                    ),
                  ),
                ),
                if (active)
                  Icon(Icons.check, size: 16, color: mc.brandAccent),
              ],
            ),
          );
        }).toList(growable: false);
      },
    );
  }
}

class _LayoutGlyph extends StatelessWidget {
  const _LayoutGlyph({
    required this.mode,
    required this.size,
    required this.color,
  });

  final MultiPaneLayoutMode mode;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _LayoutGlyphPainter(mode: mode, color: color),
    );
  }
}

class _LayoutGlyphPainter extends CustomPainter {
  _LayoutGlyphPainter({required this.mode, required this.color});

  final MultiPaneLayoutMode mode;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeJoin = StrokeJoin.round;
    final pad = 1.2;
    final rect = Rect.fromLTWH(
      pad,
      pad,
      size.width - pad * 2,
      size.height - pad * 2,
    );
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(2.6));
    canvas.drawRRect(rrect, stroke);

    final midX = rect.left + rect.width / 2;
    final midY = rect.top + rect.height / 2;
    switch (mode) {
      case MultiPaneLayoutMode.single:
        break;
      case MultiPaneLayoutMode.split2:
        canvas.drawLine(Offset(midX, rect.top), Offset(midX, rect.bottom), stroke);
        break;
      case MultiPaneLayoutMode.split3TopTwo:
        canvas.drawLine(Offset(rect.left, midY), Offset(rect.right, midY), stroke);
        canvas.drawLine(Offset(midX, rect.top), Offset(midX, midY), stroke);
        break;
      case MultiPaneLayoutMode.split3BottomTwo:
        canvas.drawLine(Offset(rect.left, midY), Offset(rect.right, midY), stroke);
        canvas.drawLine(Offset(midX, midY), Offset(midX, rect.bottom), stroke);
        break;
      case MultiPaneLayoutMode.grid4:
        canvas.drawLine(Offset(rect.left, midY), Offset(rect.right, midY), stroke);
        canvas.drawLine(Offset(midX, rect.top), Offset(midX, rect.bottom), stroke);
        break;
    }
  }

  @override
  bool shouldRepaint(_LayoutGlyphPainter old) =>
      old.mode != mode || old.color != color;
}

/// Shows a wide-adaptive thread picker sheet to assign or swap a thread in a
/// multi-pane slot.
Future<({String? threadId, bool createNew})?> showMultiPaneThreadPickerSheet({
  required BuildContext context,
  required SessionController controller,
  required List<String?> currentSlots,
  required int targetPaneIndex,
  required KiteonStrings strings,
  DateTime? now,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<({String? threadId, bool createNew})>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      var dismissedForFold = false;
      return ListenableBuilder(
        listenable: controller,
        builder: (listCtx, _) {
          // Auto-dismiss wide-only multi-pane picker when folded to < 600dp.
          if (!isWideLayout(MediaQuery.sizeOf(listCtx).width)) {
            if (!dismissedForFold) {
              dismissedForFold = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (sheetCtx.mounted && Navigator.of(sheetCtx).canPop()) {
                  Navigator.of(sheetCtx).pop();
                }
              });
            }
            return const SizedBox.shrink();
          }
          final c = listCtx.colors;
          final threads = controller.threads;
          final maxH = MediaQuery.sizeOf(listCtx).height * 0.78;
          final currentTid = targetPaneIndex < currentSlots.length
              ? currentSlots[targetPaneIndex]
              : null;

          final slotTiles = threads.map((t) {
            final assignedIdx = currentSlots.indexOf(t.threadId);
            final isHere = assignedIdx == targetPaneIndex;
            final title =
                threadDisplayTitle(t, fallback: strings.otherWorkspace);
            final rel = formatRelativeTime(t.updatedAt, strings, now: now);
            final st = controller.displayStatusForThread(t);
            final isRunning = st == 'running';
            final isWaiting = st == 'waiting_permission';
            return Material(
              color: isHere
                  ? c.brandAccent.withValues(alpha: AppAlpha.faint)
                  : c.surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                side: BorderSide(
                  color: isHere ? c.brandAccent : c.borderFaint,
                ),
              ),
              child: InkWell(
                key: Key('pane_picker_thread_${t.threadId}'),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: () => Navigator.of(sheetCtx)
                    .pop((threadId: t.threadId, createNew: false)),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 18,
                        child: isRunning
                            ? SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: c.running,
                                ),
                              )
                            : isWaiting
                                ? Icon(Icons.front_hand_outlined,
                                    size: 13, color: c.interactionAskForeground)
                                : Icon(
                                    Icons.chat_bubble_outline,
                                    size: 13,
                                    color: isHere
                                        ? c.brandAccent
                                        : c.foregroundSubtlest,
                                  ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiSm,
                                fontWeight:
                                    isHere ? FontWeight.w700 : FontWeight.w500,
                                color: c.foreground,
                              ),
                            ),
                            Text(
                              rel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (assignedIdx >= 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: isHere ? c.brandAccent : c.header,
                            borderRadius:
                                BorderRadius.circular(AppRadius.pill),
                            border:
                                isHere ? null : Border.all(color: c.border),
                          ),
                          child: Text(
                            strings.multiPaneSlotBadge(assignedIdx + 1),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: isHere
                                  ? c.onBrandAccent
                                  : c.foregroundSubtle,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          }).toList(growable: false);

          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxH),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  key: const Key('multi_pane_thread_picker_sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${strings.multiPaneChooseThreadTitle} · ${strings.multiPaneSlotBadge(targetPaneIndex + 1)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: AppType.uiLg,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (controller.isConnected && !controller.isBusy)
                          TextButton.icon(
                            key: const Key('pane_picker_new_thread_btn'),
                            onPressed: () => Navigator.of(sheetCtx)
                                .pop((threadId: currentTid, createNew: true)),
                            icon: const Icon(Icons.add, size: 16),
                            label: Text(strings.newThreadShort),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (slotTiles.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Text(
                          strings.noThreadsYet,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: c.foregroundSubtle),
                        ),
                      )
                    else
                      Flexible(
                        child: SingleChildScrollView(
                          child: WideTwoColumnGrid(
                            children: slotTiles,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

class _DockPendingAttachment {
  const _DockPendingAttachment({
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

/// Multi-pane concurrent agent cockpit (`2`, `3 [2+1 / 1+2]`, `4 [2x2]`) with:
/// - Zero per-cell embedded composers (single global bottom reply strip)
/// - Focus-aware row spatial avoidance (top-row focus overlays bottom row;
///   bottom-row focus lifts bottom row cleanly above composer + keyboard)
/// - Native vertical `DisplayFeature` hinge snapping on side-by-side splits
/// - Stable per-slot `GlobalKey`s so scroll positions survive focus/typing shifts
class MultiPaneCockpitWorkspace extends StatefulWidget {
  const MultiPaneCockpitWorkspace({
    super.key,
    required this.controller,
    required this.promptController,
    required this.strings,
    required this.mode,
    required this.paneSlots,
    required this.focusedPaneIndex,
    required this.replyExpanded,
    this.imeBottomInset = 0.0,
    required this.onReplyExpandedChanged,
    required this.leftOffsetPx,
    required this.onFocusPane,
    required this.onToggleMaximize,
    required this.onClosePane,
    required this.onSwapPaneThread,
    required this.onCreateThreadForPane,
    required this.onInspectDiff,
    required this.onInspectSubagent,
    required this.onInspectPlan,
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
    this.now,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final MultiPaneLayoutMode mode;
  final List<String?> paneSlots;
  final int focusedPaneIndex;
  final bool replyExpanded;
  final double imeBottomInset;
  final ValueChanged<bool> onReplyExpandedChanged;
  final double leftOffsetPx;
  final ValueChanged<int> onFocusPane;
  final ValueChanged<int> onToggleMaximize;
  final ValueChanged<int> onClosePane;
  final ValueChanged<int> onSwapPaneThread;
  final ValueChanged<int> onCreateThreadForPane;
  final void Function(String threadId, List<DiffContent> diffs,
      {String? initialPath}) onInspectDiff;
  final void Function(String threadId, TimelineEntry entry) onInspectSubagent;
  final void Function(String threadId, String title, String markdown)
      onInspectPlan;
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
  final DateTime? now;

  @override
  State<MultiPaneCockpitWorkspace> createState() =>
      _MultiPaneCockpitWorkspaceState();
}

class _MultiPaneCockpitWorkspaceState extends State<MultiPaneCockpitWorkspace> {
  final Map<String, GlobalKey> _threadPaneKeys = {};
  final List<GlobalKey> _emptySlotKeys =
      List<GlobalKey>.generate(4, (_) => GlobalKey(), growable: false);
  final FocusNode _promptFocusNode = FocusNode();
  final Map<String, String> _ephemeralDrafts = {};
  final List<_DockPendingAttachment> _pendingAttachments = [];
  final Map<int, ({Offset pos, String? threadId})> _cellPointerDown = {};

  bool _sending = false;
  bool _queueing = false;
  bool _restoringDraft = false;
  bool _contextCardOpen = false;
  bool _suppressNextPointerFocus = false;
  bool _sawImeOpenWhileExpanded = false;
  bool _imeCollapseScheduled = false;
  int _composerModalOpenCount = 0;
  String? _draftHostKey;
  String? _draftThreadId;

  GlobalKey _keyForThread(String tid) =>
      _threadPaneKeys.putIfAbsent(tid, () => GlobalKey());

  static String _sanitizeDockAttachmentName(String? raw, String mimeType) {
    final cleaned = (raw ?? '')
        .replaceAll(RegExp(r'[\x00-\x1f/\\]+'), '_')
        .trim();
    if (cleaned.isNotEmpty) {
      return cleaned.length > 80 ? cleaned.substring(0, 80) : cleaned;
    }
    return switch (mimeType) {
      'image/jpeg' => 'image.jpg',
      'image/webp' => 'image.webp',
      'image/gif' => 'image.gif',
      _ => 'image.png',
    };
  }

  String? get _focusedThreadId {
    if (widget.focusedPaneIndex < 0 ||
        widget.focusedPaneIndex >= widget.paneSlots.length) {
      return null;
    }
    return widget.paneSlots[widget.focusedPaneIndex];
  }

  ThreadSummary? get _focusedThread {
    final tid = _focusedThreadId;
    return tid != null ? widget.controller.threadById(tid) : null;
  }

  ThreadTimelineState? get _focusedTimeline {
    final tid = _focusedThreadId;
    return tid != null ? widget.controller.timelineFor(tid) : null;
  }

  @override
  void initState() {
    super.initState();
    widget.promptController.addListener(_onPromptChanged);
    _draftHostKey = widget.controller.activeHostKey;
    _draftThreadId = _focusedThreadId;
    _restoreDraftForFocusedThread();
  }

  @override
  void didUpdateWidget(covariant MultiPaneCockpitWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.promptController != widget.promptController) {
      oldWidget.promptController.removeListener(_onPromptChanged);
      widget.promptController.addListener(_onPromptChanged);
    }
    final nextHost = widget.controller.activeHostKey;
    final nextTid = _focusedThreadId;
    final activeTids = widget.paneSlots.whereType<String>().toSet();
    _threadPaneKeys.removeWhere((tid, _) => !activeTids.contains(tid));
    if (nextHost != _draftHostKey || nextTid != _draftThreadId) {
      _draftHostKey = nextHost;
      _draftThreadId = nextTid;
      _pendingAttachments.clear();
      _contextCardOpen = false;
      _restoreDraftForFocusedThread();
    }
    if (!oldWidget.replyExpanded && widget.replyExpanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.replyExpanded) {
          _promptFocusNode.requestFocus();
        }
      });
    } else if (oldWidget.replyExpanded && !widget.replyExpanded) {
      _contextCardOpen = false;
      _sawImeOpenWhileExpanded = false;
      _imeCollapseScheduled = false;
      _promptFocusNode.unfocus();
    }
  }

  @override
  void dispose() {
    widget.promptController.removeListener(_onPromptChanged);
    _promptFocusNode.dispose();
    super.dispose();
  }

  void _onPromptChanged() {
    if (_restoringDraft) return;
    final tid = _focusedThreadId;
    if (tid == null) return;
    final hostKey = widget.controller.activeHostKey;
    final text = widget.promptController.text;
    final store = widget.controller.draftStore;
    if (store != null && hostKey != null && hostKey.isNotEmpty) {
      store.setDraft(hostKey, tid, text);
    } else {
      if (text.trim().isEmpty) {
        _ephemeralDrafts.remove(tid);
      } else {
        _ephemeralDrafts[tid] = text;
      }
    }
  }

  void _restoreDraftForFocusedThread() {
    final tid = _focusedThreadId;
    final hostKey = widget.controller.activeHostKey;
    final store = widget.controller.draftStore;
    final draft = tid == null
        ? ''
        : (store != null && hostKey != null && hostKey.isNotEmpty)
            ? store.draftFor(hostKey, tid)
            : (_ephemeralDrafts[tid] ?? '');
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

  void _collapseReplyDock() {
    _sawImeOpenWhileExpanded = false;
    _imeCollapseScheduled = false;
    if (!widget.replyExpanded) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _contextCardOpen = false);
    widget.onReplyExpandedChanged(false);
  }

  Future<T?> _runWithComposerModal<T>(Future<T> Function() action) async {
    _composerModalOpenCount++;
    _sawImeOpenWhileExpanded = false;
    _imeCollapseScheduled = false;
    try {
      return await action();
    } finally {
      _composerModalOpenCount = math.max(0, _composerModalOpenCount - 1);
    }
  }

  void _showNotice(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _insertSlashTriggerIntoComposer() {
    final ctrl = widget.promptController;
    final current = ctrl.text;
    final trimmedLeft = current.trimLeft();
    final String nextText;
    if (trimmedLeft.isEmpty) {
      nextText = '/';
    } else if (trimmedLeft.startsWith('/')) {
      nextText = trimmedLeft;
    } else {
      nextText = '/ $trimmedLeft';
    }
    ctrl.value = TextEditingValue(
      text: nextText,
      selection: const TextSelection.collapsed(offset: 1),
    );
    _promptFocusNode.requestFocus();
  }

  Future<void> _submitFocusedPrompt(String text) async {
    final tid = _focusedThreadId;
    if (_sending || tid == null) return;
    final hasText = text.trim().isNotEmpty;
    final hasAtts = _pendingAttachments.isNotEmpty;
    if (!hasText && !hasAtts) return;

    final protocolAtts = _pendingAttachments
        .map((a) => a.toProtocolAttachment())
        .toList(growable: false);
    final hostKey = widget.controller.activeHostKey;

    setState(() => _sending = true);
    try {
      final activeThread = widget.controller.threadById(tid);
      final activeTimeline = widget.controller.timelineFor(tid);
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
        threadId: tid,
        delivery: delivery,
      );
      if (ok) {
        if (hostKey != null && hostKey.isNotEmpty) {
          widget.controller.draftStore?.clearDraft(hostKey, tid);
        }
        _ephemeralDrafts.remove(tid);
        final stillSame = widget.controller.activeHostKey == hostKey &&
            _focusedThreadId == tid;
        if (stillSame && widget.promptController.text == text) {
          widget.promptController.clear();
        }
        if (mounted) {
          unawaited(HapticFeedback.lightImpact().catchError((Object _) {}));
          if (stillSame) {
            setState(() {
              _pendingAttachments.clear();
              _contextCardOpen = false;
            });
          }
          _collapseReplyDock();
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

  Future<void> _queueFocusedPrompt(String text) async {
    if (_queueing || _sending) return;
    final tid = _focusedThreadId;
    if (tid == null) return;
    final hasText = text.trim().isNotEmpty;
    final hasAtts = _pendingAttachments.isNotEmpty;
    if (!hasText && !hasAtts) return;

    final protocolAtts = _pendingAttachments
        .map((a) => a.toProtocolAttachment())
        .toList(growable: false);
    final hostKey = widget.controller.activeHostKey;
    setState(() => _queueing = true);
    try {
      final activeThread = widget.controller.threadById(tid);
      final activeTimeline = widget.controller.timelineFor(tid);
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
          threadId: tid,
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
        if (hostKey != null && hostKey.isNotEmpty) {
          widget.controller.draftStore?.clearDraft(hostKey, tid);
        }
        _ephemeralDrafts.remove(tid);
        final stillSame = widget.controller.activeHostKey == hostKey &&
            _focusedThreadId == tid;
        if (stillSame && widget.promptController.text == text) {
          widget.promptController.clear();
        }
        if (mounted) {
          if (stillSame) setState(() => _pendingAttachments.clear());
          _collapseReplyDock();
        }
        return;
      }
      final queued = await widget.controller.enqueuePrompt(
        text,
        attachments: protocolAtts,
        threadId: tid,
      );
      if (queued == null) {
        if (mounted) {
          _showNotice(widget.strings.queueFullError);
        }
        return;
      }
      if (hostKey != null && hostKey.isNotEmpty) {
        widget.controller.draftStore?.clearDraft(hostKey, tid);
      }
      _ephemeralDrafts.remove(tid);
      final stillSame =
          widget.controller.activeHostKey == hostKey && _focusedThreadId == tid;
      if (stillSame && widget.promptController.text == text) {
        widget.promptController.clear();
      }
      if (mounted) {
        if (stillSame) {
          setState(() => _pendingAttachments.clear());
        }
        _collapseReplyDock();
      }
    } finally {
      if (mounted) {
        setState(() => _queueing = false);
      }
    }
  }

  Future<void> _editQueuedPromptFromCell(
      int slotIndex, QueuedPrompt item) async {
    final queue = widget.controller.sendQueueStore;
    if (queue == null) return;
    final origHostKey = widget.controller.activeHostKey;
    final cellTid =
        slotIndex < widget.paneSlots.length ? widget.paneSlots[slotIndex] : null;
    if (cellTid == null) return;
    final preThread = widget.controller.threadById(cellTid);
    if (preThread == null) return;
    if (item.attachments.isNotEmpty &&
        !widget.controller.supportsImageAttachmentsFor(preThread)) {
      if (mounted) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    await queue.remove(item.id);
    final targetThread = widget.controller.threadById(cellTid);
    if (!mounted ||
        widget.controller.activeHostKey != origHostKey ||
        !widget.paneSlots.contains(cellTid) ||
        targetThread == null ||
        (item.attachments.isNotEmpty &&
            !widget.controller.supportsImageAttachmentsFor(targetThread))) {
      await queue.requeueFront(item);
      if (mounted &&
          item.attachments.isNotEmpty &&
          targetThread != null &&
          !widget.controller.supportsImageAttachmentsFor(targetThread)) {
        _showNotice(widget.strings.queueEditAttachmentsUnsupportedError);
      }
      return;
    }
    final restored = <_DockPendingAttachment>[];
    for (final a in item.attachments) {
      try {
        restored.add(_DockPendingAttachment(
          bytes: Uint8List.fromList(base64Decode(a.data)),
          mimeType: a.mimeType,
          fileName: _sanitizeDockAttachmentName(a.fileName, a.mimeType),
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
    // Persist the edited text directly under cellTid and pre-sync _draftThreadId
    // BEFORE shifting focus so didUpdateWidget never clobbers the restored text
    // or attachments with cellTid's older draft, nor writes into the previous
    // focused thread's draft.
    final store = widget.controller.draftStore;
    if (store != null && origHostKey != null && origHostKey.isNotEmpty) {
      store.setDraft(origHostKey, cellTid, item.text);
    } else {
      if (item.text.trim().isEmpty) {
        _ephemeralDrafts.remove(cellTid);
      } else {
        _ephemeralDrafts[cellTid] = item.text;
      }
    }
    _draftHostKey = origHostKey;
    _draftThreadId = cellTid;
    _restoringDraft = true;
    try {
      widget.promptController.value = TextEditingValue(
        text: item.text,
        selection: TextSelection.collapsed(offset: item.text.length),
      );
    } finally {
      _restoringDraft = false;
    }
    setState(() {
      _pendingAttachments
        ..clear()
        ..addAll(restored.take(maxPromptAttachments));
      _contextCardOpen = false;
    });
    final liveSlot = widget.paneSlots.indexOf(cellTid);
    if (liveSlot >= 0) {
      widget.onFocusPane(liveSlot);
    }
    widget.onReplyExpandedChanged(true);
  }

  void _reuseUserPromptFromCell(int slotIndex, String promptText) {
    final cellTid =
        slotIndex < widget.paneSlots.length ? widget.paneSlots[slotIndex] : null;
    if (cellTid == null) return;
    final hostKey = widget.controller.activeHostKey;
    final store = widget.controller.draftStore;
    final prevDraft = cellTid == _focusedThreadId
        ? widget.promptController.text
        : ((store != null && hostKey != null && hostKey.isNotEmpty)
            ? store.draftFor(hostKey, cellTid)
            : (_ephemeralDrafts[cellTid] ?? ''));
    if (store != null && hostKey != null && hostKey.isNotEmpty) {
      store.setDraft(hostKey, cellTid, promptText);
    } else {
      _ephemeralDrafts[cellTid] = promptText;
    }
    final switchingThread =
        hostKey != _draftHostKey || cellTid != _draftThreadId;
    _draftHostKey = hostKey;
    _draftThreadId = cellTid;
    if (switchingThread && (_pendingAttachments.isNotEmpty || _contextCardOpen)) {
      setState(() {
        _pendingAttachments.clear();
        _contextCardOpen = false;
      });
    }
    _restoringDraft = true;
    try {
      widget.promptController.value = TextEditingValue(
        text: promptText,
        selection: TextSelection.collapsed(offset: promptText.length),
      );
    } finally {
      _restoringDraft = false;
    }
    widget.onFocusPane(slotIndex);
    widget.onReplyExpandedChanged(true);
    if (prevDraft.trim().isNotEmpty && prevDraft != promptText && mounted) {
      final s = widget.strings;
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
              if (store != null && hostKey != null && hostKey.isNotEmpty) {
                store.setDraft(hostKey, cellTid, prevDraft);
              } else {
                _ephemeralDrafts[cellTid] = prevDraft;
              }
              if (_focusedThreadId == cellTid &&
                  widget.controller.activeHostKey == hostKey) {
                _restoringDraft = true;
                try {
                  widget.promptController.value = TextEditingValue(
                    text: prevDraft,
                    selection:
                        TextSelection.collapsed(offset: prevDraft.length),
                  );
                } finally {
                  _restoringDraft = false;
                }
              }
              setState(() {});
            },
          ),
        ),
      );
    }
  }

  void _insertStarterCommandFromCell(int slotIndex, String commandPrefix) {
    final cellTid =
        slotIndex < widget.paneSlots.length ? widget.paneSlots[slotIndex] : null;
    if (cellTid == null) return;
    final hostKey = widget.controller.activeHostKey;
    final store = widget.controller.draftStore;
    final currentDraft = (store != null && hostKey != null && hostKey.isNotEmpty)
        ? store.draftFor(hostKey, cellTid)
        : (_ephemeralDrafts[cellTid] ?? '');
    final nextText = currentDraft.trim().isEmpty
        ? commandPrefix
        : '$commandPrefix$currentDraft';
    if (store != null && hostKey != null && hostKey.isNotEmpty) {
      store.setDraft(hostKey, cellTid, nextText);
    } else {
      _ephemeralDrafts[cellTid] = nextText;
    }
    final switchingThread =
        hostKey != _draftHostKey || cellTid != _draftThreadId;
    _draftHostKey = hostKey;
    _draftThreadId = cellTid;
    if (switchingThread && (_pendingAttachments.isNotEmpty || _contextCardOpen)) {
      setState(() {
        _pendingAttachments.clear();
        _contextCardOpen = false;
      });
    }
    _restoringDraft = true;
    try {
      widget.promptController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: commandPrefix.length),
      );
    } finally {
      _restoringDraft = false;
    }
    widget.onFocusPane(slotIndex);
    widget.onReplyExpandedChanged(true);
  }

  Future<void> _pickImageForFocused() async {
    final thread = _focusedThread;
    final tid = _focusedThreadId;
    if (tid == null || !widget.controller.supportsImageAttachmentsFor(thread)) {
      return;
    }
    final s = widget.strings;
    if (_pendingAttachments.length >= maxPromptAttachments) {
      _showNotice(s.attachmentLimitError);
      return;
    }
    final origHostKey = widget.controller.activeHostKey;
    PickedImageData? picked;
    try {
      picked = await _runWithComposerModal<PickedImageData?>(() async {
        if (widget.onPickImage != null) {
          return widget.onPickImage!();
        }
        final xfile = await ImagePicker().pickImage(
          source: ImageSource.gallery,
          maxWidth: 1600,
          maxHeight: 1600,
          imageQuality: 85,
        );
        if (xfile == null) return null;
        final bytes = await xfile.readAsBytes();
        final detected = detectAllowedImageMime(bytes);
        if (detected == null) {
          _showNotice(s.attachmentUnsupportedError);
          return null;
        }
        return PickedImageData(
            bytes: bytes, mimeType: detected, fileName: xfile.name);
      });
    } catch (_) {
      return;
    }
    if (!mounted ||
        picked == null ||
        widget.controller.activeHostKey != origHostKey ||
        _focusedThreadId != tid) {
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
      _pendingAttachments.add(_DockPendingAttachment(
        bytes: picked!.bytes,
        mimeType: detectedMime,
        fileName: _sanitizeDockAttachmentName(picked.fileName, detectedMime),
      ));
    });
  }

  Future<void> _annotateAttachment(int index) async {
    if (index < 0 || index >= _pendingAttachments.length) return;
    final origHostKey = widget.controller.activeHostKey;
    final origTid = _focusedThreadId;
    final original = _pendingAttachments[index];
    final annotated = await _runWithComposerModal<Uint8List?>(
      () => Navigator.of(context).push<Uint8List>(
        MaterialPageRoute<Uint8List>(
          builder: (_) => ImageAnnotatorPage(
            imageBytes: original.bytes,
            strings: widget.strings,
          ),
        ),
      ),
    );
    if (!mounted ||
        annotated == null ||
        identical(annotated, original.bytes) ||
        widget.controller.activeHostKey != origHostKey ||
        _focusedThreadId != origTid) {
      return;
    }
    final b64Len = ((annotated.length + 2) ~/ 3) * 4;
    if (b64Len == 0 || b64Len > maxAttachmentBase64Chars) {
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
        _pendingAttachments[index] = _DockPendingAttachment(
          bytes: annotated,
          mimeType: mime,
          fileName: _sanitizeDockAttachmentName(nextName, mime),
        );
      }
    });
  }

  void _showAddSheetForFocused() {
    final ctrl = widget.controller;
    final thread = _focusedThread;
    final allowImages = ctrl.supportsImageAttachmentsFor(thread);
    final allowSlash = ctrl.supportsCommandsAndContextFor(thread);
    if (!allowImages && !allowSlash) return;
    final s = widget.strings;
    unawaited(_runWithComposerModal<void>(() {
      FocusManager.instance.primaryFocus?.unfocus();
      return showModalBottomSheet<void>(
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
                          unawaited(_pickImageForFocused());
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
    }));
  }

  Widget? _buildPendingAttachmentsBar(AppColors c) {
    if (!widget.controller.supportsImageAttachmentsFor(_focusedThread) ||
        _pendingAttachments.isEmpty) {
      return null;
    }
    return SizedBox(
      height: 76,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(top: 10, right: 10),
        itemCount: _pendingAttachments.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final att = _pendingAttachments[i];
          return Stack(
            clipBehavior: Clip.none,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: () => _annotateAttachment(i),
                child: Container(
                  width: 58,
                  height: 58,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: c.border),
                    color: c.surface,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Image.memory(att.bytes, fit: BoxFit.cover),
                ),
              ),
              Positioned(
                top: -10,
                right: -10,
                child: InkWell(
                  key: Key('dock_remove_attachment_$i'),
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
                          color: c.background,
                          shape: BoxShape.circle,
                          border: Border.all(color: c.border),
                        ),
                        child: Icon(Icons.close, size: 12, color: c.foreground),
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

  Widget _buildPaneCell(BuildContext context, int slotIndex) {
    final c = context.colors;
    final s = widget.strings;
    final tid =
        slotIndex < widget.paneSlots.length ? widget.paneSlots[slotIndex] : null;
    final focused = slotIndex == widget.focusedPaneIndex;

    final inner = tid == null
        ? _MultiPaneEmptySlot(
            key: _emptySlotKeys[slotIndex],
            paneIndex: slotIndex,
            focused: focused,
            strings: s,
            canCreate:
                widget.controller.isConnected && !widget.controller.isBusy,
            onChooseThread: () {
              _suppressNextPointerFocus = true;
              widget.onSwapPaneThread(slotIndex);
            },
            onCreateThread: () {
              _suppressNextPointerFocus = true;
              widget.onCreateThreadForPane(slotIndex);
            },
            onClosePane: () {
              _suppressNextPointerFocus = true;
              widget.onClosePane(slotIndex);
            },
          )
        : ConversationPane(
            key: _keyForThread(tid),
            controller: widget.controller,
            promptController: widget.promptController,
            strings: s,
            showBackButton: false,
            hostLabel: widget.hostLabel,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            followStreamingOutput: widget.followStreamingOutput,
            toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
            groupConsecutiveTools: widget.groupConsecutiveTools,
            groupFailedTools: widget.groupFailedTools,
            autoDrainQueue: widget.autoDrainQueue,
            onToggleAutoDrain: widget.onToggleAutoDrain,
            onPickImage: widget.onPickImage,
            onRenameThread: widget.onRenameThread,
            onDeleteThread: widget.onDeleteThread,
            threadId: tid,
            multiPaneCell: true,
            isFocusedPane: focused,
            paneIndex: slotIndex,
            onToggleMaximize: () {
              _suppressNextPointerFocus = true;
              widget.onToggleMaximize(slotIndex);
            },
            onClosePane: () {
              _suppressNextPointerFocus = true;
              widget.onClosePane(slotIndex);
            },
            onSwapThread: () {
              _suppressNextPointerFocus = true;
              widget.onSwapPaneThread(slotIndex);
            },
            onEditQueuedPrompt: (item) {
              _suppressNextPointerFocus = true;
              unawaited(_editQueuedPromptFromCell(slotIndex, item));
            },
            onInsertStarterCommand: (cmd) {
              _suppressNextPointerFocus = true;
              _insertStarterCommandFromCell(slotIndex, cmd);
            },
            onReuseUserPrompt: (promptText) {
              _suppressNextPointerFocus = true;
              _reuseUserPromptFromCell(slotIndex, promptText);
            },
            onReplyAsyncQuestion: () {
              _suppressNextPointerFocus = true;
              widget.onFocusPane(slotIndex);
              widget.onReplyExpandedChanged(true);
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _promptFocusNode.requestFocus();
              });
            },
            onInspectDiff: (diffs, {initialPath}) {
              _suppressNextPointerFocus = true;
              widget.onInspectDiff(tid, diffs, initialPath: initialPath);
            },
            onInspectSubagent: (entry) {
              _suppressNextPointerFocus = true;
              widget.onInspectSubagent(tid, entry);
            },
            onInspectPlan: (title, markdown) {
              _suppressNextPointerFocus = true;
              widget.onInspectPlan(tid, title, markdown);
            },
            now: widget.now,
          );

    final thread = tid != null ? widget.controller.threadById(tid) : null;
    final timeline = tid != null ? widget.controller.timelineFor(tid) : null;
    final needsInput = tid != null &&
        (thread?.status == 'waiting_permission' ||
            (timeline?.pendingPermissions.isNotEmpty ?? false));
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (ev) {
        _suppressNextPointerFocus = false;
        _cellPointerDown[slotIndex] = (pos: ev.position, threadId: tid);
      },
      onPointerUp: (ev) {
        final down = _cellPointerDown.remove(slotIndex);
        if (down == null) return;
        if (_suppressNextPointerFocus) {
          _suppressNextPointerFocus = false;
          return;
        }
        if ((ev.position - down.pos).distance < 12.0 &&
            !focused &&
            slotIndex < widget.paneSlots.length) {
          // Defer one microtask so header actions (close, swap, maximize,
          // inspect) can set _suppressNextPointerFocus before focus shifts.
          Future<void>.microtask(() {
            if (_suppressNextPointerFocus) {
              _suppressNextPointerFocus = false;
              return;
            }
            if (mounted &&
                slotIndex < widget.paneSlots.length &&
                widget.paneSlots[slotIndex] == down.threadId &&
                widget.focusedPaneIndex != slotIndex) {
              widget.onFocusPane(slotIndex);
            }
          });
        }
      },
      onPointerCancel: (_) {
        _cellPointerDown.remove(slotIndex);
      },
      child: DecoratedBox(
        key: Key('multi_pane_cell_$slotIndex'),
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border.all(
            color: needsInput ? c.interactionAskForeground : (focused ? c.brandAccent : c.borderFaint),
            width: needsInput || focused ? 1.5 : 0.75,
          ),
        ),
        child: inner,
      ),
    );
  }

  Widget _buildTwoColumnRow({
    required BuildContext context,
    required String rowId,
    required int leftIndex,
    required int rightIndex,
    required DisplayHingeGeometry? hinge,
    required double availWidth,
  }) {
    final c = context.colors;
    final leftCell = _buildPaneCell(context, leftIndex);
    final rightCell = _buildPaneCell(context, rightIndex);

    if (hinge != null) {
      final dividerW = math.max(4.0, hinge.gapWidth);
      final localLeftW = hinge.leftPaneWidth - widget.leftOffsetPx;
      final localRightW = availWidth - localLeftW - dividerW;
      if (localLeftW >= 200.0 && localRightW >= 200.0) {
        return Row(
          key: Key('multi_pane_hinge_row_$rowId'),
          children: [
            SizedBox(width: localLeftW, child: leftCell),
            SizedBox(
              key: Key('multi_pane_hinge_divider_$rowId'),
              width: dividerW,
              child: ColoredBox(
                color: c.surface,
                child: Center(child: Container(width: 1, color: c.border)),
              ),
            ),
            Expanded(child: rightCell),
          ],
        );
      }
    }

    return Row(
      key: Key('multi_pane_row_$rowId'),
      children: [
        Expanded(child: leftCell),
        Container(width: 1, color: c.border),
        Expanded(child: rightCell),
      ],
    );
  }

  Widget _buildFullGrid(
    BuildContext context,
    DisplayHingeGeometry? hinge,
    double availWidth,
  ) {
    final c = context.colors;
    return switch (widget.mode) {
      MultiPaneLayoutMode.single => _buildPaneCell(context, 0),
      MultiPaneLayoutMode.split2 => _buildTwoColumnRow(
          context: context,
          rowId: 'split2',
          leftIndex: 0,
          rightIndex: 1,
          hinge: hinge,
          availWidth: availWidth,
        ),
      MultiPaneLayoutMode.split3TopTwo => Column(
          key: const Key('multi_pane_grid_split3TopTwo'),
          children: [
            Expanded(
              child: _buildTwoColumnRow(
                context: context,
                rowId: 'top',
                leftIndex: 0,
                rightIndex: 1,
                hinge: hinge,
                availWidth: availWidth,
              ),
            ),
            Container(height: 1, color: c.border),
            Expanded(child: _buildPaneCell(context, 2)),
          ],
        ),
      MultiPaneLayoutMode.split3BottomTwo => Column(
          key: const Key('multi_pane_grid_split3BottomTwo'),
          children: [
            Expanded(child: _buildPaneCell(context, 0)),
            Container(height: 1, color: c.border),
            Expanded(
              child: _buildTwoColumnRow(
                context: context,
                rowId: 'bottom',
                leftIndex: 1,
                rightIndex: 2,
                hinge: hinge,
                availWidth: availWidth,
              ),
            ),
          ],
        ),
      MultiPaneLayoutMode.grid4 => Column(
          key: const Key('multi_pane_grid_grid4'),
          children: [
            Expanded(
              child: _buildTwoColumnRow(
                context: context,
                rowId: 'top',
                leftIndex: 0,
                rightIndex: 1,
                hinge: hinge,
                availWidth: availWidth,
              ),
            ),
            Container(height: 1, color: c.border),
            Expanded(
              child: _buildTwoColumnRow(
                context: context,
                rowId: 'bottom',
                leftIndex: 2,
                rightIndex: 3,
                hinge: hinge,
                availWidth: availWidth,
              ),
            ),
          ],
        ),
    };
  }

  Widget _buildTopRowOnly(
    BuildContext context,
    DisplayHingeGeometry? hinge,
    double availWidth,
  ) {
    return switch (widget.mode) {
      MultiPaneLayoutMode.split3TopTwo => _buildTwoColumnRow(
          context: context,
          rowId: 'top',
          leftIndex: 0,
          rightIndex: 1,
          hinge: hinge,
          availWidth: availWidth,
        ),
      MultiPaneLayoutMode.split3BottomTwo => _buildPaneCell(context, 0),
      MultiPaneLayoutMode.grid4 => _buildTwoColumnRow(
          context: context,
          rowId: 'top',
          leftIndex: 0,
          rightIndex: 1,
          hinge: hinge,
          availWidth: availWidth,
        ),
      MultiPaneLayoutMode.single || MultiPaneLayoutMode.split2 =>
        _buildFullGrid(context, hinge, availWidth),
    };
  }

  Widget _buildBottomRowOnly(
    BuildContext context,
    DisplayHingeGeometry? hinge,
    double availWidth,
  ) {
    return switch (widget.mode) {
      MultiPaneLayoutMode.split3TopTwo => _buildPaneCell(context, 2),
      MultiPaneLayoutMode.split3BottomTwo => _buildTwoColumnRow(
          context: context,
          rowId: 'bottom',
          leftIndex: 1,
          rightIndex: 2,
          hinge: hinge,
          availWidth: availWidth,
        ),
      MultiPaneLayoutMode.grid4 => _buildTwoColumnRow(
          context: context,
          rowId: 'bottom',
          leftIndex: 2,
          rightIndex: 3,
          hinge: hinge,
          availWidth: availWidth,
        ),
      MultiPaneLayoutMode.single || MultiPaneLayoutMode.split2 =>
        _buildFullGrid(context, hinge, availWidth),
    };
  }

  Widget _buildCollapsedReplyStrip(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;
    final tid = _focusedThreadId;
    final thread = _focusedThread;
    final timeline = _focusedTimeline;
    final title = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null
            ? threadDisplayTitle(thread, fallback: s.otherWorkspace)
            : s.multiPaneChooseThreadAction);
    final effectiveStatus = (timeline != null && !timeline.isCachedPreview)
        ? timeline.status
        : thread?.status;
    final isRunning =
        effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';

    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.header,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: SafeArea(
        top: false,
        child: ValueListenableBuilder<TextEditingValue>(
          valueListenable: widget.promptController,
          builder: (context, val, _) {
            final draft = val.text.trim();
            return Material(
              color: Colors.transparent,
              child: InkWell(
                key: const Key('multi_pane_reply_strip'),
                onTap: () {
                  if (tid == null) {
                    widget.onSwapPaneThread(widget.focusedPaneIndex);
                    return;
                  }
                  widget.onReplyExpandedChanged(true);
                },
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      Container(
                        width: 20,
                        height: 20,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: c.brandAccent,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '${widget.focusedPaneIndex + 1}',
                          textScaler: const TextScaler.linear(1.0),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: c.onBrandAccent,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(Icons.arrow_forward, size: 14, color: c.brandAccent),
                      const SizedBox(width: 5),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 200),
                        child: Text(
                          title,
                          key: const Key('multi_pane_reply_target_label'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiSm,
                            fontWeight: FontWeight.w600,
                            color: c.foreground,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '·',
                        style: TextStyle(color: c.foregroundSubtlest),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          draft.isNotEmpty ? draft : s.multiPaneReplyHint,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiSm,
                            color: draft.isNotEmpty
                                ? c.foreground
                                : c.foregroundSubtlest,
                          ),
                        ),
                      ),
                      if (isRunning && tid != null && ctrl.isConnected)
                        IconButton(
                          key: const Key('multi_pane_strip_stop_btn'),
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(36, 36),
                          ),
                          constraints:
                              const BoxConstraints(minWidth: 36, minHeight: 36),
                          tooltip: s.stopTurn,
                          icon: Icon(Icons.stop_circle_outlined,
                              size: 18, color: c.destructive),
                          onPressed: () => ctrl.cancelTurn(tid),
                        )
                      else
                        Icon(
                          Icons.keyboard_arrow_up,
                          size: 18,
                          color: c.foregroundSubtle,
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildExpandedComposerDock(
    BuildContext context, {
    required double maxHeight,
    required bool elevatedOverlay,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;
    final tid = _focusedThreadId;
    final thread = _focusedThread;
    final timeline = _focusedTimeline;
    final title = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null
            ? threadDisplayTitle(thread, fallback: s.otherWorkspace)
            : s.multiPaneChooseThreadAction);
    final effectiveStatus = (timeline != null && !timeline.isCachedPreview)
        ? timeline.status
        : thread?.status;
    final isRunning =
        effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';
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
    final statusColor = ctrl.isConnected
        ? c.success
        : ((ctrl.isBusy || ctrl.isAutoReconnecting)
            ? c.warning
            : c.destructive);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final composerOuterBg = isDark ? c.background : c.header;
    final maxSlashHeight = math.min(160.0, math.max(48.0, maxHeight - 130.0));

    return DecoratedBox(
      key: const Key('multi_pane_expanded_composer'),
      decoration: BoxDecoration(
        color: composerOuterBg,
        border: Border(
          top: BorderSide(
            color: elevatedOverlay ? c.brandAccent : c.border,
            width: elevatedOverlay ? 1.5 : 1.0,
          ),
        ),
        boxShadow: elevatedOverlay
            ? [
                BoxShadow(
                  color: c.foreground.withValues(alpha: 0.14),
                  blurRadius: 14,
                  offset: const Offset(0, -4),
                ),
              ]
            : null,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: math.max(0.0, maxHeight)),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            reverse: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 6, 2),
                  child: Row(
                    children: [
                      Container(
                        width: 18,
                        height: 18,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: c.brandAccent,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '${widget.focusedPaneIndex + 1}',
                          textScaler: const TextScaler.linear(1.0),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: c.onBrandAccent,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          s.multiPaneReplyingTo(title),
                          key: const Key('multi_pane_composer_target_header'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                            color: c.brandAccent,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const Key('multi_pane_reply_collapse_btn'),
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(36, 36),
                        ),
                        constraints:
                            const BoxConstraints(minWidth: 36, minHeight: 36),
                        tooltip: s.multiPaneCollapseReplyTooltip,
                        icon: Icon(Icons.keyboard_arrow_down,
                            size: 20, color: c.foregroundSubtle),
                        onPressed: _collapseReplyDock,
                      ),
                    ],
                  ),
                ),
                if (ctrl.supportsCommandsAndContextFor(thread) &&
                    timeline != null &&
                    timeline.config.availableCommands.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
                    child: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: widget.promptController,
                      builder: (context, val, _) {
                        final matches = filterSlashCommands(
                          val.text,
                          timeline.config.availableCommands,
                          cursorOffset: val.selection.isValid
                              ? val.selection.baseOffset
                              : null,
                        );
                        return SlashCommandMenu(
                          matches: matches,
                          strings: s,
                          maxHeight: maxSlashHeight,
                          onSelect: (cmd) {
                            unawaited(HapticFeedback.selectionClick()
                                .catchError((Object _) {}));
                            widget.promptController.value =
                                applySlashCommandSelection(
                                    widget.promptController.value, cmd.name);
                            _promptFocusNode.requestFocus();
                          },
                        );
                      },
                    ),
                  ),
                if (_contextCardOpen && timeline != null && thread != null)
                  ComposerContextDetailsCard(
                    strings: s,
                    config: timeline.config,
                    engineId: formatDisplayEngineId(
                      thread.activeEngineId,
                      connectorId: thread.connectorId,
                    ),
                    workspaceCwd: thread.cwd,
                    showContextUsage: ctrl.supportsCommandsAndContextFor(thread),
                    showModel: ctrl.supportsRuntimeControlsFor(thread),
                  ),
                if (timeline != null && thread != null)
                  ComposerInfoRow(
                    strings: s,
                    connected: ctrl.isConnected,
                    contextUsed: ctrl.supportsCommandsAndContextFor(thread)
                        ? ctxUsed
                        : null,
                    contextSize: ctrl.supportsCommandsAndContextFor(thread)
                        ? ctxSize
                        : null,
                    modeId:
                        ctrl.supportsRuntimeControlsFor(thread) ? modeId : null,
                    modeLabel: ctrl.supportsRuntimeControlsFor(thread)
                        ? localizedModeLabel
                        : null,
                    onModeTap: ctrl.supportsRuntimeControlsFor(thread)
                        ? () {
                            if (!ctrl.isConnected) return;
                            unawaited(_runWithComposerModal<void>(() {
                              FocusManager.instance.primaryFocus?.unfocus();
                              return showModePickerSheet(
                                context: context,
                                controller: ctrl,
                                thread: thread,
                                strings: s,
                              );
                            }));
                          }
                        : null,
                    planOption: ctrl.supportsRuntimeControlsFor(thread) &&
                            hasDualPlanPermissionControls(timeline.config)
                        ? findPlanConfigOption(timeline.config)
                        : null,
                    permissionOption: ctrl.supportsRuntimeControlsFor(thread) &&
                            hasDualPlanPermissionControls(timeline.config)
                        ? findPermissionConfigOption(timeline.config)
                        : null,
                    onTogglePlan: ctrl.supportsRuntimeControlsFor(thread) &&
                            hasDualPlanPermissionControls(timeline.config)
                        ? () {
                            final planOpt =
                                findPlanConfigOption(timeline.config);
                            if (planOpt == null) return;
                            unawaited(ctrl.setConfigOption(
                              planOpt.id,
                              nextPlanToggleValue(planOpt),
                              threadId: thread.threadId,
                            ));
                          }
                        : null,
                  ),
                UnifiedComposerBar(
                  controller: widget.promptController,
                  focusNode: _promptFocusNode,
                  strings: s,
                  connected: ctrl.isConnected && tid != null,
                  running: isRunning,
                  sending: _sending || _queueing,
                  hasAttachments: ctrl.supportsImageAttachmentsFor(thread) &&
                      _pendingAttachments.isNotEmpty,
                  canQueue: (ctrl.sendQueueStore != null ||
                          (ctrl.isConnected &&
                              ctrl.supportsServerQueueFor(thread))) &&
                      tid != null,
                  canSteer: ctrl.isConnected &&
                      ctrl.supportsTurnSteeringFor(thread) &&
                      tid != null,
                  onSteer: () => unawaited(
                      _submitFocusedPrompt(widget.promptController.text)),
                  statusColor: statusColor,
                  statusProgress: ctrl.supportsCommandsAndContextFor(thread)
                      ? contextRatio
                      : null,
                  onStatusTap: (timeline != null && thread != null)
                      ? () =>
                          setState(() => _contextCardOpen = !_contextCardOpen)
                      : null,
                  modelLabel: ctrl.supportsRuntimeControlsFor(thread)
                      ? composerModelShortName
                      : '',
                  thoughtSubLabel: ctrl.supportsRuntimeControlsFor(thread)
                      ? composerThoughtLabel
                      : null,
                  modelBrandAsset: ctrl.supportsRuntimeControlsFor(thread)
                      ? composerBrandAsset
                      : null,
                  onModelTap: (thread != null &&
                          ctrl.supportsRuntimeControlsFor(thread))
                      ? () {
                          if (!ctrl.isConnected) return;
                          unawaited(_runWithComposerModal<void>(() {
                            FocusManager.instance.primaryFocus?.unfocus();
                            return showSessionControlsSheet(
                              context: context,
                              controller: ctrl,
                              thread: thread,
                              strings: s,
                            );
                          }));
                        }
                      : null,
                  attachmentsBar: _buildPendingAttachmentsBar(c),
                  onAddTap: (ctrl.supportsImageAttachmentsFor(thread) ||
                          ctrl.supportsCommandsAndContextFor(thread))
                      ? _showAddSheetForFocused
                      : null,
                  onSend: () => unawaited(
                      _submitFocusedPrompt(widget.promptController.text)),
                  onQueue: () => unawaited(
                      _queueFocusedPrompt(widget.promptController.text)),
                  onStop: tid != null ? () => ctrl.cancelTurn(tid) : () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final hinge = resolveVerticalHinge(context);

    return LayoutBuilder(
      builder: (context, box) {
        final availW = box.maxWidth.isFinite
            ? box.maxWidth
            : MediaQuery.sizeOf(context).width;
        final availH = box.maxHeight.isFinite
            ? box.maxHeight
            : MediaQuery.sizeOf(context).height;

        if (!widget.replyExpanded) {
          _sawImeOpenWhileExpanded = false;
          _imeCollapseScheduled = false;
          return Column(
            key: const Key('multi_pane_idle_workspace'),
            children: [
              Expanded(child: _buildFullGrid(context, hinge, availW)),
              _buildCollapsedReplyStrip(context),
            ],
          );
        }

        final focusedInTop = widget.mode.isSlotInTopRow(widget.focusedPaneIndex);
        final focusedInBottom =
            widget.mode.isSlotInBottomRow(widget.focusedPaneIndex);
        final bottomInset = math.max(
          widget.imeBottomInset,
          MediaQuery.viewInsetsOf(context).bottom,
        );
        final imeOpen = bottomInset > 48.0;
        final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
        if (!isCurrentRoute || _composerModalOpenCount > 0) {
          _sawImeOpenWhileExpanded = false;
          _imeCollapseScheduled = false;
        } else if (imeOpen) {
          _sawImeOpenWhileExpanded = true;
          _imeCollapseScheduled = false;
        } else if (_sawImeOpenWhileExpanded && bottomInset <= 4.0) {
          // Soft keyboard was open and has now been dismissed by the user
          // (OS IME hide button or first Back gesture). Collapse the reply
          // dock cleanly so the full multi-pane grid is restored (ADR 0009).
          _sawImeOpenWhileExpanded = false;
          if (!_imeCollapseScheduled) {
            _imeCollapseScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _imeCollapseScheduled = false;
              if (!mounted ||
                  !widget.replyExpanded ||
                  _composerModalOpenCount > 0) {
                return;
              }
              final currentInset = math.max(
                widget.imeBottomInset,
                MediaQuery.viewInsetsOf(context).bottom,
              );
              final stillCurrent = ModalRoute.of(context)?.isCurrent ?? true;
              if (stillCurrent && currentInset <= 4.0) {
                _collapseReplyDock();
              }
            });
          }
        }

        final columnComposerMaxH = math.min(
          340.0,
          math.max(0.0, math.min(availH * 0.62, availH - 44.0)),
        );

        // ADR 0009 §2.5 Row-Aware Spatial Avoidance:
        // Keep the root Column and expanded composer dock structurally stable
        // across IME animations and row switches so EditableText never unmounts
        // or drops its TextInputConnection while the soft keyboard opens.
        // - Top-row focus:
        //   * When soft keyboard (IME) is open or vertical budget is tight
        //     (< 460dp), isolate the top row cleanly above the composer so the
        //     top row keeps maximum readable height with zero peeking bottom
        //     seam or hidden-row semantics leak.
        //   * With hardware keyboard / generous vertical room, keep the full
        //     grid visible with a tap-to-dismiss scrim over the bottom row.
        // - Bottom-row focus: hide top row while typing so bottom row glides
        //   cleanly upward directly above the expanded composer + keyboard.
        final Widget panesArea;
        final Key layoutKey;
        var elevatedOverlay = false;
        if (focusedInTop) {
          layoutKey = const Key('multi_pane_composer_top_focus_layout');
          final isolateTopRow = imeOpen ||
              _sawImeOpenWhileExpanded ||
              _imeCollapseScheduled ||
              availH < 460.0;
          elevatedOverlay = !isolateTopRow;
          panesArea = isolateTopRow
              ? _buildTopRowOnly(context, hinge, availW)
              : LayoutBuilder(
                  builder: (context, gridBox) {
                    final gridH = gridBox.maxHeight.isFinite
                        ? gridBox.maxHeight
                        : availH;
                    return Stack(
                      children: [
                        Positioned.fill(
                          child: _buildFullGrid(context, hinge, availW),
                        ),
                        Positioned(
                          left: 0,
                          right: 0,
                          top: gridH * 0.5,
                          bottom: 0,
                          child: ExcludeSemantics(
                            child: GestureDetector(
                              key: const Key('multi_pane_composer_scrim'),
                              behavior: HitTestBehavior.opaque,
                              onTap: _collapseReplyDock,
                              child: ColoredBox(
                                color: c.background.withValues(alpha: 0.48),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                );
        } else if (focusedInBottom) {
          layoutKey = const Key('multi_pane_composer_bottom_focus_layout');
          panesArea = _buildBottomRowOnly(context, hinge, availW);
        } else {
          layoutKey = const Key('multi_pane_composer_split2_layout');
          panesArea = _buildFullGrid(context, hinge, availW);
        }

        int? hiddenTopNeedsInputIdx;
        if (focusedInBottom && availH >= 120.0) {
          for (final slotIdx in [0, 1]) {
            if (slotIdx < widget.paneSlots.length) {
              final slotTid = widget.paneSlots[slotIdx];
              if (slotTid != null) {
                final t = widget.controller.threadById(slotTid);
                final tl = widget.controller.timelineFor(slotTid);
                if (t?.status == 'waiting_permission' ||
                    (tl?.pendingPermissions.isNotEmpty ?? false)) {
                  hiddenTopNeedsInputIdx = slotIdx;
                  break;
                }
              }
            }
          }
        }

        return Column(
          key: const Key('multi_pane_expanded_workspace'),
          children: [
            Expanded(
              child: KeyedSubtree(
                key: layoutKey,
                child: panesArea,
              ),
            ),
            if (hiddenTopNeedsInputIdx != null)
              Material(
                color: c.interactionAskSurface,
                child: InkWell(
                  key: Key('multi_pane_hidden_needs_input_$hiddenTopNeedsInputIdx'),
                  onTap: () => widget.onFocusPane(hiddenTopNeedsInputIdx!),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      children: [
                        Icon(Icons.front_hand_outlined,
                            size: 14, color: c.interactionAskForeground),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            widget.strings.multiPaneHiddenNeedsInput(
                                hiddenTopNeedsInputIdx + 1),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w600,
                              color: c.interactionAskForeground,
                            ),
                          ),
                        ),
                        Icon(Icons.keyboard_arrow_up,
                            size: 16, color: c.interactionAskForeground),
                      ],
                    ),
                  ),
                ),
              ),
            _buildExpandedComposerDock(
              context,
              maxHeight: columnComposerMaxH,
              elevatedOverlay: elevatedOverlay,
            ),
          ],
        );
      },
    );
  }
}

class _MultiPaneEmptySlot extends StatelessWidget {
  const _MultiPaneEmptySlot({
    super.key,
    required this.paneIndex,
    required this.focused,
    required this.strings,
    required this.canCreate,
    required this.onChooseThread,
    required this.onCreateThread,
    required this.onClosePane,
  });

  final int paneIndex;
  final bool focused;
  final KiteonStrings strings;
  final bool canCreate;
  final VoidCallback onChooseThread;
  final VoidCallback onCreateThread;
  final VoidCallback onClosePane;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      children: [
        DecoratedBox(
          key: Key('multi_pane_cell_header_$paneIndex'),
          decoration: BoxDecoration(
            color: focused
                ? c.brandAccent.withValues(alpha: AppAlpha.faint)
                : c.header,
            border: Border(bottom: BorderSide(color: c.border)),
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
                      '${paneIndex + 1}',
                      textScaler: const TextScaler.linear(1.0),
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: focused ? c.onBrandAccent : c.foregroundSubtle,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      strings.multiPaneSlotBadge(paneIndex + 1),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: FontWeight.w600,
                        color: c.foregroundSubtle,
                      ),
                    ),
                  ),
                  IconButton(
                    key: Key('pane_close_btn_$paneIndex'),
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(40, 40),
                    ),
                    constraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                    tooltip: strings.multiPaneClosePaneTooltip,
                    icon: Icon(Icons.close, size: 15, color: c.foregroundSubtle),
                    onPressed: onClosePane,
                  ),
                ],
              ),
            ),
          ),
        ),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.splitscreen_outlined,
                      size: 24, color: c.foregroundSubtlest),
                  const SizedBox(height: 8),
                  Text(
                    strings.multiPaneEmptySlotHint,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: AppType.uiSm,
                      color: c.foregroundSubtle,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      OutlinedButton.icon(
                        key: Key('pane_pick_thread_btn_$paneIndex'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: onChooseThread,
                        icon: const Icon(Icons.list_alt, size: 15),
                        label: Text(strings.multiPaneChooseThreadAction),
                      ),
                      if (canCreate)
                        FilledButton.icon(
                          key: Key('pane_new_thread_btn_$paneIndex'),
                          style: FilledButton.styleFrom(
                            backgroundColor: c.brandAccent,
                            foregroundColor: c.onBrandAccent,
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: onCreateThread,
                          icon: const Icon(Icons.add, size: 15),
                          label: Text(strings.newThreadShort),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
