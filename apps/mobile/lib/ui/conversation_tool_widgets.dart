import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_shared.dart';
import 'inline_diff_preview.dart';
import 'motion.dart';

List<({String label, String value})> _extractReadableToolInputs(
    Map<String, Object?>? rawInput) {
  if (rawInput == null || rawInput.isEmpty) return const [];
  final out = <({String label, String value})>[];
  for (final kv in rawInput.entries) {
    if (kv.key == 'todos' && kv.value is List) continue;
    final val = kv.value;
    if (val == null) continue;
    final formatted = switch (val) {
      String s => s.trim(),
      num n => n.toString(),
      bool b => b ? 'true' : 'false',
      List<Object?> l =>
        l.map((e) => e.toString()).where((s) => s.trim().isNotEmpty).join(', '),
      _ => val.toString().trim(),
    };
    if (formatted.isEmpty) continue;
    out.add((
      label: kv.key,
      value:
          formatted.length > 600 ? '${formatted.substring(0, 597)}…' : formatted
    ));
    if (out.length >= 8) break;
  }
  return out;
}

List<({String text, String status})> _extractTodoInputItems(
    Map<String, Object?>? rawInput) {
  final raw = rawInput?['todos'];
  if (raw is! List) return const [];
  final out = <({String text, String status})>[];
  for (final item in raw.take(24)) {
    if (item is Map<Object?, Object?>) {
      final text =
          (item['content'] ?? item['text'] ?? item['title'] ?? item['subject'])
                  ?.toString()
                  .trim() ??
              '';
      if (text.isEmpty) continue;
      final status = item['status']?.toString().trim().toLowerCase() ??
          (item['completed'] == true ? 'completed' : 'pending');
      out.add((text: text, status: status));
    } else if (item is String && item.trim().isNotEmpty) {
      out.add((text: item.trim(), status: 'pending'));
    }
  }
  return out;
}

/// Compact borderless tool call row:
/// - Regular 14px sans-serif typography (zero card chrome).
/// - Amber icon + [ShimmerText] while running; quiet `foregroundSubtlest` once done.
/// - Redundant "Completed" status badge hidden; non-completed states stay explicit.
/// - Failed/denied tools auto-expand in smart mode; successful edits stay as
///   one-line summaries with diff totals until tapped.
/// - Tappable whenever diffs, locations, structured inputs, todos, or outputs exist.
class QuietToolRow extends StatelessWidget {
  const QuietToolRow({
    super.key,
    required this.entry,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.isSearchTarget,
    required this.manualOpen,
    required this.cachedDiffTotals,
    required this.locationsFilter,
    required this.onToggle,
    required this.onOpenFullDiff,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissed = false,
    this.onDismissSearchReveal,
  });

  final TimelineEntry entry;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool isSearchTarget;
  final bool? manualOpen;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final ValueChanged<bool> onToggle;
  final void Function(String path) onOpenFullDiff;
  final bool searchDismissed;
  final VoidCallback? onDismissSearchReveal;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final hasDiffs = entry.diffs.isNotEmpty;
    final failed = isToolFailedOrDenied(entry.status);
    final running = isToolRunningStatus(entry.status, turnRunning: turnRunning);
    final normStatus = entry.status?.trim().toLowerCase() ?? '';
    final isStaleActive = !running &&
        (normStatus == 'in_progress' ||
            normStatus == 'running' ||
            normStatus == 'pending');
    final defaultOpen = switch (toolDetailsDisplayMode) {
      ToolDetailsDisplayMode.smart => failed,
      ToolDetailsDisplayMode.collapsed => false,
      ToolDetailsDisplayMode.expanded => true,
    };
    final searchReveal = isSearchTarget && !searchDismissed;
    final baseOpen = manualOpen ?? defaultOpen;
    final expanded = searchReveal || baseOpen;
    final diffTotals = hasDiffs ? cachedDiffTotals(entry) : null;
    final extraLocations = locationsFilter(entry.locations, entry.diffs);
    final todoItems = _extractTodoInputItems(entry.rawInput);
    final inputFields = hasDiffs
        ? const <({String label, String value})>[]
        : _extractReadableToolInputs(entry.rawInput);
    final outputText = entry.rawOutput?.trim() ?? '';
    final hasExpandableDetails = hasDiffs ||
        extraLocations.isNotEmpty ||
        todoItems.isNotEmpty ||
        inputFields.isNotEmpty ||
        outputText.isNotEmpty;

    final Color iconColor;
    final Color titleColor;
    if (running) {
      iconColor = c.running;
      titleColor = c.running;
    } else if (failed) {
      iconColor = c.destructive;
      titleColor = c.destructive;
    } else if (hasDiffs) {
      iconColor = c.foregroundSubtle;
      titleColor = c.foreground;
    } else {
      iconColor = c.foregroundSubtlest;
      titleColor = c.foregroundSubtlest;
    }

    final showStatus = normStatus.isNotEmpty &&
        !isToolCompletedStatus(normStatus) &&
        (running || failed || isStaleActive);
    final titleText = formatCleanToolTitle(entry, strings);
    final bucket = classifyToolActionBucket(entry);

    final headerRow = InkWell(
      key: Key('tool_row_${entry.id}'),
      borderRadius: BorderRadius.circular(4),
      onTap: hasExpandableDetails
          ? () {
              final nextOpen = !expanded;
              if (searchReveal && !nextOpen) {
                onDismissSearchReveal?.call();
                if (baseOpen) onToggle(false);
                return;
              }
              onToggle(nextOpen);
            }
          : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: Row(
            children: [
              Icon(iconForToolBucket(bucket, hasDiffs: hasDiffs),
                  size: 15, color: iconColor),
              const SizedBox(width: 7),
              Expanded(
                child: running
                    ? Row(
                        children: [
                          Expanded(
                            child: ShimmerText(
                              text: titleText,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: AppType.uiBase,
                                fontWeight: FontWeight.w500,
                                color: c.running,
                              ),
                            ),
                          ),
                          if (diffTotals != null &&
                              (diffTotals.add > 0 || diffTotals.del > 0))
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 84),
                              child: DiffCountLabel(
                                  add: diffTotals.add, del: diffTotals.del),
                            ),
                        ],
                      )
                    : Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: titleText),
                            if (diffTotals != null &&
                                (diffTotals.add > 0 || diffTotals.del > 0)) ...[
                              TextSpan(
                                text: '  +${diffTotals.add}',
                                style: TextStyle(
                                  color: c.diffAdded,
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiSm,
                                ),
                              ),
                              TextSpan(
                                text: ' -${diffTotals.del}',
                                style: TextStyle(
                                  color: c.diffRemoved,
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiSm,
                                ),
                              ),
                            ],
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight:
                              hasDiffs ? FontWeight.w500 : FontWeight.w400,
                          color: titleColor,
                        ),
                      ),
              ),
              if (showStatus) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 96),
                  child: Text(
                    strings.localizeToolStatus(entry.status!),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w500,
                      color: failed
                          ? c.destructive
                          : (running ? c.running : c.foregroundSubtlest),
                    ),
                  ),
                ),
              ],
              if (hasExpandableDetails) ...[
                const SizedBox(width: 2),
                Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                  size: 15,
                  color: c.foregroundSubtlest,
                ),
              ],
            ],
          ),
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hasExpandableDetails)
          Semantics(
            button: true,
            expanded: expanded,
            label: titleText,
            child: headerRow,
          )
        else
          headerRow,
        AnimatedSize(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: expanded && hasExpandableDetails
              ? Padding(
                  padding: const EdgeInsets.only(left: 22, top: 2, bottom: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (extraLocations.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(
                              bottom: (hasDiffs ||
                                      todoItems.isNotEmpty ||
                                      inputFields.isNotEmpty ||
                                      outputText.isNotEmpty)
                                  ? 6
                                  : 2),
                          child: Text(
                            extraLocations.join('\n'),
                            key: Key('tool_locations_${entry.id}'),
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                      if (todoItems.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final td in todoItems)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 2),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Padding(
                                        padding: const EdgeInsets.only(top: 2),
                                        child: Icon(
                                          td.status == 'completed'
                                              ? Icons.check_circle_outline
                                              : (td.status == 'in_progress'
                                                  ? Icons.radio_button_checked
                                                  : Icons
                                                      .radio_button_unchecked),
                                          size: 13,
                                          color: td.status == 'completed'
                                              ? c.success
                                              : (td.status == 'in_progress'
                                                  ? c.running
                                                  : c.foregroundSubtlest),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          td.text,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            color: td.status == 'completed'
                                                ? c.foregroundSubtlest
                                                : c.foregroundSubtle,
                                            decoration: td.status == 'completed'
                                                ? TextDecoration.lineThrough
                                                : null,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (inputFields.isNotEmpty)
                        Container(
                          key: Key('tool_input_${entry.id}'),
                          margin: EdgeInsets.only(
                              bottom:
                                  outputText.isNotEmpty || hasDiffs ? 6 : 2),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 6),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.border.withValues(alpha: 0.7)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final f in inputFields)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 1.5),
                                  child: Text.rich(
                                    TextSpan(
                                      children: [
                                        TextSpan(
                                          text: '${f.label}: ',
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontWeight: FontWeight.w600,
                                            color: c.foregroundSubtlest,
                                          ),
                                        ),
                                        TextSpan(
                                          text: f.value,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontFamily: 'monospace',
                                            color: c.foregroundSubtle,
                                          ),
                                        ),
                                      ],
                                    ),
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (outputText.isNotEmpty)
                        Container(
                          key: Key('tool_output_${entry.id}'),
                          margin: EdgeInsets.only(bottom: hasDiffs ? 6 : 2),
                          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.border.withValues(alpha: 0.7)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Text(
                                    strings.toolOutputHeading,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: c.foregroundSubtlest,
                                    ),
                                  ),
                                  const Spacer(),
                                  Semantics(
                                    button: true,
                                    label: strings.copyOutputTooltip,
                                    child: Tooltip(
                                      message: strings.copyOutputTooltip,
                                      child: InkWell(
                                        key:
                                            Key('copy_tool_output_${entry.id}'),
                                        borderRadius: BorderRadius.circular(4),
                                        onTap: () {
                                          unawaited(Clipboard.setData(
                                                  ClipboardData(
                                                      text: outputText))
                                              .catchError((Object _) {}));
                                          ScaffoldMessenger.maybeOf(context)
                                              ?.showSnackBar(
                                            SnackBar(
                                              content:
                                                  Text(strings.outputCopied),
                                              duration:
                                                  const Duration(seconds: 1),
                                            ),
                                          );
                                        },
                                        child: SizedBox(
                                          width: 36,
                                          height: 36,
                                          child: Center(
                                            child: Icon(Icons.copy_outlined,
                                                size: 15,
                                                color: c.foregroundSubtlest),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxHeight: 200),
                                child: SingleChildScrollView(
                                  child: SelectableText(
                                    outputText,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontFamily: 'monospace',
                                      color: failed
                                          ? c.destructive
                                          : c.foregroundSubtle,
                                      height: 1.45,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (hasDiffs)
                        InlineDiffPreview(
                          diffs: entry.diffs,
                          strings: strings,
                          collapsible: true,
                          codeHighlightEnabled: codeHighlightEnabled,
                          onOpenFullDiff: onOpenFullDiff,
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

/// Quiet collapsible group for >= 2 consecutive non-subagent tool calls across
/// categories (web fetches, file reads, searches, file edits, shell commands,
/// todo updates, helper tools, and optionally failed calls).
class QuietToolGroupRow extends StatelessWidget {
  const QuietToolGroupRow({
    super.key,
    required this.unit,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.matchedEntryIndices,
    required this.activeSearchEntryIdx,
    required this.entryKeyResolver,
    required this.cachedDiffTotals,
    required this.locationsFilter,
    required this.manualOpen,
    required this.toolOpenMap,
    required this.onToggleGroup,
    required this.onToggleTool,
    required this.onOpenFullDiff,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissedKeys = const <String>{},
    this.groupDismissKey,
    this.onDismissSearchReveal,
  });

  final ToolGroupWorkUnit unit;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final bool? manualOpen;
  final Map<String, bool> toolOpenMap;
  final ValueChanged<bool> onToggleGroup;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String path) onOpenFullDiff;
  final Set<String> searchDismissedKeys;
  final String? groupDismissKey;
  final void Function(String key)? onDismissSearchReveal;

  IconData _groupIcon() {
    final activeBuckets = unit.bucketCounts.entries
        .where((e) => e.value > 0)
        .map((e) => e.key)
        .toList(growable: false);
    if (activeBuckets.length == 1) {
      return iconForToolBucket(activeBuckets.single);
    }
    if (unit.kind == ToolGroupKind.explore) return Icons.search_outlined;
    if (unit.kind == ToolGroupKind.edit) return Icons.edit_note_outlined;
    if (unit.kind == ToolGroupKind.terminal) return Icons.terminal_outlined;
    return Icons.layers_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final items = unit.items;
    final effectiveGroupDismissKey =
        groupDismissKey ?? 'group::${unit.groupKey}';
    final rawSearchReveal = items.any((it) => it.index == activeSearchEntryIdx);
    final searchReveal = rawSearchReveal &&
        !searchDismissedKeys.contains(effectiveGroupDismissKey);
    final baseOpen = manualOpen ??
        (toolDetailsDisplayMode == ToolDetailsDisplayMode.expanded);
    final expanded = searchReveal || baseOpen;

    IndexedTimelineEntry? activeRunningItem;
    if (turnRunning) {
      for (var i = items.length - 1; i >= 0; i--) {
        if (isToolRunningStatus(items[i].entry.status, turnRunning: true)) {
          activeRunningItem = items[i];
          break;
        }
      }
    }
    final isRunning = activeRunningItem != null;
    var totalAdd = 0;
    var totalDel = 0;
    var hasAnyDiffs = false;
    for (final it in items) {
      if (it.entry.diffs.isNotEmpty) {
        hasAnyDiffs = true;
        final t = cachedDiffTotals(it.entry);
        totalAdd += t.add;
        totalDel += t.del;
      }
    }
    final baseLabel = formatToolGroupSummary(
      unit.bucketCounts,
      s,
      editedFileCount: unit.editedFileCount,
    );
    final activeTitle = activeRunningItem != null
        ? formatCleanToolTitle(activeRunningItem.entry, s)
        : '';
    final label = isRunning && activeTitle.isNotEmpty
        ? '$baseLabel · $activeTitle'
        : baseLabel;
    final icon = _groupIcon();
    final hasFailures = unit.failedCount > 0;
    final iconColor = isRunning
        ? c.running
        : (hasFailures
            ? c.destructive
            : (hasAnyDiffs ? c.foregroundSubtle : c.foregroundSubtlest));
    final titleColor = isRunning
        ? c.running
        : (hasAnyDiffs ? c.foreground : c.foregroundSubtlest);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: label,
          child: InkWell(
            key: Key('tool_group_${unit.groupKey}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () {
              final nextOpen = !expanded;
              if (searchReveal && !nextOpen) {
                onDismissSearchReveal?.call(effectiveGroupDismissKey);
                if (baseOpen) onToggleGroup(false);
                return;
              }
              onToggleGroup(nextOpen);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
                child: Row(
                  children: [
                    Icon(icon, size: 15, color: iconColor),
                    const SizedBox(width: 7),
                    Expanded(
                      child: isRunning
                          ? ShimmerText(
                              text: label,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: AppType.uiBase,
                                fontWeight: FontWeight.w500,
                                color: c.running,
                              ),
                            )
                          : Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiBase,
                                fontWeight: hasAnyDiffs
                                    ? FontWeight.w500
                                    : FontWeight.w400,
                                color: titleColor,
                              ),
                            ),
                    ),
                    if (hasFailures) ...[
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 72),
                        child: Text(
                          s.toolGroupFailedBadge(unit.failedCount),
                          key: Key('tool_group_failed_${unit.groupKey}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                            color: c.destructive,
                          ),
                        ),
                      ),
                    ],
                    if (totalAdd > 0 || totalDel > 0)
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 88),
                        child: DiffCountLabel(add: totalAdd, del: totalDel),
                      ),
                    const SizedBox(width: 4),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 15,
                      color: c.foregroundSubtlest,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: expanded
              ? Padding(
                  padding: const EdgeInsets.only(left: 14, bottom: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final item in items)
                        Builder(
                          builder: (_) {
                            final stateKey = timelineEntryStateKey(item.entry);
                            final toolDismissKey = 'tool::$stateKey';
                            return KeyedSubtree(
                              key: entryKeyResolver(item.entry, item.index),
                              child: SearchHighlightFrame(
                                isMatched:
                                    matchedEntryIndices.contains(item.index),
                                isActiveMatch:
                                    item.index == activeSearchEntryIdx,
                                child: QuietToolRow(
                                  key: ValueKey('tool_widget_$stateKey'),
                                  entry: item.entry,
                                  turnRunning: turnRunning,
                                  strings: s,
                                  codeHighlightEnabled: codeHighlightEnabled,
                                  toolDetailsDisplayMode:
                                      toolDetailsDisplayMode,
                                  isSearchTarget:
                                      item.index == activeSearchEntryIdx,
                                  searchDismissed: searchDismissedKeys
                                      .contains(toolDismissKey),
                                  onDismissSearchReveal:
                                      onDismissSearchReveal != null
                                          ? () => onDismissSearchReveal!(
                                              toolDismissKey)
                                          : null,
                                  manualOpen: toolOpenMap[stateKey],
                                  cachedDiffTotals: cachedDiffTotals,
                                  locationsFilter: locationsFilter,
                                  onToggle: (next) =>
                                      onToggleTool(stateKey, next),
                                  onOpenFullDiff: onOpenFullDiff,
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}
