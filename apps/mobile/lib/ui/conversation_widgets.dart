import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'conversation_composer.dart';
import 'conversation_helpers.dart';
import 'conversation_scroll_coordinator.dart';
import 'conversation_turn_model.dart';
import 'motion.dart';
import 'wide_layout_widgets.dart';

class ConversationLoadingSkeleton extends StatelessWidget {
  const ConversationLoadingSkeleton({super.key, required this.strings});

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

class WorkingIndicatorRow extends StatelessWidget {
  const WorkingIndicatorRow({super.key, required this.strings});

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

class LoadOlderHistoryRow extends StatelessWidget {
  const LoadOlderHistoryRow({
    super.key,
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

class EmptyThreadStarter extends StatelessWidget {
  const EmptyThreadStarter({
    super.key,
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

class PendingAttachmentsBar extends StatelessWidget {
  const PendingAttachmentsBar({
    super.key,
    required this.attachments,
    required this.onAnnotate,
    required this.onRemove,
  });

  final List<PendingAttachment> attachments;
  final ValueChanged<int> onAnnotate;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      height: 76,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(top: 6, right: 6),
        itemCount: attachments.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final att = attachments[i];
          return Stack(
            clipBehavior: Clip.none,
            children: [
              InkWell(
                key: Key('pending_attachment_$i'),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: () => onAnnotate(i),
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
                  onTap: () => onRemove(i),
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
}

/// Edge-snapping floating "Jump to latest" orb supporting tap (scroll bottom),
/// drag (reposition + left/right edge snap), and long-press (turn quick actions).
class DraggableJumpOrb extends StatefulWidget {
  const DraggableJumpOrb({
    super.key,
    required this.threadId,
    required this.strings,
    required this.viewport,
    required this.snapRight,
    required this.top,
    required this.onSnapped,
    required this.onTapJumpToBottom,
    required this.onLongPressQuickActions,
  });

  final String? threadId;
  final KiteonStrings strings;
  final BoxConstraints viewport;
  final bool snapRight;
  final double? top;
  final void Function(bool snapRight, double top) onSnapped;
  final VoidCallback onTapJumpToBottom;
  final VoidCallback onLongPressQuickActions;

  @override
  State<DraggableJumpOrb> createState() => _DraggableJumpOrbState();
}

class _DraggableJumpOrbState extends State<DraggableJumpOrb> {
  static const double _orbSize = 40.0;
  static const double _orbMargin = 12.0;

  Offset? _fabDragging;
  int? _fabPointer;
  Offset? _fabPointerDown;
  Offset? _fabDragStartPos;
  bool _fabLongPressTriggered = false;

  @override
  void didUpdateWidget(covariant DraggableJumpOrb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.threadId != widget.threadId) {
      _fabDragging = null;
      _fabPointer = null;
      _fabPointerDown = null;
      _fabDragStartPos = null;
      _fabLongPressTriggered = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final viewport = widget.viewport;
    final maxLeft = math.max(0.0, viewport.maxWidth - _orbSize - _orbMargin);
    final maxTop = math.max(0.0, viewport.maxHeight - _orbSize - _orbMargin);
    final minLeft = math.min(_orbMargin, maxLeft);
    final minTop = math.min(_orbMargin, maxTop);
    final restPos = Offset(
      widget.snapRight ? maxLeft : minLeft,
      (widget.top ?? maxTop).clamp(minTop, maxTop),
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
          final nextTop = dragged.dy.clamp(minTop, maxTop);
          setState(() => _fabDragging = null);
          widget.onSnapped(snapRight, nextTop);
          return;
        }
        if (!wasLongPress) {
          widget.onTapJumpToBottom();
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
          widget.onLongPressQuickActions();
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
}

void showComposerAddSheet(
  BuildContext context, {
  required KiteonStrings strings,
  required bool allowImages,
  required bool allowSlash,
  required VoidCallback onPickImage,
  required VoidCallback onInsertSlash,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  if (!allowImages && !allowSlash) return;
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
              strings.addMenuTitle,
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
                    label: strings.addPhotoLabel,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onPickImage();
                    },
                  ),
                if (allowSlash)
                  AddActionTile(
                    key: const Key('add_slash_command_btn'),
                    icon: Icons.terminal,
                    label: strings.addSlashCommandLabel,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      onInsertSlash();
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

void showTurnQuickActionsSheet(
  BuildContext context, {
  required KiteonStrings strings,
  required bool hasJumpAction,
  required bool hasToggleTurnAction,
  required bool isTurnExpanded,
  required VoidCallback onJumpTurnStart,
  required VoidCallback onToggleTurnWork,
}) {
  if (!hasJumpAction && !hasToggleTurnAction) return;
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
          if (hasJumpAction)
            ListTile(
              key: const Key('quick_action_jump_turn_start'),
              dense: true,
              leading: const Icon(Icons.vertical_align_top, size: 19),
              title: Text(strings.jumpTurnStartAction),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                onJumpTurnStart();
              },
            ),
          if (hasToggleTurnAction)
            ListTile(
              key: const Key('quick_action_toggle_turn_work'),
              dense: true,
              leading: Icon(
                isTurnExpanded ? Icons.unfold_less : Icons.unfold_more,
                size: 19,
              ),
              title: Text(
                isTurnExpanded
                    ? strings.collapseTurnOutputAction
                    : strings.expandTurnOutputAction,
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                onToggleTurnWork();
              },
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

void showUserMessageActionsSheet(
  BuildContext context, {
  required String promptText,
  required KiteonStrings strings,
  required VoidCallback onReuse,
  required VoidCallback onCopy,
}) {
  if (promptText.trim().isEmpty) return;
  FocusManager.instance.primaryFocus?.unfocus();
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
            title: Text(strings.reusePromptAction),
            onTap: () {
              Navigator.of(sheetCtx).pop();
              onReuse();
            },
          ),
          ListTile(
            key: const Key('user_action_copy'),
            dense: true,
            leading: const Icon(Icons.copy_outlined, size: 19),
            title: Text(strings.copyPromptAction),
            onTap: () {
              Navigator.of(sheetCtx).pop();
              onCopy();
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

class ConversationTimelineViewport extends StatelessWidget {
  const ConversationTimelineViewport({
    super.key,
    required this.controller,
    required this.scroll,
    required this.strings,
    required this.listViewportKey,
    required this.thread,
    required this.timeline,
    required this.trackedThreadId,
    required this.entries,
    required this.displayItems,
    required this.showLoadingSkeleton,
    required this.showOlderHistoryHeader,
    required this.isLoadingOlder,
    required this.olderHeaderCount,
    required this.showStarterCard,
    required this.showWorkingRow,
    required this.listItemCount,
    required this.horizontalListPad,
    required this.ultraWide,
    required this.textScale,
    required this.contextCardOpen,
    required this.turnOpenMap,
    required this.turnLiveCollapsedMap,
    required this.reasoningOpenMap,
    required this.fabSnapRight,
    required this.fabTop,
    required this.onDismissContextCard,
    required this.onUnfocusPrompt,
    required this.onSelectStarterCommand,
    required this.buildDisplayItem,
    required this.onFabSnapped,
    required this.onTapJumpToBottom,
    required this.onLongPressQuickActions,
  });

  final SessionController controller;
  final ConversationScrollCoordinator scroll;
  final KiteonStrings strings;
  final GlobalKey listViewportKey;
  final ThreadSummary? thread;
  final ThreadTimelineState? timeline;
  final String? trackedThreadId;
  final List<TimelineEntry> entries;
  final List<ConversationDisplayItem> displayItems;
  final bool showLoadingSkeleton;
  final bool showOlderHistoryHeader;
  final bool isLoadingOlder;
  final int olderHeaderCount;
  final bool showStarterCard;
  final bool showWorkingRow;
  final int listItemCount;
  final double horizontalListPad;
  final bool ultraWide;
  final double textScale;
  final bool contextCardOpen;
  final Map<String, bool> turnOpenMap;
  final Map<String, bool> turnLiveCollapsedMap;
  final Map<String, bool> reasoningOpenMap;
  final bool fabSnapRight;
  final double? fabTop;
  final VoidCallback onDismissContextCard;
  final VoidCallback onUnfocusPrompt;
  final ValueChanged<SlashCommandInfo> onSelectStarterCommand;
  final Widget Function(ConversationDisplayItem displayItem) buildDisplayItem;
  final void Function(bool snapRight, double top) onFabSnapped;
  final VoidCallback onTapJumpToBottom;
  final VoidCallback onLongPressQuickActions;

  @override
  Widget build(BuildContext context) {
    final s = strings;
    final ctrl = controller;
    if (showLoadingSkeleton) {
      return ConversationLoadingSkeleton(strings: s);
    }
    return LayoutBuilder(
      builder: (context, viewportConstraints) {
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: contextCardOpen ? onDismissContextCard : null,
          onVerticalDragEnd: (_) => onUnfocusPrompt(),
          child: Stack(
            key: listViewportKey,
            children: [
              NotificationListener<ScrollMetricsNotification>(
                onNotification: scroll.handleScrollMetricsNotification,
                child: NotificationListener<ScrollNotification>(
                  onNotification: scroll.handleScrollNotification,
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
                        latchedFullViewport: scroll.latchedFullViewport,
                        hasScrollableOverflow: scroll.hasScrollableOverflow,
                        turnOpenMap: turnOpenMap,
                        turnLiveCollapsedMap: turnLiveCollapsedMap,
                        reasoningOpenMap: reasoningOpenMap,
                        hasOlderHeader: showOlderHistoryHeader,
                        showWorkingRow: showWorkingRow,
                      ),
                      controller: scroll.scrollController,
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
                              scroll.clearFailedAutoOlderLoad();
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
                            onSelectCommand: onSelectStarterCommand,
                          );
                        }
                        if (showWorkingRow &&
                            idx ==
                                displayItems.length +
                                    (showStarterCard ? 1 : 0)) {
                          return WorkingIndicatorRow(strings: s);
                        }
                        final displayItem = displayItems[idx];
                        final itemWidget = buildDisplayItem(displayItem);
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
              if (!scroll.pinnedToBottom && entries.isNotEmpty)
                DraggableJumpOrb(
                  threadId: trackedThreadId,
                  strings: s,
                  viewport: viewportConstraints,
                  snapRight: fabSnapRight,
                  top: fabTop,
                  onSnapped: onFabSnapped,
                  onTapJumpToBottom: onTapJumpToBottom,
                  onLongPressQuickActions: onLongPressQuickActions,
                ),
            ],
          ),
        );
      },
    );
  }
}
