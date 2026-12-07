import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_shared.dart';
import 'inline_diff_preview.dart';
import 'motion.dart';

/// Collapsed-turn file-change summary row merging >= 2 diff-bearing edits into
/// one scannable header (`Edited N files (M edits) +add -del`).
///
/// - When all edits target a single file, expanding reveals that file's merged
///   [InlineDiffPreview] in one tap.
/// - When edits span multiple files, expanding reveals one merged row per file;
///   tapping any file row reveals its combined inline diff and full-diff button.
class TurnDiffSummaryGroupRow extends StatelessWidget {
  const TurnDiffSummaryGroupRow({
    super.key,
    required this.summaryStateKey,
    required this.items,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.matchedEntryIndices,
    required this.activeSearchEntryIdx,
    required this.entryKeyResolver,
    required this.cachedDiffTotals,
    required this.manualOpen,
    required this.toolOpenMap,
    required this.onToggleSummary,
    required this.onToggleTool,
    required this.onOpenFullDiff,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissedKeys = const <String>{},
    this.summaryDismissKey,
    this.onDismissSearchReveal,
  });

  final String summaryStateKey;
  final List<IndexedTimelineEntry> items;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final bool? manualOpen;
  final Map<String, bool> toolOpenMap;
  final ValueChanged<bool> onToggleSummary;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String path) onOpenFullDiff;
  final Set<String> searchDismissedKeys;
  final String? summaryDismissKey;
  final void Function(String key)? onDismissSearchReveal;

  ({int add, int del}) _fileDiffTotals(MergedFileChangeGroup fg) {
    final allSinglePath = fg.entries.every(
      (e) => e.entry.diffs
          .every((d) => normalizeToolFilePath(d.path) == fg.normalizedPath),
    );
    if (allSinglePath) {
      var add = 0;
      var del = 0;
      for (final e in fg.entries) {
        final t = cachedDiffTotals(e.entry);
        add += t.add;
        del += t.del;
      }
      return (add: add, del: del);
    }
    var add = 0;
    var del = 0;
    for (final d in fg.diffs) {
      final u = computeUnifiedDiffCached(d.oldText, d.newText);
      add += u.additions;
      del += u.deletions;
    }
    return (add: add, del: del);
  }

  List<({String text, bool failed})> _entryOutputsFor(
      List<IndexedTimelineEntry> entries) {
    final out = <({String text, bool failed})>[];
    for (final item in entries) {
      final text = item.entry.rawOutput?.trim() ?? '';
      if (text.isEmpty) continue;
      out.add((text: text, failed: isToolFailedOrDenied(item.entry.status)));
    }
    return out;
  }

  bool _hasRenderableDiffLines(List<DiffContent> diffs) {
    for (final d in diffs) {
      if ((d.oldText ?? '') != d.newText) return true;
      if (d.oldText == null && d.newText.isNotEmpty) return true;
    }
    return false;
  }

  Widget _buildOutputsSection(AppColors c, KiteonStrings s,
      List<({String text, bool failed})> outputs) {
    if (outputs.isEmpty) return const SizedBox.shrink();
    final hasAnyFailed = outputs.any((o) => o.failed);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(
          color: hasAnyFailed
              ? c.destructive.withValues(alpha: 0.45)
              : c.border.withValues(alpha: 0.7),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            s.toolOutputHeading,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w600,
              color: hasAnyFailed ? c.destructive : c.foregroundSubtlest,
            ),
          ),
          const SizedBox(height: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              child: SelectableText(
                outputs.map((o) => o.text).join('\n---\n'),
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: hasAnyFailed ? c.destructive : c.foregroundSubtle,
                  height: 1.45,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoLineChangesNote(AppColors c, KiteonStrings s) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Text(
        s.noLineChanges,
        style: TextStyle(
          fontSize: AppType.uiXs,
          color: c.foregroundSubtlest,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final fileGroups =
        buildMergedFileChangeGroups(items, turnRunning: turnRunning);
    final effectiveDismissKey = summaryDismissKey ?? 'group::$summaryStateKey';
    final anyMatched =
        items.any((it) => matchedEntryIndices.contains(it.index));
    final rawSearchReveal = items.any((it) => it.index == activeSearchEntryIdx);
    final searchReveal =
        rawSearchReveal && !searchDismissedKeys.contains(effectiveDismissKey);
    final baseOpen = manualOpen ??
        (toolDetailsDisplayMode == ToolDetailsDisplayMode.expanded);
    final expanded = searchReveal || baseOpen;

    var totalAdd = 0;
    var totalDel = 0;
    var failedCount = 0;
    var isRunning = false;
    for (final it in items) {
      final t = cachedDiffTotals(it.entry);
      totalAdd += t.add;
      totalDel += t.del;
      if (isToolFailedOrDenied(it.entry.status)) failedCount += 1;
      if (turnRunning &&
          isToolRunningStatus(it.entry.status, turnRunning: true)) {
        isRunning = true;
      }
    }

    final headerTitle = fileGroups.length == 1
        ? s.turnDiffSummarySingleFile(fileGroups.single.fileName, items.length)
        : (fileGroups.length >= 2
            ? s.turnDiffSummaryMultiFiles(fileGroups.length, items.length)
            : s.toolBucketSingleFileEdit(items.length, 0));

    final iconColor = isRunning
        ? c.running
        : (failedCount > 0 ? c.destructive : c.foregroundSubtle);
    final titleColor = isRunning ? c.running : c.foreground;

    final header = Semantics(
      button: true,
      expanded: expanded,
      label: headerTitle,
      child: InkWell(
        key: Key('turn_diff_summary_$summaryStateKey'),
        borderRadius: BorderRadius.circular(4),
        onTap: () {
          final nextOpen = !expanded;
          if (searchReveal && !nextOpen) {
            onDismissSearchReveal?.call(effectiveDismissKey);
            if (baseOpen) onToggleSummary(false);
            return;
          }
          onToggleSummary(nextOpen);
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.edit_note_outlined, size: 15, color: iconColor),
                const SizedBox(width: 7),
                Expanded(
                  child: isRunning
                      ? ShimmerText(
                          text: headerTitle,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: AppType.uiBase,
                            fontWeight: FontWeight.w500,
                            color: c.running,
                          ),
                        )
                      : Text(
                          headerTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiBase,
                            fontWeight: FontWeight.w500,
                            color: titleColor,
                          ),
                        ),
                ),
                if (failedCount > 0) ...[
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 72),
                    child: Text(
                      s.toolGroupFailedBadge(failedCount),
                      key: Key('turn_diff_summary_failed_$summaryStateKey'),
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
    );

    // Single-file case: one tap reveals the merged inline diff directly.
    if (fileGroups.length <= 1) {
      final anchorItem = items.firstWhere(
        (it) => it.index == activeSearchEntryIdx,
        orElse: () => items.first,
      );
      final combinedDiffs = fileGroups.isNotEmpty
          ? fileGroups.single.diffs
          : [for (final it in items) ...it.entry.diffs];
      final entryOutputs = _entryOutputsFor(items);
      final hasRenderableDiff = _hasRenderableDiffLines(combinedDiffs);
      return KeyedSubtree(
        key: entryKeyResolver(anchorItem.entry, anchorItem.index),
        child: SearchHighlightFrame(
          isMatched: anyMatched,
          isActiveMatch: rawSearchReveal,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              AnimatedSize(
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 300),
                curve: Curves.easeInOutCubic,
                alignment: Alignment.topCenter,
                clipBehavior: Clip.antiAlias,
                child: expanded
                    ? Padding(
                        padding:
                            const EdgeInsets.only(left: 22, top: 2, bottom: 6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildOutputsSection(c, s, entryOutputs),
                            if (hasRenderableDiff)
                              InlineDiffPreview(
                                diffs: combinedDiffs,
                                strings: s,
                                collapsible: true,
                                codeHighlightEnabled: codeHighlightEnabled,
                                onOpenFullDiff: onOpenFullDiff,
                              )
                            else if (entryOutputs.isEmpty)
                              _buildNoLineChangesNote(c, s),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
      );
    }

    // Multi-file case: expanding shows one merged row per file; tapping any
    // file reveals its combined InlineDiffPreview.
    // Assign each GlobalKey anchor fewest-entries-first so shared multi-file
    // patch entries bind to their specific file without stealing a shared row's anchor.
    final anchorByFileIdx = <int, IndexedTimelineEntry>{};
    if (expanded) {
      final attachedEntryIndices = <int>{};
      final fileOrder = List<int>.generate(fileGroups.length, (i) => i)
        ..sort((a, b) => fileGroups[a]
            .entries
            .length
            .compareTo(fileGroups[b].entries.length));
      for (final fi in fileOrder) {
        final fg = fileGroups[fi];
        IndexedTimelineEntry? picked;
        for (final e in fg.entries) {
          if (e.index == activeSearchEntryIdx &&
              !attachedEntryIndices.contains(e.index)) {
            picked = e;
            break;
          }
        }
        picked ??= () {
          for (final e in fg.entries) {
            if (!attachedEntryIndices.contains(e.index)) return e;
          }
          return null;
        }();
        if (picked != null) {
          attachedEntryIndices.add(picked.index);
          anchorByFileIdx[fi] = picked;
        }
      }
    }

    final collapsedAnchor = !expanded
        ? items.firstWhere(
            (it) => it.index == activeSearchEntryIdx,
            orElse: () => items.first,
          )
        : null;
    final headerFramed = SearchHighlightFrame(
      isMatched: !expanded && anyMatched,
      isActiveMatch: !expanded && rawSearchReveal,
      child: header,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (collapsedAnchor != null)
          KeyedSubtree(
            key: entryKeyResolver(collapsedAnchor.entry, collapsedAnchor.index),
            child: headerFramed,
          )
        else
          headerFramed,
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
                      for (var fi = 0; fi < fileGroups.length; fi++)
                        Builder(
                          builder: (_) {
                            final fg = fileGroups[fi];
                            final fileStateKey =
                                '$summaryStateKey::file::${fg.normalizedPath}';
                            final fileDismissKey = 'tool::$fileStateKey';
                            final fgMatched = fg.entries.any(
                                (e) => matchedEntryIndices.contains(e.index));
                            final fgActive = fg.entries
                                .any((e) => e.index == activeSearchEntryIdx);
                            final fgSearchReveal = fgActive &&
                                !searchDismissedKeys.contains(fileDismissKey);
                            final fgDefaultOpen =
                                switch (toolDetailsDisplayMode) {
                              ToolDetailsDisplayMode.smart => fg.hasFailure,
                              ToolDetailsDisplayMode.collapsed => false,
                              ToolDetailsDisplayMode.expanded => true,
                            };
                            final fgBaseOpen =
                                toolOpenMap[fileStateKey] ?? fgDefaultOpen;
                            final fgExpanded = fgSearchReveal || fgBaseOpen;
                            final totals = _fileDiffTotals(fg);
                            final entryOutputs = _entryOutputsFor(fg.entries);
                            final hasRenderableDiff =
                                _hasRenderableDiffLines(fg.diffs);
                            final fgLabel = fg.editCount > 1
                                ? '${fg.displayPath} · ${s.editCountCompact(fg.editCount)}'
                                : fg.displayPath;
                            final anchor = anchorByFileIdx[fi];

                            final fileTile = SearchHighlightFrame(
                              isMatched: fgMatched,
                              isActiveMatch: fgActive,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Semantics(
                                    button: true,
                                    expanded: fgExpanded,
                                    label: fgLabel,
                                    child: InkWell(
                                      key: Key(
                                          'turn_diff_file_${fg.normalizedPath}'),
                                      borderRadius: BorderRadius.circular(4),
                                      onTap: () {
                                        final nextOpen = !fgExpanded;
                                        if (fgSearchReveal && !nextOpen) {
                                          onDismissSearchReveal
                                              ?.call(fileDismissKey);
                                          if (fgBaseOpen) {
                                            onToggleTool(fileStateKey, false);
                                          }
                                          return;
                                        }
                                        onToggleTool(fileStateKey, nextOpen);
                                      },
                                      child: ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(minHeight: 36),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 2, vertical: 6),
                                          child: Row(
                                            children: [
                                              Icon(
                                                Icons.description_outlined,
                                                size: 14,
                                                color: fg.isRunning
                                                    ? c.running
                                                    : (fg.hasFailure
                                                        ? c.destructive
                                                        : c.foregroundSubtle),
                                              ),
                                              const SizedBox(width: 7),
                                              Expanded(
                                                child: Text(
                                                  fgLabel,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: AppType.uiBase,
                                                    fontWeight: FontWeight.w500,
                                                    color: fg.hasFailure
                                                        ? c.destructive
                                                        : c.foreground,
                                                  ),
                                                ),
                                              ),
                                              if (totals.add > 0 ||
                                                  totals.del > 0)
                                                ConstrainedBox(
                                                  constraints:
                                                      const BoxConstraints(
                                                          maxWidth: 84),
                                                  child: DiffCountLabel(
                                                      add: totals.add,
                                                      del: totals.del),
                                                ),
                                              const SizedBox(width: 2),
                                              Icon(
                                                fgExpanded
                                                    ? Icons.expand_less
                                                    : Icons.expand_more,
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
                                    duration: reduceMotion
                                        ? Duration.zero
                                        : const Duration(milliseconds: 300),
                                    curve: Curves.easeInOutCubic,
                                    alignment: Alignment.topCenter,
                                    clipBehavior: Clip.antiAlias,
                                    child: fgExpanded
                                        ? Padding(
                                            padding: const EdgeInsets.only(
                                                left: 20, top: 2, bottom: 6),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                _buildOutputsSection(
                                                    c, s, entryOutputs),
                                                if (hasRenderableDiff)
                                                  InlineDiffPreview(
                                                    diffs: fg.diffs,
                                                    strings: s,
                                                    collapsible: true,
                                                    codeHighlightEnabled:
                                                        codeHighlightEnabled,
                                                    onOpenFullDiff:
                                                        onOpenFullDiff,
                                                  )
                                                else if (entryOutputs.isEmpty)
                                                  _buildNoLineChangesNote(c, s),
                                              ],
                                            ),
                                          )
                                        : const SizedBox.shrink(),
                                  ),
                                ],
                              ),
                            );

                            if (anchor != null) {
                              return KeyedSubtree(
                                key: entryKeyResolver(
                                    anchor.entry, anchor.index),
                                child: fileTile,
                              );
                            }
                            return fileTile;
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
