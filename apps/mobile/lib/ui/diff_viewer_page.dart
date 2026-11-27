import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import 'inline_diff_preview.dart';

const int _kDiffViewerFileLineCap = 400;

String _normalizeDiffPath(String path) => path.trim().replaceAll('\\', '/');

typedef _PreparedFileDiff = ({
  String normalizedPath,
  String latestNewText,
  int additions,
  int deletions,
  List<DiffLineView> views,
});

/// Full-screen directory-grouped Diff Viewer.
///
/// Normalizes Windows/POSIX separators for deduplication and `initialPath`
/// pre-expansion, merges sequential edits to the same file without dropping
/// earlier hunks, caches diff computation across expand/collapse toggles, and
/// caps huge files with a one-tap reveal toggle.
class DiffViewerPage extends StatefulWidget {
  const DiffViewerPage({
    super.key,
    required this.diffs,
    required this.strings,
    this.initialPath,
    this.codeHighlightEnabled = true,
  });

  final List<DiffContent> diffs;
  final KiteonStrings strings;
  final String? initialPath;
  final bool codeHighlightEnabled;

  @override
  State<DiffViewerPage> createState() => _DiffViewerPageState();
}

class _DiffViewerPageState extends State<DiffViewerPage> {
  final Set<String> _openPaths = {};
  final Set<String> _expandedLargePaths = {};
  Brightness? _cachedBrightness;
  Map<String, List<_PreparedFileDiff>> _byDir = const {};
  int _fileCount = 0;

  @override
  void initState() {
    super.initState();
    if (widget.initialPath != null && widget.initialPath!.trim().isNotEmpty) {
      _openPaths.add(_normalizeDiffPath(widget.initialPath!));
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
      _openPaths.add(_normalizeDiffPath(widget.initialPath!));
    }
    if (!identical(oldWidget.diffs, widget.diffs) ||
        oldWidget.codeHighlightEnabled != widget.codeHighlightEnabled) {
      _recompute(_cachedBrightness ?? Theme.of(context).brightness);
    }
  }

  String _parentDir(String normPath) {
    final slash = normPath.lastIndexOf('/');
    if (slash < 0) return '.';
    if (slash == 0) return '/';
    return normPath.substring(0, slash);
  }

  String _fileName(String normPath) {
    final slash = normPath.lastIndexOf('/');
    return (slash < 0 || slash == normPath.length - 1) ? normPath : normPath.substring(slash + 1);
  }

  void _recompute(Brightness brightness) {
    _cachedBrightness = brightness;
    final groupedByPath = <String, List<DiffContent>>{};
    for (final d in widget.diffs) {
      final norm = _normalizeDiffPath(d.path);
      if (norm.isEmpty) continue;
      groupedByPath.putIfAbsent(norm, () => <DiffContent>[]).add(d);
    }

    final prepared = <_PreparedFileDiff>[];
    for (final entry in groupedByPath.entries) {
      final normPath = entry.key;
      final lang = widget.codeHighlightEnabled ? languageForFilePath(normPath) : null;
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

    final validPaths = prepared.map((p) => p.normalizedPath).toSet();
    _openPaths.retainWhere(validPaths.contains);
    _expandedLargePaths.retainWhere(validPaths.contains);

    if (prepared.length == 1 && _openPaths.isEmpty) {
      _openPaths.add(prepared.first.normalizedPath);
    }

    final dirMap = <String, List<_PreparedFileDiff>>{};
    for (final item in prepared) {
      dirMap.putIfAbsent(_parentDir(item.normalizedPath), () => []).add(item);
    }
    _byDir = dirMap;
    _fileCount = prepared.length;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;

    return Scaffold(
      appBar: AppBar(
        title: Text('${s.fullDiffTitle} ($_fileCount)'),
        bottom: const PreferredSize(preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
      ),
      body: _fileCount == 0
          ? Center(
              child: Text(s.noFileDiffs, style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiBase)),
            )
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                for (final entry in _byDir.entries) ...[
                  _DirHeader(
                    dir: entry.key,
                    additions: entry.value.fold<int>(0, (sum, e) => sum + e.additions),
                    deletions: entry.value.fold<int>(0, (sum, e) => sum + e.deletions),
                  ),
                  for (final item in entry.value) _buildFileCard(context, item, s, c),
                ],
              ],
            ),
    );
  }

  Widget _buildFileCard(BuildContext context, _PreparedFileDiff item, KiteonStrings s, AppColors c) {
    final isOpen = _openPaths.contains(item.normalizedPath);
    final isLargeTruncated =
        item.views.length > _kDiffViewerFileLineCap && !_expandedLargePaths.contains(item.normalizedPath);
    final visibleViews = isLargeTruncated ? item.views.take(_kDiffViewerFileLineCap) : item.views;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              button: true,
              expanded: isOpen,
              label: '${item.normalizedPath} +${item.additions} -${item.deletions}',
              child: InkWell(
                key: Key('diff_file_header_${item.normalizedPath}'),
                borderRadius: BorderRadius.circular(AppRadius.sm),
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
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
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
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                        padding: EdgeInsets.zero,
                        tooltip: s.copyNewContent,
                        icon: Icon(Icons.copy_outlined, size: 15, color: c.foregroundSubtle),
                        onPressed: () {
                          unawaited(
                            Clipboard.setData(ClipboardData(text: item.latestNewText)).catchError((Object _) {}),
                          );
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(content: Text(s.contentCopied), duration: const Duration(seconds: 2)),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (isOpen) ...[
              const Divider(height: 1),
              Container(
                color: c.surface,
                padding: const EdgeInsets.all(8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final v in visibleViews) DiffLineRow(view: v),
                    if (isLargeTruncated)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () => setState(() => _expandedLargePaths.add(item.normalizedPath)),
                          icon: const Icon(Icons.unfold_more, size: 15),
                          label: Text(s.showAllDiffLines(item.views.length)),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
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
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest, fontFamily: 'monospace'),
            ),
          ),
          Text(
            '+$additions/-$deletions',
            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest, fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }
}
