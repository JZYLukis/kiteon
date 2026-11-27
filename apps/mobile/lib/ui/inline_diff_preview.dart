import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

/// Default visible line cap for inline diff previews before displaying a
/// "Show all N lines" toggle (A2 restrained expansion semantics).
const int kInlineDiffCollapseLines = 24;

typedef _PreparedDiffBlock = ({DiffContent diff, UnifiedDiffResult unified, List<DiffLineView> views});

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
  List<_PreparedDiffBlock> _blocks = const [];
  int _totalLines = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_cachedBrightness != brightness) {
      _recompute(brightness);
    }
  }

  @override
  void didUpdateWidget(covariant InlineDiffPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.diffs, widget.diffs) ||
        oldWidget.codeHighlightEnabled != widget.codeHighlightEnabled) {
      _recompute(_cachedBrightness ?? Theme.of(context).brightness);
    }
  }

  void _recompute(Brightness brightness) {
    _cachedBrightness = brightness;
    final next = <_PreparedDiffBlock>[];
    var total = 0;
    for (final diff in widget.diffs) {
      final unified = computeUnifiedDiff(diff.oldText, diff.newText);
      final lang = widget.codeHighlightEnabled ? languageForFilePath(diff.path) : null;
      final views = highlightDiffLines(unified.lines, lang, brightness: brightness);
      if (views.isNotEmpty) {
        next.add((diff: diff, unified: unified, views: views));
        total += views.length;
      }
    }
    _blocks = next;
    _totalLines = total;
  }

  @override
  Widget build(BuildContext context) {
    if (_blocks.isEmpty) return const SizedBox.shrink();
    final c = context.colors;

    final shouldCollapse = widget.collapsible && !_expanded && _totalLines > kInlineDiffCollapseLines;
    final flatRows = <Object>[];
    var emitted = 0;
    for (final block in _blocks) {
      if (shouldCollapse && emitted >= kInlineDiffCollapseLines) break;
      flatRows.add(block);
      for (final v in block.views) {
        if (shouldCollapse && emitted >= kInlineDiffCollapseLines) break;
        flatRows.add(v);
        emitted++;
      }
    }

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
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            block.diff.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              color: c.foregroundSubtle,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '+${block.unified.additions}/-${block.unified.deletions}',
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontFamily: 'monospace',
                            color: c.foregroundSubtlest,
                          ),
                        ),
                        if (widget.onOpenFullDiff != null) ...[
                          const SizedBox(width: 4),
                          InkWell(
                            key: Key('open_full_diff_${block.diff.path}'),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            onTap: () => widget.onOpenFullDiff!(block.diff.path),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 36),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                                child: Text(
                                  widget.strings.openFullDiff,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: c.brandAccentBright,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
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
                  onPressed: () => setState(() => _expanded = true),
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
