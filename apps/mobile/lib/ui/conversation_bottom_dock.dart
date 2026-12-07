import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../state/send_queue_store.dart';
import '../state/session_controller.dart';
import 'conversation_composer.dart';
import 'interaction_cards.dart';
import 'motion.dart';
import 'queue_strip.dart';
import 'slash_command_menu.dart';
import 'task_home_model.dart';

/// Vertical height allocation dividing remaining conversation space strictly
/// across [QueueStrip], [InteractionBanner]/[TimelineQuestionBanner], and the
/// unified Composer block so tight viewports + IME + 2.0x text never overflow.
class ConversationBottomLayoutBudget {
  const ConversationBottomLayoutBudget({
    required this.maxQueueHeight,
    required this.maxPermHeight,
    required this.composerOuterBudget,
    required this.maxSlashHeight,
    required this.nonTimelineBudget,
  });

  final double maxQueueHeight;
  final double maxPermHeight;
  final double composerOuterBudget;
  final double maxSlashHeight;
  final double nonTimelineBudget;

  static ConversationBottomLayoutBudget compute({
    required double paneHeight,
    required double headerReserve,
    required bool multiPaneCell,
    required bool hasQueue,
    required bool hasInteractionBanner,
  }) {
    final availableBottom = math.max(0.0, paneHeight - headerReserve - 20.0);
    final prefQueue = hasQueue
        ? math.min(148.0, math.max(56.0, availableBottom * 0.28))
        : 0.0;
    final permCap = paneHeight >= 560 ? 404.0 : 292.0;
    final minPermFloor =
        multiPaneCell ? math.min(availableBottom, 116.0) : 64.0;
    final prefPerm = hasInteractionBanner
        ? math.min(
            permCap,
            math.max(minPermFloor,
                (availableBottom - prefQueue) * (hasQueue ? 0.46 : 0.60)))
        : 0.0;
    final prefComposerOuter = multiPaneCell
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

    return ConversationBottomLayoutBudget(
      maxQueueHeight: maxQueueHeight,
      maxPermHeight: maxPermHeight,
      composerOuterBudget: composerOuterBudget,
      maxSlashHeight: maxSlashHeight,
      nonTimelineBudget: availableBottom,
    );
  }
}

class ConversationInteractionBanners extends StatelessWidget {
  const ConversationInteractionBanners({
    super.key,
    required this.pendingPermissions,
    required this.unansweredTimelineQuestion,
    required this.strings,
    required this.multiPaneCell,
    required this.maxPermHeight,
    required this.replyingRequestIds,
    required this.sending,
    required this.codeHighlightEnabled,
    required this.onOpenFullDiff,
    this.onOpenFullPlan,
    required this.onReplyPermission,
    required this.onSubmitTimelineQuestionReply,
    required this.onDismissTimelineQuestion,
  });

  final List<PendingPermission> pendingPermissions;
  final UnansweredTimelineQuestion? unansweredTimelineQuestion;
  final KiteonStrings strings;
  final bool multiPaneCell;
  final double maxPermHeight;
  final Set<String> replyingRequestIds;
  final bool sending;
  final bool codeHighlightEnabled;
  final ValueChanged<String?> onOpenFullDiff;
  final void Function(String title, String markdown)? onOpenFullPlan;
  final Future<void> Function({
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
  }) onReplyPermission;
  final void Function(String dismissKey, String replyText)
      onSubmitTimelineQuestionReply;
  final ValueChanged<String> onDismissTimelineQuestion;

  @override
  Widget build(BuildContext context) {
    final s = strings;
    if (pendingPermissions.isNotEmpty) {
      return SlideIn(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxPermHeight),
          child: (multiPaneCell && pendingPermissions.length == 1)
              ? InteractionBanner(
                  key: ValueKey(
                      'perm_widget_${pendingPermissions.first.requestId}'),
                  permission: pendingPermissions.first,
                  strings: s,
                  busy: replyingRequestIds
                      .contains(pendingPermissions.first.requestId),
                  codeHighlightEnabled: codeHighlightEnabled,
                  compactMode: multiPaneCell,
                  maxCardHeight: multiPaneCell ? maxPermHeight : null,
                  maxDiffHeight: (maxPermHeight -
                          (pendingPermissions.first.options.length.clamp(1, 3) *
                              46.0) -
                          132.0)
                      .clamp(56.0, 200.0),
                  onOpenFullDiff: onOpenFullDiff,
                  onOpenFullPlan: onOpenFullPlan,
                  onSelect: (optId) => onReplyPermission(
                    requestId: pendingPermissions.first.requestId,
                    outcome: 'selected',
                    optionId: optId,
                  ),
                  onSubmitAnswers: (answers, {optionId}) => onReplyPermission(
                    requestId: pendingPermissions.first.requestId,
                    outcome: 'selected',
                    optionId: optionId,
                    answers: answers,
                  ),
                  onCancel: () => onReplyPermission(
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
                            busy: replyingRequestIds.contains(perm.requestId),
                            codeHighlightEnabled: codeHighlightEnabled,
                            compactMode: multiPaneCell,
                            maxCardHeight: multiPaneCell
                                ? math.max(110.0, maxPermHeight)
                                : null,
                            maxDiffHeight: (maxPermHeight -
                                    (perm.options.length.clamp(1, 3) * 46.0) -
                                    132.0)
                                .clamp(56.0, 200.0),
                            onOpenFullDiff: onOpenFullDiff,
                            onOpenFullPlan: onOpenFullPlan,
                            onSelect: (optId) => onReplyPermission(
                              requestId: perm.requestId,
                              outcome: 'selected',
                              optionId: optId,
                            ),
                            onSubmitAnswers: (answers, {optionId}) =>
                                onReplyPermission(
                              requestId: perm.requestId,
                              outcome: 'selected',
                              optionId: optionId,
                              answers: answers,
                            ),
                            onCancel: () => onReplyPermission(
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
            busy: sending,
            onSubmitPrompt: (replyText) =>
                onSubmitTimelineQuestionReply(question.dismissKey, replyText),
            onDismiss: () => onDismissTimelineQuestion(question.dismissKey),
          ),
        ),
      ),
    );
  }
}

class ConversationQueueSection extends StatelessWidget {
  const ConversationQueueSection({
    super.key,
    required this.sendQueueStore,
    required this.activeHostKey,
    required this.effectiveThreadId,
    required this.hasQueue,
    required this.maxQueueHeight,
    required this.nonTimelineBudget,
    required this.autoDrainEnabled,
    required this.strings,
    required this.onToggleAutoDrain,
    required this.onEditItem,
    required this.onRemoveItem,
  });

  final SendQueueStore sendQueueStore;
  final String activeHostKey;
  final String effectiveThreadId;
  final bool hasQueue;
  final double maxQueueHeight;
  final double nonTimelineBudget;
  final bool autoDrainEnabled;
  final KiteonStrings strings;
  final VoidCallback onToggleAutoDrain;
  final Future<void> Function(QueuedPrompt item) onEditItem;
  final ValueChanged<String> onRemoveItem;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: sendQueueStore,
      builder: (context, _) {
        final queued =
            sendQueueStore.itemsFor(activeHostKey, effectiveThreadId);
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
            autoDrainEnabled: autoDrainEnabled,
            strings: strings,
            maxListHeight: math.max(24.0, boundedHeight - 48.0),
            onToggleAutoDrain: onToggleAutoDrain,
            onEditItem: onEditItem,
            onRemoveItem: onRemoveItem,
          ),
        );
      },
    );
  }
}

class ConversationComposerDock extends StatelessWidget {
  const ConversationComposerDock({
    super.key,
    required this.controller,
    required this.promptController,
    required this.promptFocusNode,
    required this.strings,
    required this.thread,
    required this.timeline,
    required this.composerOuterBg,
    required this.composerOuterBudget,
    required this.maxSlashHeight,
    required this.ultraWide,
    required this.contextCardOpen,
    required this.contextUsed,
    required this.contextSize,
    required this.contextRatio,
    required this.modeId,
    required this.localizedModeLabel,
    required this.composerModelShortName,
    required this.composerThoughtLabel,
    required this.composerBrandAsset,
    required this.statusColor,
    required this.isRunning,
    required this.sending,
    required this.hasPendingAttachments,
    required this.attachmentsBar,
    required this.onToggleContextCard,
    required this.onOpenModePicker,
    required this.onOpenSessionControls,
    required this.onShowAddSheet,
    required this.onRequestFocusAfterSlash,
    required this.onSend,
    required this.onQueue,
    required this.onStop,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final FocusNode promptFocusNode;
  final KiteonStrings strings;
  final ThreadSummary? thread;
  final ThreadTimelineState? timeline;
  final Color composerOuterBg;
  final double composerOuterBudget;
  final double maxSlashHeight;
  final bool ultraWide;
  final bool contextCardOpen;
  final int? contextUsed;
  final int? contextSize;
  final double? contextRatio;
  final String? modeId;
  final String localizedModeLabel;
  final String composerModelShortName;
  final String? composerThoughtLabel;
  final String? composerBrandAsset;
  final Color statusColor;
  final bool isRunning;
  final bool sending;
  final bool hasPendingAttachments;
  final Widget? attachmentsBar;
  final VoidCallback onToggleContextCard;
  final ValueChanged<ThreadSummary> onOpenModePicker;
  final ValueChanged<ThreadSummary> onOpenSessionControls;
  final VoidCallback onShowAddSheet;
  final VoidCallback onRequestFocusAfterSlash;
  final VoidCallback onSend;
  final VoidCallback onQueue;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    final s = strings;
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
                          valueListenable: promptController,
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
                                promptController.value =
                                    applySlashCommandSelection(
                                  promptController.value,
                                  cmd.name,
                                );
                                onRequestFocusAfterSlash();
                              },
                            );
                          },
                        ),
                      ),
                    if (contextCardOpen &&
                        currentTimeline != null &&
                        currentThread != null)
                      ComposerContextDetailsCard(
                        strings: s,
                        config: currentTimeline.config,
                        engineId: formatDisplayEngineId(
                          currentThread.activeEngineId,
                          connectorId: currentThread.connectorId,
                        ),
                        workspaceCwd: currentThread.cwd,
                        showContextUsage: ctrl
                            .supportsCommandsAndContextFor(currentThread),
                        showModel:
                            ctrl.supportsRuntimeControlsFor(currentThread),
                      ),
                    if (currentTimeline != null && currentThread != null)
                      ComposerInfoRow(
                        strings: s,
                        connected: ctrl.isConnected,
                        contextUsed: ctrl
                                .supportsCommandsAndContextFor(currentThread)
                            ? contextUsed
                            : null,
                        contextSize: ctrl
                                .supportsCommandsAndContextFor(currentThread)
                            ? contextSize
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
                                ? () => onOpenModePicker(currentThread)
                                : null,
                      ),
                    UnifiedComposerBar(
                      controller: promptController,
                      focusNode: promptFocusNode,
                      strings: s,
                      connected: ctrl.isConnected,
                      running: isRunning,
                      sending: sending,
                      hasAttachments:
                          ctrl.supportsImageAttachmentsFor(currentThread) &&
                              hasPendingAttachments,
                      canQueue: ctrl.sendQueueStore != null,
                      statusColor: statusColor,
                      statusProgress:
                          ctrl.supportsCommandsAndContextFor(currentThread)
                              ? contextRatio
                              : null,
                      onStatusTap:
                          (currentTimeline != null && currentThread != null)
                              ? onToggleContextCard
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
                          ? () => onOpenSessionControls(currentThread)
                          : null,
                      attachmentsBar: attachmentsBar,
                      onAddTap:
                          (ctrl.supportsImageAttachmentsFor(currentThread) ||
                                  ctrl.supportsCommandsAndContextFor(
                                      currentThread))
                              ? onShowAddSheet
                              : null,
                      onSend: onSend,
                      onQueue: onQueue,
                      onStop: onStop,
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
