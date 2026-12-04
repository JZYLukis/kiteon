import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_turn_model.dart';

/// Default visible line cap for inline diff previews before displaying a
/// "Show all N lines" toggle (A2 restrained expansion semantics).
const int kInlineDiffCollapseLines = 24;

const int _kMaxCachedDiffEntries = 128;
const int _kMaxCachedDiffChars = 512 * 1024;
final Map<int, ({String? oldText, String newText, int chars, UnifiedDiffResult result})>
    _unifiedDiffLruCache = {};
int _unifiedDiffCacheChars = 0;

/// Cached wrapper around [computeUnifiedDiff] avoiding redundant LCS work
/// between summary badges, multi-file patch totals, and [InlineDiffPreview].
UnifiedDiffResult computeUnifiedDiffCached(String? oldText, String newText) {
  final totalChars = (oldText?.length ?? 0) + newText.length;
  if (totalChars > 131072) {
    return computeUnifiedDiff(oldText, newText);
  }
  final key = Object.hash(oldText, newText);
  final hit = _unifiedDiffLruCache[key];
  if (hit != null && hit.oldText == oldText && hit.newText == newText) {
    _unifiedDiffLruCache.remove(key);
    _unifiedDiffLruCache[key] = hit;
    return hit.result;
  }
  final computed = computeUnifiedDiff(oldText, newText);
  if (hit != null) {
    _unifiedDiffCacheChars -= hit.chars;
    _unifiedDiffLruCache.remove(key);
  }
  while (_unifiedDiffLruCache.isNotEmpty &&
      (_unifiedDiffLruCache.length >= _kMaxCachedDiffEntries ||
          _unifiedDiffCacheChars + totalChars > _kMaxCachedDiffChars)) {
    final oldestKey = _unifiedDiffLruCache.keys.first;
    final evicted = _unifiedDiffLruCache.remove(oldestKey);
    if (evicted != null) {
      _unifiedDiffCacheChars -= evicted.chars;
    }
  }
  _unifiedDiffLruCache[key] = (
    oldText: oldText,
    newText: newText,
    chars: totalChars,
    result: computed,
  );
  _unifiedDiffCacheChars += totalChars;
  return computed;
}

typedef _RawDiffGroup = ({
  String path,
  String? language,
  int additions,
  int deletions,
  List<List<String>> chunks,
});

typedef _PreparedDiffBlock = ({
  String path,
  int additions,
  int deletions,
  List<DiffLineView> views,
});

/// Structural equality check for [DiffContent] lists so streaming rebuilds
/// never re-run LCS diffing or syntax tokenization when diffs are unchanged.
bool diffsStructurallyEqual(List<DiffContent> a, List<DiffContent> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final da = a[i];
    final db = b[i];
    if (da.path != db.path ||
        da.oldText != db.oldText ||
        da.newText != db.newText) {
      return false;
    }
  }
  return true;
}

/// Syntax-highlighted inline diff preview for one or more [DiffContent] entries.
///
/// Caches unified diff computation and syntax-highlighted lines across rebuilds
/// so scrolling or toggling expansion never re-runs LCS or tokenization.
class InlineDiffPreview extends StatefulWidget {
  const InlineDiffPreview({
    super.key,
    required this.diffs,
    required this.strings,
    this.collapsible = true,
    this.codeHighlightEnabled = true,
    this.maxHeight = 220,
    this.onOpenFullDiff,
  });

  final List<DiffContent> diffs;
  final KiteonStrings strings;
  final bool collapsible;
  final bool codeHighlightEnabled;
  final double maxHeight;
  final void Function(String filePath)? onOpenFullDiff;

  @override
  State<InlineDiffPreview> createState() => _InlineDiffPreviewState();
}

class _InlineDiffPreviewState extends State<InlineDiffPreview> {
  bool _expanded = false;
  Brightness? _cachedBrightness;
  List<_RawDiffGroup> _rawGroups = const [];
  List<_PreparedDiffBlock> _blocks = const [];
  List<Object> _flatRows = const [];
  int _totalLines = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_cachedBrightness != brightness) {
      if (_rawGroups.isEmpty && widget.diffs.isNotEmpty) {
        _recomputeDiffs(brightness);
      } else {
        _rebuildHighlightedViews(brightness);
      }
    }
  }

  @override
  void didUpdateWidget(covariant InlineDiffPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    final diffsChanged = !diffsStructurallyEqual(oldWidget.diffs, widget.diffs);
    if (diffsChanged) {
      _recomputeDiffs(_cachedBrightness ?? Theme.of(context).brightness);
    } else if (oldWidget.codeHighlightEnabled != widget.codeHighlightEnabled ||
        oldWidget.collapsible != widget.collapsible) {
      _rebuildHighlightedViews(_cachedBrightness ?? Theme.of(context).brightness);
    }
  }

  void _recomputeDiffs(Brightness brightness) {
    final grouped = <String, ({String displayPath, List<DiffContent> diffs})>{};
    for (final diff in widget.diffs) {
      final norm = normalizeToolFilePath(diff.path);
      final key = norm.isNotEmpty ? norm : diff.path.trim();
      final existing = grouped[key];
      if (existing == null) {
        grouped[key] = (
          displayPath: norm.isNotEmpty ? norm : key,
          diffs: <DiffContent>[diff],
        );
      } else {
        existing.diffs.add(diff);
      }
    }

    final rawGroups = <_RawDiffGroup>[];
    var total = 0;
    for (final entry in grouped.values) {
      final chunks = <List<String>>[];
      var addTotal = 0;
      var delTotal = 0;
      for (final diff in entry.diffs) {
        final unified = computeUnifiedDiffCached(diff.oldText, diff.newText);
        if (unified.lines.isEmpty) continue;
        if (chunks.isNotEmpty) {
          total += 1;
        }
        addTotal += unified.additions;
        delTotal += unified.deletions;
        chunks.add(unified.lines);
        total += unified.lines.length;
      }
      if (chunks.isNotEmpty) {
        rawGroups.add((
          path: entry.displayPath,
          language: languageForFilePath(entry.displayPath),
          additions: addTotal,
          deletions: delTotal,
          chunks: chunks,
        ));
      }
    }
    _rawGroups = rawGroups;
    _totalLines = total;
    _rebuildHighlightedViews(brightness);
  }

  void _rebuildHighlightedViews(Brightness brightness) {
    _cachedBrightness = brightness;
    final collapsed = widget.collapsible && !_expanded && _totalLines > kInlineDiffCollapseLines;
    var budget = collapsed ? kInlineDiffCollapseLines : _totalLines;
    final next = <_PreparedDiffBlock>[];

    for (final group in _rawGroups) {
      if (collapsed && budget <= 0) break;
      final lang = widget.codeHighlightEnabled ? group.language : null;
      final mergedViews = <DiffLineView>[];
      for (var i = 0; i < group.chunks.length; i++) {
        if (collapsed && budget <= 0) break;
        if (mergedViews.isNotEmpty) {
          mergedViews.add(DiffLineView(DiffLineKind.hunk, '@@ edit #${i + 1} @@', null));
          budget--;
          if (collapsed && budget <= 0) break;
        }
        final rawLines = group.chunks[i];
        final slice = collapsed && rawLines.length > budget
            ? rawLines.sublist(0, budget)
            : rawLines;
        final views = highlightDiffLines(slice, lang, brightness: brightness);
        mergedViews.addAll(views);
        budget -= slice.length;
      }
      if (mergedViews.isNotEmpty) {
        next.add((
          path: group.path,
          additions: group.additions,
          deletions: group.deletions,
          views: mergedViews,
        ));
      }
    }
    _blocks = next;
    final flat = <Object>[];
    var emitted = 0;
    for (final block in next) {
      if (collapsed && emitted >= kInlineDiffCollapseLines) break;
      flat.add(block);
      for (final v in block.views) {
        if (collapsed && emitted >= kInlineDiffCollapseLines) break;
        flat.add(v);
        emitted++;
      }
    }
    _flatRows = flat;
  }

  @override
  Widget build(BuildContext context) {
    if (_blocks.isEmpty) return const SizedBox.shrink();
    final c = context.colors;

    final shouldCollapse = widget.collapsible && !_expanded && _totalLines > kInlineDiffCollapseLines;
    final flatRows = _flatRows;

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: c.borderFaint),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.maxHeight),
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.all(8),
                itemCount: flatRows.length,
                itemBuilder: (context, idx) {
                  final row = flatRows[idx];
                  if (row is DiffLineView) {
                    return DiffLineRow(view: row);
                  }
                  final block = row as _PreparedDiffBlock;
                  final textScale = MediaQuery.textScalerOf(context).scale(1.0);
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final maxW = constraints.maxWidth.isFinite
                            ? constraints.maxWidth
                            : 320.0;
                        final stackMeta =
                            maxW < 260.0 || (maxW < 340.0 && textScale >= 1.5);
                        final pathWidget = Text(
                          block.path,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                            color: c.foregroundSubtle,
                          ),
                        );
                        final statsWidget = Text.rich(
                          TextSpan(
                            style: const TextStyle(
                              fontSize: AppType.uiXs,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                            ),
                            children: [
                              TextSpan(
                                text: '+${block.additions}',
                                style: TextStyle(color: c.diffAdded),
                              ),
                              const TextSpan(text: ' '),
                              TextSpan(
                                text: '-${block.deletions}',
                                style: TextStyle(color: c.diffRemoved),
                              ),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        );
                        final fullDiffWidget = widget.onOpenFullDiff != null
                            ? InkWell(
                                key: Key('open_full_diff_${block.path}'),
                                borderRadius:
                                    BorderRadius.circular(AppRadius.sm),
                                onTap: () =>
                                    widget.onOpenFullDiff!(block.path),
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(minHeight: 36),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 8),
                                    child: Text(
                                      widget.strings.openFullDiff,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.brandAccentBright,
                                      ),
                                    ),
                                  ),
                                ),
                              )
                            : null;
                        if (stackMeta) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              pathWidget,
                              Wrap(
                                spacing: 6,
                                runSpacing: 2,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  statsWidget,
                                  if (fullDiffWidget != null) fullDiffWidget,
                                ],
                              ),
                            ],
                          );
                        }
                        return Row(
                          children: [
                            Expanded(child: pathWidget),
                            const SizedBox(width: 6),
                            Flexible(flex: 0, child: statsWidget),
                            if (fullDiffWidget != null) ...[
                              const SizedBox(width: 4),
                              Flexible(flex: 0, child: fullDiffWidget),
                            ],
                          ],
                        );
                      },
                    ),
                  );
                },
              ),
            ),
            if (shouldCollapse) ...[
              const Divider(height: 1),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('inline_diff_expand_all'),
                  onPressed: () => setState(() {
                    _expanded = true;
                    _rebuildHighlightedViews(
                      _cachedBrightness ?? Theme.of(context).brightness,
                    );
                  }),
                  icon: const Icon(Icons.unfold_more, size: 15),
                  label: Text(
                    widget.strings.showAllDiffLines(_totalLines),
                    style: const TextStyle(fontSize: AppType.uiSm),
                  ),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 36),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shared single-line renderer used by both [InlineDiffPreview] and full-screen
/// [DiffViewerPage] so visual styling stays 100% unified.
class DiffLineRow extends StatelessWidget {
  const DiffLineRow({super.key, required this.view});

  final DiffLineView view;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (view.kind == DiffLineKind.hunk) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Text(
          view.text,
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontFamily: 'monospace',
            height: 1.4,
            color: c.foregroundSubtlest,
          ),
        ),
      );
    }

    final diffColor = switch (view.kind) {
      DiffLineKind.add => c.diffAdded,
      DiffLineKind.del => c.diffRemoved,
      _ => null,
    };
    const baseStyle = TextStyle(fontSize: AppType.uiXs, fontFamily: 'monospace', height: 1.4);

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: diffColor?.withValues(alpha: AppAlpha.faint),
        border: diffColor == null ? null : Border(left: BorderSide(width: 3, color: diffColor)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: view.spans != null
          ? Text.rich(TextSpan(children: view.spans, style: baseStyle))
          : Text(
              view.text,
              style: baseStyle.copyWith(color: diffColor ?? c.foregroundSubtle),
            ),
    );
  }
}
