import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_shared.dart';
import 'markdown_view.dart';
import 'motion.dart';
import 'wide_layout_widgets.dart';

/// Dedicated inline subagent progress row with expandable steps, prompt, result,
/// and full-height modal timeline inspector. Never merged into generic tool runs.
class SubagentRow extends StatelessWidget {
  const SubagentRow({
    super.key,
    required this.entry,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.isSearchTarget,
    required this.manualOpen,
    required this.onToggle,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissed = false,
    this.onDismissSearchReveal,
    this.liveListenable,
    this.liveResolver,
    this.onOpenDetail,
  });

  final TimelineEntry entry;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool isSearchTarget;
  final bool? manualOpen;
  final ValueChanged<bool> onToggle;
  final bool searchDismissed;
  final VoidCallback? onDismissSearchReveal;
  final Listenable? liveListenable;
  final SubagentLiveResolver? liveResolver;
  final void Function(
    TimelineEntry entry, {
    required String badge,
    required String headline,
    required bool running,
    required bool failed,
  })? onOpenDetail;

  void _openDetailSheet(BuildContext context,
      ({String badge, String headline}) header, bool running, bool failed) {
    if (onOpenDetail != null) {
      onOpenDetail!(
        entry,
        badge: header.badge,
        headline: header.headline,
        running: running,
        failed: failed,
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (_) => SubagentDetailSheet(
        entry: entry,
        badge: header.badge,
        headline: header.headline,
        running: running,
        failed: failed,
        strings: strings,
        codeHighlightEnabled: codeHighlightEnabled,
        liveListenable: liveListenable,
        liveResolver: liveResolver,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final sub = entry.subagent;
    final effectiveStatus = sub?.status ?? entry.status;
    final failed = isToolFailedOrDenied(effectiveStatus);
    final running =
        isToolRunningStatus(effectiveStatus, turnRunning: turnRunning);
    final header = formatSubagentHeader(entry, s);
    final stepCount = sub?.effectiveStepCount ?? 0;
    final livePreview = extractSubagentLivePreview(entry, s);
    final toolStepsSummary =
        sub != null ? summarizeSubagentToolSteps(sub.steps, s) : null;
    final searchReveal = isSearchTarget && !searchDismissed;
    final defaultOpen = switch (toolDetailsDisplayMode) {
      ToolDetailsDisplayMode.smart => failed,
      ToolDetailsDisplayMode.collapsed => false,
      ToolDetailsDisplayMode.expanded => true,
    };
    final baseOpen = manualOpen ?? defaultOpen;
    final expanded = searchReveal || baseOpen;

    final Color railColor;
    final Color titleColor;
    if (running) {
      railColor = c.running;
      titleColor = c.running;
    } else if (failed) {
      railColor = c.destructive;
      titleColor = c.destructive;
    } else {
      railColor = c.brandAccent.withValues(alpha: 0.55);
      titleColor = c.foreground;
    }

    final normStatus = effectiveStatus?.trim().toLowerCase() ?? '';
    final showStatus = normStatus.isNotEmpty &&
        !isToolCompletedStatus(normStatus) &&
        (running || failed);
    final resultText = (sub?.result?.trim().isNotEmpty == true)
        ? sub!.result!.trim()
        : (entry.rawOutput?.trim() ?? '');
    final promptText = sub?.prompt?.trim() ?? '';
    final activityText = (sub?.currentActivity?.trim().isNotEmpty == true)
        ? sub!.currentActivity!.trim()
        : (sub?.subtitle?.trim() ?? '');
    final steps = sub?.steps ?? const <SubagentStepEntry>[];
    final hasAnyDetail = promptText.isNotEmpty ||
        steps.isNotEmpty ||
        resultText.isNotEmpty ||
        activityText.isNotEmpty;
    final lastStepText =
        steps.isNotEmpty ? (steps.last.text?.trim() ?? '') : '';
    final showSeparateResult =
        resultText.isNotEmpty && resultText != lastStepText;

    final collapsedSubline = () {
      if (expanded) return null;
      if (livePreview != null && livePreview.isNotEmpty) return livePreview;
      if (!running && resultText.isNotEmpty) {
        return resultText
            .split('\n')
            .map((l) => l.trim())
            .firstWhere((l) => l.isNotEmpty, orElse: () => '');
      }
      return null;
    }();

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        color: isDark
            ? c.secondary.withValues(alpha: 0.35)
            : c.foreground.withValues(alpha: 0.025),
        borderRadius: const BorderRadius.only(
          topRight: Radius.circular(AppRadius.sm),
          bottomRight: Radius.circular(AppRadius.sm),
        ),
        border: Border(left: BorderSide(color: railColor, width: 2.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: expanded,
            label: '${header.badge}: ${header.headline}',
            child: InkWell(
              key: Key('subagent_row_${entry.id}'),
              borderRadius: BorderRadius.circular(4),
              onTap: () {
                final nextOpen = !expanded;
                if (searchReveal && !nextOpen) {
                  onDismissSearchReveal?.call();
                  if (baseOpen) onToggle(false);
                  return;
                }
                onToggle(nextOpen);
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 38),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final maxW = constraints.maxWidth.isFinite
                          ? constraints.maxWidth
                          : 360.0;
                      final compactMetaBelow = maxW < 300.0 && textScale >= 1.5;
                      final badgeMaxW = (maxW * 0.28).clamp(52.0, 96.0);
                      final stepMaxW = (maxW * 0.18).clamp(36.0, 60.0);
                      final statusMaxW = (maxW * 0.18).clamp(40.0, 64.0);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              if (running)
                                RunningPulseDot(color: c.running, size: 11)
                              else if (failed)
                                Icon(Icons.error_outline,
                                    size: 15, color: c.destructive)
                              else
                                Icon(Icons.account_tree_outlined,
                                    size: 15, color: c.foregroundSubtle),
                              const SizedBox(width: 6),
                              ConstrainedBox(
                                constraints:
                                    BoxConstraints(maxWidth: badgeMaxW),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 5, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: running
                                        ? c.running.withValues(alpha: 0.14)
                                        : (failed
                                            ? c.destructive
                                                .withValues(alpha: 0.12)
                                            : c.secondary),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    header.badge,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: running
                                          ? c.running
                                          : (failed
                                              ? c.destructive
                                              : c.foregroundSubtle),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: running
                                    ? ShimmerText(
                                        text: header.headline,
                                        maxLines: 1,
                                        style: TextStyle(
                                          fontSize: AppType.uiBase,
                                          fontWeight: FontWeight.w500,
                                          color: titleColor,
                                        ),
                                      )
                                    : Text(
                                        header.headline,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiBase,
                                          fontWeight: FontWeight.w500,
                                          color: titleColor,
                                        ),
                                      ),
                              ),
                              if (!compactMetaBelow && stepCount > 0) ...[
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints:
                                      BoxConstraints(maxWidth: stepMaxW),
                                  child: Text(
                                    s.subagentStepsCount(stepCount),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                ),
                              ],
                              if (!compactMetaBelow && showStatus) ...[
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints:
                                      BoxConstraints(maxWidth: statusMaxW),
                                  child: Text(
                                    s.localizeToolStatus(effectiveStatus!),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w500,
                                      color: failed ? c.destructive : c.running,
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 2),
                              Icon(
                                expanded
                                    ? Icons.expand_less
                                    : Icons.expand_more,
                                size: 16,
                                color: c.foregroundSubtlest,
                              ),
                            ],
                          ),
                          if (compactMetaBelow && (stepCount > 0 || showStatus))
                            Padding(
                              padding: const EdgeInsets.only(
                                  left: 21, top: 3, right: 4),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 2,
                                children: [
                                  if (stepCount > 0)
                                    Text(
                                      s.subagentStepsCount(stepCount),
                                      style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.foregroundSubtlest),
                                    ),
                                  if (showStatus)
                                    Text(
                                      s.localizeToolStatus(effectiveStatus!),
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w500,
                                        color:
                                            failed ? c.destructive : c.running,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          if (collapsedSubline != null &&
                              collapsedSubline.isNotEmpty)
                            Padding(
                              key: Key('subagent_live_${entry.id}'),
                              padding: const EdgeInsets.only(
                                  left: 21, top: 3, right: 4),
                              child: Text(
                                collapsedSubline,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: running
                                      ? c.running.withValues(alpha: 0.9)
                                      : c.foregroundSubtlest,
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 300),
            curve: Curves.easeInOutCubic,
            alignment: Alignment.topCenter,
            clipBehavior: Clip.antiAlias,
            child: expanded
                ? Padding(
                    key: Key('subagent_drawer_${entry.id}'),
                    padding: const EdgeInsets.fromLTRB(10, 0, 8, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(
                            height: 1,
                            thickness: 0.5,
                            color: c.border.withValues(alpha: 0.6)),
                        const SizedBox(height: 6),
                        if (!hasAnyDetail)
                          Text(
                            running
                                ? s.subagentNoDetailsYet
                                : s.subagentNoDetailsFinished,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          )
                        else ...[
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 260),
                            child: SingleChildScrollView(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (toolStepsSummary != null)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Row(
                                        children: [
                                          Icon(Icons.layers_outlined,
                                              size: 13,
                                              color: c.foregroundSubtlest),
                                          const SizedBox(width: 5),
                                          Expanded(
                                            child: Text(
                                              toolStepsSummary,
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
                                  if (steps.isEmpty && activityText.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Padding(
                                            padding:
                                                const EdgeInsets.only(top: 1.5),
                                            child: Icon(
                                              Icons.bolt_outlined,
                                              size: 13,
                                              color: running
                                                  ? c.running
                                                  : c.foregroundSubtlest,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          Expanded(
                                            child: Text(
                                              activityText,
                                              style: TextStyle(
                                                fontSize: AppType.uiXs,
                                                color: running
                                                    ? c.running
                                                    : c.foregroundSubtle,
                                                height: 1.4,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (promptText.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            s.subagentPromptHeading,
                                            style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              fontWeight: FontWeight.w600,
                                              color: c.foregroundSubtlest,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            promptText,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtle,
                                              height: 1.45,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (steps.isNotEmpty) ...[
                                    Text(
                                      s.subagentStepsHeading,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.foregroundSubtlest,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    for (final step in steps)
                                      _SubagentStepTile(
                                        step: step,
                                        strings: s,
                                        compact: true,
                                        parentRunning: running,
                                      ),
                                  ],
                                  if (showSeparateResult) ...[
                                    const SizedBox(height: 6),
                                    Text(
                                      s.subagentResultHeading,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: failed
                                            ? c.destructive
                                            : c.foregroundSubtlest,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      resultText,
                                      maxLines: 8,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: failed
                                            ? c.destructive
                                            : c.foregroundSubtle,
                                        height: 1.45,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Align(
                            alignment: Alignment.centerRight,
                            child: InkWell(
                              key: Key('subagent_inspect_${entry.id}'),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              onTap: () => _openDetailSheet(
                                  context, header, running, failed),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 4),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      s.subagentInspectFull,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w500,
                                        color: c.brandAccentBright,
                                      ),
                                    ),
                                    const SizedBox(width: 3),
                                    Icon(Icons.open_in_full,
                                        size: 12, color: c.brandAccentBright),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _SubagentStepTile extends StatelessWidget {
  const _SubagentStepTile({
    required this.step,
    required this.strings,
    required this.compact,
    required this.parentRunning,
  });

  final SubagentStepEntry step;
  final KiteonStrings strings;
  final bool compact;
  final bool parentRunning;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final stepFailed = isToolFailedOrDenied(step.status);
    final stepRunning = parentRunning &&
        (step.status?.toLowerCase() == 'in_progress' ||
            step.status?.toLowerCase() == 'running');

    final IconData icon;
    final Color iconColor;
    final String primaryText;
    if (step.kind == 'tool') {
      final synthetic = TimelineEntry(
        id: step.id,
        seq: 0,
        kind: TimelineEntryKind.toolCall,
        title: step.title,
        toolKind: step.toolKind,
        status: step.status,
      );
      icon = iconForToolBucket(classifyToolActionBucket(synthetic));
      iconColor = stepRunning
          ? c.running
          : (stepFailed ? c.destructive : c.foregroundSubtlest);
      primaryText = formatCleanToolTitle(synthetic, strings);
    } else if (step.kind == 'thought') {
      icon = Icons.psychology_outlined;
      iconColor = c.foregroundSubtlest;
      primaryText = (step.text ?? '').trim();
    } else if (step.kind == 'error') {
      icon = Icons.error_outline;
      iconColor = c.destructive;
      primaryText = (step.text ?? '').trim();
    } else {
      icon = Icons.chat_bubble_outline;
      iconColor = c.foregroundSubtle;
      primaryText = (step.text ?? '').trim();
    }

    if (primaryText.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 13, color: iconColor),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  primaryText,
                  maxLines: compact ? (step.kind == 'message' ? 3 : 1) : null,
                  overflow:
                      compact ? TextOverflow.ellipsis : TextOverflow.visible,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: step.kind == 'error' || stepFailed
                        ? c.destructive
                        : (step.kind == 'message'
                            ? c.foreground
                            : c.foregroundSubtle),
                    height: 1.4,
                  ),
                ),
                if (!compact &&
                    step.kind == 'tool' &&
                    step.text != null &&
                    step.text!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(4),
                        border:
                            Border.all(color: c.border.withValues(alpha: 0.6)),
                      ),
                      child: Text(
                        step.text!.trim(),
                        maxLines: 6,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontFamily: 'monospace',
                          color: c.foregroundSubtlest,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-height modal sheet for inspecting a subagent's prompt, chronological
/// steps, and full Markdown output comfortably on narrow mobile viewports.
/// Automatically updates live when [liveListenable] and [liveResolver] are provided,
/// rebuilding only when this subagent's own entry or running state changes.
class SubagentDetailSheet extends StatefulWidget {
  const SubagentDetailSheet({
    super.key,
    required this.entry,
    required this.badge,
    required this.headline,
    required this.running,
    required this.failed,
    required this.strings,
    required this.codeHighlightEnabled,
    this.liveListenable,
    this.liveResolver,
    this.embedded = false,
  });

  final TimelineEntry entry;
  final String badge;
  final String headline;
  final bool running;
  final bool failed;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final Listenable? liveListenable;
  final SubagentLiveResolver? liveResolver;
  final bool embedded;

  @override
  State<SubagentDetailSheet> createState() => _SubagentDetailSheetState();
}

class _SubagentDetailSheetState extends State<SubagentDetailSheet> {
  late TimelineEntry _curEntry;
  late String _curBadge;
  late String _curHeadline;
  late bool _curRunning;
  late bool _curFailed;

  @override
  void initState() {
    super.initState();
    _syncFromResolver(notify: false);
    widget.liveListenable?.addListener(_onLiveChanged);
  }

  @override
  void didUpdateWidget(covariant SubagentDetailSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.liveListenable != widget.liveListenable) {
      oldWidget.liveListenable?.removeListener(_onLiveChanged);
      widget.liveListenable?.addListener(_onLiveChanged);
    }
    _syncFromResolver(notify: false);
  }

  @override
  void dispose() {
    widget.liveListenable?.removeListener(_onLiveChanged);
    super.dispose();
  }

  void _onLiveChanged() {
    if (!mounted) return;
    _syncFromResolver(notify: true);
  }

  static bool _subagentEntriesEqual(TimelineEntry a, TimelineEntry b) {
    if (identical(a, b)) return true;
    if (a.id != b.id ||
        a.seq != b.seq ||
        a.status != b.status ||
        a.title != b.title ||
        a.rawOutput != b.rawOutput) {
      return false;
    }
    final sa = a.subagent;
    final sb = b.subagent;
    if (identical(sa, sb)) return true;
    if (sa == null || sb == null) return false;
    if (sa.id != sb.id ||
        sa.status != sb.status ||
        sa.title != sb.title ||
        sa.agentType != sb.agentType ||
        sa.description != sb.description ||
        sa.subtitle != sb.subtitle ||
        sa.prompt != sb.prompt ||
        sa.currentActivity != sb.currentActivity ||
        sa.result != sb.result ||
        sa.effectiveStepCount != sb.effectiveStepCount ||
        sa.steps.length != sb.steps.length) {
      return false;
    }
    for (var i = 0; i < sa.steps.length; i++) {
      final stA = sa.steps[i];
      final stB = sb.steps[i];
      if (stA.id != stB.id ||
          stA.kind != stB.kind ||
          stA.status != stB.status ||
          stA.title != stB.title ||
          stA.text != stB.text) {
        return false;
      }
    }
    return true;
  }

  void _syncFromResolver({required bool notify}) {
    final resolver = widget.liveResolver;
    final resolved = resolver != null ? resolver(widget.entry) : null;
    final nextEntry = resolved?.entry ?? widget.entry;
    final nextTurnRunning = resolved?.turnRunning ?? widget.running;
    final nextStatus = nextEntry.subagent?.status ?? nextEntry.status;
    final nextFailed =
        resolved != null ? isToolFailedOrDenied(nextStatus) : widget.failed;
    final nextRunning = resolved != null
        ? isToolRunningStatus(nextStatus, turnRunning: nextTurnRunning)
        : widget.running;
    final nextHeader = resolved != null
        ? formatSubagentHeader(nextEntry, widget.strings)
        : (badge: widget.badge, headline: widget.headline);

    if (!notify) {
      _curEntry = nextEntry;
      _curBadge = nextHeader.badge;
      _curHeadline = nextHeader.headline;
      _curRunning = nextRunning;
      _curFailed = nextFailed;
      return;
    }

    if (nextRunning == _curRunning &&
        nextFailed == _curFailed &&
        nextHeader.badge == _curBadge &&
        nextHeader.headline == _curHeadline &&
        _subagentEntriesEqual(_curEntry, nextEntry)) {
      return;
    }
    setState(() {
      _curEntry = nextEntry;
      _curBadge = nextHeader.badge;
      _curHeadline = nextHeader.headline;
      _curRunning = nextRunning;
      _curFailed = nextFailed;
    });
  }

  Widget _buildSheetContent(
    BuildContext context, {
    required TimelineEntry curEntry,
    required String curBadge,
    required String curHeadline,
    required bool curRunning,
    required bool curFailed,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final sub = curEntry.subagent;
    final steps = sub?.steps ?? const <SubagentStepEntry>[];
    final promptText = sub?.prompt?.trim() ?? '';
    final activityText = (sub?.currentActivity?.trim().isNotEmpty == true)
        ? sub!.currentActivity!.trim()
        : (sub?.subtitle?.trim() ?? '');
    final resultText = (sub?.result?.trim().isNotEmpty == true)
        ? sub!.result!.trim()
        : (curEntry.rawOutput?.trim() ?? '');
    final summaryLine = summarizeSubagentToolSteps(steps, s);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: widget.embedded
              ? const EdgeInsets.fromLTRB(12, 8, 8, 8)
              : const EdgeInsets.fromLTRB(16, 0, 12, 10),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: curRunning
                      ? c.running.withValues(alpha: 0.14)
                      : (curFailed
                          ? c.destructive.withValues(alpha: 0.12)
                          : c.secondary),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  curBadge,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: FontWeight.w600,
                    color: curRunning
                        ? c.running
                        : (curFailed ? c.destructive : c.foregroundSubtle),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  curHeadline,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                ),
              ),
              if (resultText.isNotEmpty)
                IconButton(
                  tooltip: s.copyOutputTooltip,
                  icon: Icon(Icons.copy_outlined,
                      size: 18, color: c.foregroundSubtle),
                  onPressed: () {
                    unawaited(Clipboard.setData(ClipboardData(text: resultText))
                        .catchError((Object _) {}));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                          content: Text(s.outputCopied),
                          duration: const Duration(seconds: 1)),
                    );
                  },
                ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 0.6, color: c.border),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              if (summaryLine != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    children: [
                      Icon(Icons.layers_outlined,
                          size: 14, color: c.foregroundSubtlest),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          summaryLine,
                          style: TextStyle(
                              fontSize: AppType.uiCaption,
                              color: c.foregroundSubtle),
                        ),
                      ),
                    ],
                  ),
                ),
              if (steps.isEmpty && activityText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Icon(
                          Icons.bolt_outlined,
                          size: 14,
                          color: curRunning ? c.running : c.foregroundSubtlest,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          activityText,
                          style: TextStyle(
                            fontSize: AppType.uiCaption,
                            color: curRunning ? c.running : c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (promptText.isNotEmpty) ...[
                Text(
                  s.subagentPromptHeading,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: c.border),
                  ),
                  child: SelectableText(
                    promptText,
                    style: TextStyle(
                        fontSize: AppType.uiCaption,
                        color: c.foreground,
                        height: 1.5),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              if (steps.isNotEmpty) ...[
                Text(
                  '${s.subagentStepsHeading} (${sub?.effectiveStepCount ?? steps.length})',
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 6),
                for (final step in steps)
                  _SubagentStepTile(
                    step: step,
                    strings: s,
                    compact: false,
                    parentRunning: curRunning,
                  ),
                const SizedBox(height: 14),
              ],
              if (resultText.isNotEmpty) ...[
                Text(
                  s.subagentResultHeading,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: curFailed ? c.destructive : c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 6),
                KiteonMarkdownView(
                  data: resultText,
                  strings: s,
                  streaming: curRunning,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                ),
              ],
            ],
          ),
        ),
      ],
    );

    if (widget.embedded) {
      return KeyedSubtree(
        key: Key('subagent_inspector_body_${widget.entry.id}'),
        child: content,
      );
    }

    return FractionallySizedBox(
      heightFactor: 0.85,
      child: SafeArea(
        key: Key('subagent_detail_sheet_${widget.entry.id}'),
        top: false,
        child: content,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _buildSheetContent(
      context,
      curEntry: _curEntry,
      curBadge: _curBadge,
      curHeadline: _curHeadline,
      curRunning: _curRunning,
      curFailed: _curFailed,
    );
  }
}
