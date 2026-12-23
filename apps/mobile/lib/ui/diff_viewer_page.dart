import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_turn_model.dart';
import 'inline_diff_preview.dart';

const int _kDiffViewerFileLineCap = 400;

String _normalizeDiffPath(String path) => normalizeToolFilePath(path);

/// Prepared syntax-highlighted diff bundle for one normalized file path.
typedef PreparedFileDiff = ({
  String normalizedPath,
  String latestNewText,
  int additions,
  int deletions,
  List<DiffLineView> views,
});

/// One aligned row for side-by-side (split) diff display.
@immutable
class SplitDiffRow {
  const SplitDiffRow({
    this.hunkHeader,
    this.oldLine,
    this.newLine,
  });

  final String? hunkHeader;
  final DiffLineView? oldLine;
  final DiffLineView? newLine;

  bool get isHunk => hunkHeader != null;
}

/// Converts unified diff lines into aligned side-by-side rows by pairing
/// contiguous deletion runs with contiguous addition runs cleanly.
List<SplitDiffRow> buildSplitDiffRows(List<DiffLineView> unifiedViews) {
  final rows = <SplitDiffRow>[];
  var i = 0;
  while (i < unifiedViews.length) {
    final cur = unifiedViews[i];
    if (cur.kind == DiffLineKind.hunk) {
      rows.add(SplitDiffRow(hunkHeader: cur.text));
      i += 1;
      continue;
    }
    if (cur.kind == DiffLineKind.context) {
      rows.add(SplitDiffRow(oldLine: cur, newLine: cur));
      i += 1;
      continue;
    }
    final dels = <DiffLineView>[];
    final adds = <DiffLineView>[];
    while (i < unifiedViews.length && unifiedViews[i].kind == DiffLineKind.del) {
      dels.add(unifiedViews[i]);
      i += 1;
    }
    while (i < unifiedViews.length && unifiedViews[i].kind == DiffLineKind.add) {
      adds.add(unifiedViews[i]);
      i += 1;
    }
    final count = math.max(dels.length, adds.length);
    for (var k = 0; k < count; k++) {
      rows.add(SplitDiffRow(
        oldLine: k < dels.length ? dels[k] : null,
        newLine: k < adds.length ? adds[k] : null,
      ));
    }
  }
  return rows;
}

/// Groups, deduplicates, merges sequential edits, and syntax-highlights [diffs].
List<PreparedFileDiff> prepareFileDiffs(
  List<DiffContent> diffs, {
  required bool codeHighlightEnabled,
  required Brightness brightness,
}) {
  final groupedByPath = <String, List<DiffContent>>{};
  for (final d in diffs) {
    final norm = _normalizeDiffPath(d.path);
    if (norm.isEmpty) continue;
    groupedByPath.putIfAbsent(norm, () => <DiffContent>[]).add(d);
  }

  final prepared = <PreparedFileDiff>[];
  for (final entry in groupedByPath.entries) {
    final normPath = entry.key;
    final lang = codeHighlightEnabled ? languageForFilePath(normPath) : null;
    final mergedViews = <DiffLineView>[];
    var addTotal = 0;
    var delTotal = 0;
    for (var i = 0; i < entry.value.length; i++) {
      final diff = entry.value[i];
      final unified = computeUnifiedDiff(diff.oldText, diff.newText);
      if (unified.lines.isEmpty) continue;
      if (mergedViews.isNotEmpty) {
        mergedViews.add(DiffLineView(DiffLineKind.hunk, '@@ edit #${i + 1} @@', null));
      }
      addTotal += unified.additions;
      delTotal += unified.deletions;
      mergedViews.addAll(highlightDiffLines(unified.lines, lang, brightness: brightness));
    }
    if (mergedViews.isEmpty) continue;
    prepared.add((
      normalizedPath: normPath,
      latestNewText: entry.value.last.newText,
      additions: addTotal,
      deletions: delTotal,
      views: mergedViews,
    ));
  }
  return prepared;
}

String _parentDir(String normPath) {
  final slash = normPath.lastIndexOf('/');
  if (slash < 0) return '.';
  if (slash == 0) return '/';
  return normPath.substring(0, slash);
}

String _fileName(String normPath) {
  final slash = normPath.lastIndexOf('/');
  return (slash < 0 || slash == normPath.length - 1)
      ? normPath
      : normPath.substring(slash + 1);
}

/// Full-screen Diff Viewer:
/// - `< 600dp`: compact vertical directory-grouped accordion list
/// - `>= 600dp`: two-column workbench (left directory-grouped changed-files
///   sidebar + right focused diff pane with Unified / Side-by-Side Split toggle)
class DiffViewerPage extends StatefulWidget {
  const DiffViewerPage({
    super.key,
    required this.diffs,
    required this.strings,
    this.initialPath,
    this.subtitle,
    this.codeHighlightEnabled = true,
  });

  final List<DiffContent> diffs;
  final KiteonStrings strings;
  final String? initialPath;
  final String? subtitle;
  final bool codeHighlightEnabled;

  @override
  State<DiffViewerPage> createState() => _DiffViewerPageState();
}

class _DiffViewerPageState extends State<DiffViewerPage> {
  final Set<String> _openPaths = {};
  final Set<String> _expandedLargePaths = {};
  String? _selectedWidePath;
  bool? _manualSplitMode;
  Brightness? _cachedBrightness;
  List<PreparedFileDiff> _prepared = const [];
  Map<String, List<PreparedFileDiff>> _byDir = const {};
  Map<String, List<SplitDiffRow>> _splitCache = const {};
  int _fileCount = 0;

  @override
  void initState() {
    super.initState();
    if (widget.initialPath != null && widget.initialPath!.trim().isNotEmpty) {
      final norm = _normalizeDiffPath(widget.initialPath!);
      _openPaths.add(norm);
      _selectedWidePath = norm;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_cachedBrightness != brightness) {
      _recompute(brightness);
    }
  }

  @override
  void didUpdateWidget(covariant DiffViewerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialPath != widget.initialPath &&
        widget.initialPath != null &&
        widget.initialPath!.trim().isNotEmpty) {
      final norm = _normalizeDiffPath(widget.initialPath!);
      _openPaths.add(norm);
      _selectedWidePath = norm;
    }
    if (!diffsStructurallyEqual(oldWidget.diffs, widget.diffs) ||
        oldWidget.codeHighlightEnabled != widget.codeHighlightEnabled) {
      _recompute(_cachedBrightness ?? Theme.of(context).brightness);
    }
  }

  void _recompute(Brightness brightness) {
    _cachedBrightness = brightness;
    final prepared = prepareFileDiffs(
      widget.diffs,
      codeHighlightEnabled: widget.codeHighlightEnabled,
      brightness: brightness,
    );

    final validPaths = prepared.map((p) => p.normalizedPath).toSet();
    _openPaths.retainWhere(validPaths.contains);
    _expandedLargePaths.retainWhere(validPaths.contains);

    if (prepared.length == 1 && _openPaths.isEmpty) {
      _openPaths.add(prepared.first.normalizedPath);
    }
    if (_selectedWidePath == null || !validPaths.contains(_selectedWidePath)) {
      _selectedWidePath = prepared.isNotEmpty ? prepared.first.normalizedPath : null;
    }

    final dirMap = <String, List<PreparedFileDiff>>{};
    for (final item in prepared) {
      dirMap.putIfAbsent(_parentDir(item.normalizedPath), () => []).add(item);
    }
    _prepared = prepared;
    _byDir = dirMap;
    _splitCache = {};
    _fileCount = prepared.length;
  }

  List<SplitDiffRow> _splitRowsFor(PreparedFileDiff item) {
    return _splitCache.putIfAbsent(
      item.normalizedPath,
      () => buildSplitDiffRows(item.views),
    );
  }

  void _copyContent(BuildContext context, String text) {
    unawaited(Clipboard.setData(ClipboardData(text: text)).catchError((Object _) {}));
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(widget.strings.contentCopied),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  List<Widget Function(BuildContext)> _buildNarrowVirtualizedRows(
    KiteonStrings s,
    AppColors c,
  ) {
    final rows = <Widget Function(BuildContext)>[];
    for (final entry in _byDir.entries) {
      final dir = entry.key;
      final files = entry.value;
      final dirAdd = files.fold<int>(0, (sum, e) => sum + e.additions);
      final dirDel = files.fold<int>(0, (sum, e) => sum + e.deletions);
      rows.add((_) => _DirHeader(dir: dir, additions: dirAdd, deletions: dirDel));

      for (final item in files) {
        final isOpen = _openPaths.contains(item.normalizedPath);
        final isLargeTruncated = item.views.length > _kDiffViewerFileLineCap &&
            !_expandedLargePaths.contains(item.normalizedPath);
        final visibleCount = isOpen
            ? (isLargeTruncated ? _kDiffViewerFileLineCap : item.views.length)
            : 0;

        rows.add((ctx) => _buildFileHeaderRow(ctx, item, isOpen: isOpen, s: s, c: c));

        if (isOpen) {
          for (var i = 0; i < visibleCount; i++) {
            final lineView = item.views[i];
            final isLastLine = i == visibleCount - 1 && !isLargeTruncated;
            rows.add(
              (_) => Container(
                margin: EdgeInsets.only(bottom: isLastLine ? 8 : 0),
                padding: EdgeInsets.fromLTRB(8, i == 0 ? 6 : 0, 8, isLastLine ? 8 : 0),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border(
                    left: BorderSide(color: c.borderFaint),
                    right: BorderSide(color: c.borderFaint),
                    bottom: isLastLine ? BorderSide(color: c.borderFaint) : BorderSide.none,
                  ),
                  borderRadius: isLastLine
                      ? const BorderRadius.vertical(bottom: Radius.circular(AppRadius.sm))
                      : null,
                ),
                child: DiffLineRow(view: lineView),
              ),
            );
          }
          if (isLargeTruncated) {
            rows.add(
              (_) => Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border(
                    left: BorderSide(color: c.borderFaint),
                    right: BorderSide(color: c.borderFaint),
                    bottom: BorderSide(color: c.borderFaint),
                  ),
                  borderRadius:
                      const BorderRadius.vertical(bottom: Radius.circular(AppRadius.sm)),
                ),
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => setState(() => _expandedLargePaths.add(item.normalizedPath)),
                  icon: const Icon(Icons.unfold_more, size: 15),
                  label: Text(s.showAllDiffLines(item.views.length)),
                ),
              ),
            );
          }
        }
      }
    }
    return rows;
  }

  Widget _buildWideWorkbench(
    BuildContext context,
    KiteonStrings s,
    AppColors c,
    double totalWidth,
  ) {
    final selected = _prepared
            .where((p) => p.normalizedPath == _selectedWidePath)
            .firstOrNull ??
        _prepared.first;
    final sidebarWidth = (totalWidth * 0.30).clamp(210.0, 290.0);
    final rightWidth = math.max(320.0, totalWidth - sidebarWidth - 1.0);
    final useSplit = _manualSplitMode ?? (rightWidth >= 500.0);

    final splitRows = useSplit ? _splitRowsFor(selected) : const <SplitDiffRow>[];
    final totalRows = useSplit ? splitRows.length : selected.views.length;
    final isLargeTruncated = totalRows > _kDiffViewerFileLineCap &&
        !_expandedLargePaths.contains(selected.normalizedPath);
    final visibleRows = isLargeTruncated
        ? math.min(_kDiffViewerFileLineCap, totalRows)
        : totalRows;

    return Row(
      key: const Key('wide_diff_workbench'),
      children: [
        SizedBox(
          width: sidebarWidth,
          child: ColoredBox(
            color: c.sidebar,
            child: ListView(
              key: const Key('wide_diff_file_sidebar'),
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 18),
              children: [
                for (final entry in _byDir.entries) ...[
                  _DirHeader(
                    dir: entry.key,
                    additions: entry.value.fold<int>(0, (sum, e) => sum + e.additions),
                    deletions: entry.value.fold<int>(0, (sum, e) => sum + e.deletions),
                  ),
                  for (final item in entry.value)
                    KeyedSubtree(
                      key: Key('diff_file_header_${item.normalizedPath}'),
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Material(
                          color: item.normalizedPath == selected.normalizedPath
                              ? c.selected
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          child: InkWell(
                            key: Key('diff_sidebar_file_${item.normalizedPath}'),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            onTap: () => setState(
                                () => _selectedWidePath = item.normalizedPath),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                borderRadius:
                                    BorderRadius.circular(AppRadius.sm),
                                border: Border.all(
                                  color: item.normalizedPath ==
                                          selected.normalizedPath
                                      ? c.brandAccent
                                          .withValues(alpha: AppAlpha.mid)
                                      : Colors.transparent,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _fileName(item.normalizedPath),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontFamily: 'monospace',
                                        fontWeight: item.normalizedPath ==
                                                selected.normalizedPath
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: c.foreground,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '+${item.additions}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontFamily: 'monospace',
                                      color: c.diffAdded,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '-${item.deletions}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontFamily: 'monospace',
                                      color: c.diffRemoved,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        VerticalDivider(width: 1, thickness: 1, color: c.border),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: c.card,
                  border: Border(bottom: BorderSide(color: c.borderFaint)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            selected.normalizedPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: AppType.uiCaption,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text.rich(
                            TextSpan(
                              style: const TextStyle(
                                fontSize: AppType.uiXs,
                                fontFamily: 'monospace',
                                fontWeight: FontWeight.w600,
                              ),
                              children: [
                                TextSpan(
                                  text: '+${selected.additions}',
                                  style: TextStyle(color: c.diffAdded),
                                ),
                                const TextSpan(text: '  '),
                                TextSpan(
                                  text: '-${selected.deletions}',
                                  style: TextStyle(color: c.diffRemoved),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    SegmentedButton<bool>(
                      key: const Key('diff_view_mode_segment'),
                      showSelectedIcon: false,
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        selectedBackgroundColor:
                            c.brandAccent.withValues(alpha: AppAlpha.faint),
                        selectedForegroundColor: c.brandAccentBright,
                      ),
                      segments: [
                        ButtonSegment<bool>(
                          value: false,
                          label: KeyedSubtree(
                            key: const Key('diff_mode_unified_btn'),
                            child: Text(s.diffViewUnified,
                                style: const TextStyle(fontSize: AppType.uiXs)),
                          ),
                        ),
                        ButtonSegment<bool>(
                          value: true,
                          label: KeyedSubtree(
                            key: const Key('diff_mode_split_btn'),
                            child: Text(s.diffViewSplit,
                                style: const TextStyle(fontSize: AppType.uiXs)),
                          ),
                        ),
                      ],
                      selected: {useSplit},
                      onSelectionChanged: (sel) {
                        if (sel.isNotEmpty) {
                          setState(() => _manualSplitMode = sel.first);
                        }
                      },
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: s.copyNewContent,
                      icon: Icon(Icons.copy_outlined,
                          size: 17, color: c.foregroundSubtle),
                      onPressed: () =>
                          _copyContent(context, selected.latestNewText),
                    ),
                  ],
                ),
              ),
              if (useSplit)
                Container(
                  color: c.surface,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          s.diffOldSideLabel,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          s.diffNewSideLabel,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  key: ValueKey(
                      'wide_diff_content_${selected.normalizedPath}_${useSplit ? 'split' : 'unified'}'),
                  padding: const EdgeInsets.all(10),
                  itemCount: visibleRows + (isLargeTruncated ? 1 : 0),
                  itemBuilder: (ctx, idx) {
                    if (isLargeTruncated && idx == visibleRows) {
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () => setState(() =>
                              _expandedLargePaths.add(selected.normalizedPath)),
                          icon: const Icon(Icons.unfold_more, size: 15),
                          label: Text(s.showAllDiffLines(totalRows)),
                        ),
                      );
                    }
                    if (!useSplit) {
                      return DiffLineRow(view: selected.views[idx]);
                    }
                    return _SplitDiffRowWidget(row: splitRows[idx]);
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final width = MediaQuery.sizeOf(context).width;
    final wide = isWideLayout(width);

    final singlePrepared = _fileCount == 1 ? _prepared.first : null;
    final hasExplicitInitialPath =
        widget.initialPath != null && widget.initialPath!.trim().isNotEmpty;
    final showSingleFileHeader =
        !wide && singlePrepared != null && hasExplicitInitialPath;
    final singleDir =
        showSingleFileHeader ? _parentDir(singlePrepared.normalizedPath) : null;
    final trimmedSubtitle = widget.subtitle?.trim() ?? '';
    final appBarTitle = showSingleFileHeader
        ? _fileName(singlePrepared.normalizedPath)
        : '${s.fullDiffTitle} ($_fileCount)';
    final appBarSubtitle = showSingleFileHeader
        ? (singleDir != null && singleDir != '.'
            ? singleDir
            : (trimmedSubtitle.isNotEmpty ? trimmedSubtitle : null))
        : (trimmedSubtitle.isNotEmpty ? trimmedSubtitle : null);

    return Scaffold(
      appBar: AppBar(
        title: appBarSubtitle != null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    appBarTitle,
                    key: const Key('diff_viewer_appbar_title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    appBarSubtitle,
                    key: const Key('diff_viewer_appbar_subtitle'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontFamily: showSingleFileHeader &&
                              singleDir != null &&
                              singleDir != '.'
                          ? 'monospace'
                          : null,
                      color: c.foregroundSubtle,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              )
            : Text(
                appBarTitle,
                key: const Key('diff_viewer_appbar_title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
        bottom: const PreferredSize(
            preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
      ),
      body: _fileCount == 0
          ? Center(
              child: Text(
                s.noFileDiffs,
                style:
                    TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiBase),
              ),
            )
          : wide
              ? _buildWideWorkbench(context, s, c, width)
              : Builder(
                  builder: (context) {
                    final rows = _buildNarrowVirtualizedRows(s, c);
                    return ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: rows.length,
                      itemBuilder: (context, idx) => rows[idx](context),
                    );
                  },
                ),
    );
  }

  Widget _buildFileHeaderRow(
    BuildContext context,
    PreparedFileDiff item, {
    required bool isOpen,
    required KiteonStrings s,
    required AppColors c,
  }) {
    final radius = isOpen
        ? const BorderRadius.vertical(top: Radius.circular(AppRadius.sm))
        : BorderRadius.circular(AppRadius.sm);
    return Container(
      margin: EdgeInsets.only(bottom: isOpen ? 0 : 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: radius,
        border: Border.all(color: c.borderFaint),
      ),
      child: Semantics(
        button: true,
        expanded: isOpen,
        label: '${item.normalizedPath} +${item.additions} -${item.deletions}',
        child: InkWell(
          key: Key('diff_file_header_${item.normalizedPath}'),
          borderRadius: radius,
          onTap: () {
            setState(() {
              if (isOpen) {
                _openPaths.remove(item.normalizedPath);
              } else {
                _openPaths.add(item.normalizedPath);
              }
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(
                  isOpen ? Icons.expand_more : Icons.chevron_right,
                  size: 17,
                  color: c.foregroundSubtle,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _fileName(item.normalizedPath),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: AppType.uiCaption,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '+${item.additions}',
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontFamily: 'monospace',
                    color: c.diffAdded,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '-${item.deletions}',
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontFamily: 'monospace',
                    color: c.diffRemoved,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                IconButton(
                  style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  padding: EdgeInsets.zero,
                  tooltip: s.copyNewContent,
                  icon: Icon(Icons.copy_outlined,
                      size: 15, color: c.foregroundSubtle),
                  onPressed: () => _copyContent(context, item.latestNewText),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact embedded Diff inspector body used inside the docked Right Companion
/// Inspector pane beside an active Conversation.
class CompactDiffInspectorView extends StatefulWidget {
  const CompactDiffInspectorView({
    super.key,
    required this.diffs,
    required this.strings,
    this.initialPath,
    this.codeHighlightEnabled = true,
    this.hideSingleFilePathHeader = false,
    this.onSelectedPathChanged,
  });

  final List<DiffContent> diffs;
  final KiteonStrings strings;
  final String? initialPath;
  final bool codeHighlightEnabled;
  final bool hideSingleFilePathHeader;
  final ValueChanged<String?>? onSelectedPathChanged;

  @override
  State<CompactDiffInspectorView> createState() =>
      _CompactDiffInspectorViewState();
}

class _CompactDiffInspectorViewState extends State<CompactDiffInspectorView> {
  Brightness? _cachedBrightness;
  List<PreparedFileDiff> _prepared = const [];
  String? _selectedPath;
  final Set<String> _expandedLargePaths = {};

  @override
  void initState() {
    super.initState();
    if (widget.initialPath != null && widget.initialPath!.trim().isNotEmpty) {
      _selectedPath = _normalizeDiffPath(widget.initialPath!);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_cachedBrightness != brightness) {
      _recompute(brightness);
    }
  }

  @override
  void didUpdateWidget(covariant CompactDiffInspectorView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialPath != widget.initialPath &&
        widget.initialPath != null &&
        widget.initialPath!.trim().isNotEmpty) {
      _selectedPath = _normalizeDiffPath(widget.initialPath!);
    }
    if (!diffsStructurallyEqual(oldWidget.diffs, widget.diffs) ||
        oldWidget.codeHighlightEnabled != widget.codeHighlightEnabled) {
      _recompute(_cachedBrightness ?? Theme.of(context).brightness);
    }
  }

  void _recompute(Brightness brightness) {
    _cachedBrightness = brightness;
    final prepared = prepareFileDiffs(
      widget.diffs,
      codeHighlightEnabled: widget.codeHighlightEnabled,
      brightness: brightness,
    );
    final valid = prepared.map((e) => e.normalizedPath).toSet();
    _expandedLargePaths.retainWhere(valid.contains);
    if (_selectedPath == null || !valid.contains(_selectedPath)) {
      _selectedPath = prepared.isNotEmpty ? prepared.first.normalizedPath : null;
    }
    _prepared = prepared;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    if (_prepared.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            s.noFileDiffs,
            textAlign: TextAlign.center,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
          ),
        ),
      );
    }

    final active = _prepared
            .where((p) => p.normalizedPath == _selectedPath)
            .firstOrNull ??
        _prepared.first;
    final isLargeTruncated = active.views.length > _kDiffViewerFileLineCap &&
        !_expandedLargePaths.contains(active.normalizedPath);
    final visibleLines = isLargeTruncated
        ? _kDiffViewerFileLineCap
        : active.views.length;
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final stripHeight = math.max(34.0, 14.0 + 18.0 * textScale);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_prepared.length > 1)
          Container(
            height: stripHeight + 10,
            decoration: BoxDecoration(
              color: c.surface,
              border: Border(bottom: BorderSide(color: c.borderFaint)),
            ),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              itemCount: _prepared.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (context, idx) {
                final item = _prepared[idx];
                final isSelected = item.normalizedPath == active.normalizedPath;
                return Material(
                  color: isSelected ? c.card : Colors.transparent,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: InkWell(
                    key: Key('inspector_diff_file_${item.normalizedPath}'),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    onTap: () {
                      setState(() => _selectedPath = item.normalizedPath);
                      widget.onSelectedPathChanged?.call(item.normalizedPath);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(
                          color: isSelected ? c.brandAccent : c.borderFaint,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _fileName(item.normalizedPath),
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontFamily: 'monospace',
                              fontWeight: isSelected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: c.foreground,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '+${item.additions}',
                            style: TextStyle(
                              fontSize: 10,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              color: c.diffAdded,
                            ),
                          ),
                          const SizedBox(width: 3),
                          Text(
                            '-${item.deletions}',
                            style: TextStyle(
                              fontSize: 10,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              color: c.diffRemoved,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: c.card,
            border: Border(bottom: BorderSide(color: c.borderFaint)),
          ),
          child: Row(
            children: [
              if (widget.hideSingleFilePathHeader && _prepared.length == 1)
                const Spacer()
              else
                Expanded(
                  child: Text(
                    active.normalizedPath,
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
                '+${active.additions}',
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: c.diffAdded,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '-${active.deletions}',
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: c.diffRemoved,
                  fontWeight: FontWeight.w600,
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                tooltip: s.copyNewContent,
                icon: Icon(Icons.copy_outlined,
                    size: 15, color: c.foregroundSubtle),
                onPressed: () {
                  unawaited(
                    Clipboard.setData(ClipboardData(text: active.latestNewText))
                        .catchError((Object _) {}),
                  );
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    SnackBar(
                      content: Text(s.contentCopied),
                      duration: const Duration(seconds: 2),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            key: ValueKey('inspector_diff_lines_${active.normalizedPath}'),
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
            itemCount: visibleLines + (isLargeTruncated ? 1 : 0),
            itemBuilder: (context, idx) {
              if (isLargeTruncated && idx == visibleLines) {
                return Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => setState(
                        () => _expandedLargePaths.add(active.normalizedPath)),
                    icon: const Icon(Icons.unfold_more, size: 15),
                    label: Text(s.showAllDiffLines(active.views.length)),
                  ),
                );
              }
              return DiffLineRow(view: active.views[idx]);
            },
          ),
        ),
      ],
    );
  }
}

class _SplitDiffRowWidget extends StatelessWidget {
  const _SplitDiffRowWidget({required this.row});

  final SplitDiffRow row;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (row.isHunk) {
      return Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          row.hunkHeader!,
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontFamily: 'monospace',
            color: c.foregroundSubtlest,
          ),
        ),
      );
    }

    Widget buildCell(DiffLineView? line) {
      if (line == null) {
        return Container(
          // Use calibrated semantic surface tint directly (do not override its
          // low alpha on translucent light-mode c.surface, which would render
          // as a heavy dark-grey slab).
          color: c.surface,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          child: const Text(
            ' ',
            style: TextStyle(
                fontSize: AppType.uiXs, fontFamily: 'monospace', height: 1.4),
          ),
        );
      }
      return DiffLineRow(view: line);
    }

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: buildCell(row.oldLine)),
          VerticalDivider(width: 9, thickness: 1, color: c.borderFaint),
          Expanded(child: buildCell(row.newLine)),
        ],
      ),
    );
  }
}

class _DirHeader extends StatelessWidget {
  const _DirHeader({
    required this.dir,
    required this.additions,
    required this.deletions,
  });

  final String dir;
  final int additions;
  final int deletions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 14, color: c.foregroundSubtlest),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              dir,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtlest,
                  fontFamily: 'monospace'),
            ),
          ),
          Text.rich(
            TextSpan(
              style: const TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
              ),
              children: [
                TextSpan(
                  text: '+$additions',
                  style: TextStyle(color: c.diffAdded),
                ),
                const TextSpan(text: ' '),
                TextSpan(
                  text: '-$deletions',
                  style: TextStyle(color: c.diffRemoved),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
