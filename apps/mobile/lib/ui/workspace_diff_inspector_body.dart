import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/workspace_diff_controller.dart';
import 'diff_viewer_page.dart';

/// Embedded read-only Workspace Changes + Session Diff body for the wide
/// `CompanionInspectorPane`. Defaults to Workspace Changes when supported and
/// non-empty, silently falling back to Session Changes otherwise.
class WorkspaceDiffInspectorBody extends StatefulWidget {
  const WorkspaceDiffInspectorBody({
    super.key,
    required this.controller,
    required this.targetKey,
    required this.workspaceDiffSupported,
    required this.sessionDiffs,
    required this.strings,
    this.workspaceId,
    this.threadId,
    this.initialSessionPath,
    this.codeHighlightEnabled = true,
    this.onSelectedSessionPathChanged,
  });

  final WorkspaceDiffController controller;
  final String targetKey;
  final bool workspaceDiffSupported;
  final List<DiffContent> sessionDiffs;
  final KiteonStrings strings;
  final String? workspaceId;
  final String? threadId;
  final String? initialSessionPath;
  final bool codeHighlightEnabled;
  final ValueChanged<String?>? onSelectedSessionPathChanged;

  @override
  State<WorkspaceDiffInspectorBody> createState() =>
      _WorkspaceDiffInspectorBodyState();
}

class _WorkspaceDiffInspectorBodyState
    extends State<WorkspaceDiffInspectorBody> {
  @override
  void initState() {
    super.initState();
    _ensureLoaded();
  }

  @override
  void didUpdateWidget(covariant WorkspaceDiffInspectorBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.targetKey != widget.targetKey ||
        oldWidget.workspaceDiffSupported != widget.workspaceDiffSupported) {
      _ensureLoaded();
    }
  }

  void _ensureLoaded() {
    if (!widget.workspaceDiffSupported) return;
    widget.controller.ensureLoaded(
      key: widget.targetKey,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    );
  }

  void _selectEntry(WorkspaceChangeEntry entry) {
    widget.controller.setSelectedEntry(
      widget.targetKey,
      WorkspaceSelectedEntry(path: entry.path, area: entry.area),
    );
    unawaited(widget.controller.loadFileDiff(
      key: widget.targetKey,
      entry: entry,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.workspaceDiffSupported) {
      return CompactDiffInspectorView(
        diffs: widget.sessionDiffs,
        strings: widget.strings,
        initialPath: widget.initialSessionPath,
        codeHighlightEnabled: widget.codeHighlightEnabled,
        onSelectedPathChanged: widget.onSelectedSessionPathChanged,
      );
    }

    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;

    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final snap = ctrl.snapshotFor(widget.targetKey);
        final loading = ctrl.isLoadingSnapshot(widget.targetKey);
        final error = ctrl.snapshotErrorFor(widget.targetKey);
        final effectiveSource = ctrl.resolveEffectiveSource(
          key: widget.targetKey,
          workspaceDiffSupported: widget.workspaceDiffSupported,
        );
        final wsCount = snap?.entries.length ?? 0;
        final sessionCount = widget.sessionDiffs
            .map((d) => d.path)
            .where((p) => p.isNotEmpty)
            .toSet()
            .length;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: _SourceTogglePills(
                      active: effectiveSource,
                      workspaceLabel: snap != null
                          ? s.workspaceDiffSourceWorkspaceCount(wsCount)
                          : s.workspaceDiffSourceWorkspace,
                      sessionLabel: s.workspaceDiffSourceSessionCount(sessionCount),
                      onSelect: (src) =>
                          ctrl.setSourcePreference(widget.targetKey, src),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    key: const Key('workspace_diff_refresh_btn'),
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 28, minHeight: 28),
                    padding: EdgeInsets.zero,
                    tooltip: s.workspaceDiffRefreshTooltip,
                    icon: Icon(Icons.refresh,
                        size: 16, color: c.foregroundSubtle),
                    onPressed: loading
                        ? null
                        : () => unawaited(ctrl.loadChanges(
                              key: widget.targetKey,
                              workspaceId: widget.workspaceId,
                              threadId: widget.threadId,
                              force: true,
                            )),
                  ),
                ],
              ),
            ),
            Expanded(
              child: effectiveSource == WorkspaceDiffSource.session
                  ? CompactDiffInspectorView(
                      diffs: widget.sessionDiffs,
                      strings: s,
                      initialPath: widget.initialSessionPath,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                      onSelectedPathChanged: widget.onSelectedSessionPathChanged,
                    )
                  : _buildWorkspaceDiffContent(
                      context, snap, loading, error),
            ),
          ],
        );
      },
    );
  }

  Widget _buildWorkspaceDiffContent(
    BuildContext context,
    WorkspaceChangesSnapshot? snap,
    bool loading,
    String? error,
  ) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;

    if (loading && snap == null) {
      return Center(
        child: Text(s.workspaceDiffLoading,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm)),
      );
    }
    if (error != null && snap == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(formatUserFriendlyError(error, s),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.destructive, fontSize: AppType.uiXs)),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => unawaited(ctrl.loadChanges(
                  key: widget.targetKey,
                  workspaceId: widget.workspaceId,
                  threadId: widget.threadId,
                  force: true,
                )),
                child: Text(s.workspaceDiffRetry),
              ),
            ],
          ),
        ),
      );
    }
    if (snap == null && !loading && error == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.workspaceDiffSupported) {
          _ensureLoaded();
        }
      });
      return Center(
        child: Text(s.workspaceDiffLoading,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm)),
      );
    }
    if (snap == null || !snap.supported) {
      return Center(
        child: Text(s.workspaceDiffUnsupported,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm)),
      );
    }
    if (snap.readError != null && snap.readError!.trim().isNotEmpty && snap.entries.isEmpty) {
      return Center(
        key: const Key('workspace_diff_read_error'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                formatUserFriendlyError(snap.readError!, s),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(color: c.destructive, fontSize: AppType.uiXs),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const Key('workspace_diff_read_error_retry_btn'),
                onPressed: () => unawaited(ctrl.loadChanges(
                  key: widget.targetKey,
                  workspaceId: widget.workspaceId,
                  threadId: widget.threadId,
                  force: true,
                )),
                child: Text(s.workspaceDiffRetry),
              ),
            ],
          ),
        ),
      );
    }
    if (snap.entries.isEmpty) {
      return Center(
        child: Text(s.workspaceDiffEmpty,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm)),
      );
    }

    final selectedEntry = ctrl.selectedEntryFor(widget.targetKey);
    final activeEntry = selectedEntry != null
        ? snap.entries
            .where((e) =>
                e.path == selectedEntry.path && e.area == selectedEntry.area)
            .firstOrNull
        : null;
    if (activeEntry != null) {
      final fKey = WorkspaceDiffController.fileCacheKey(
        targetKey: widget.targetKey,
        path: activeEntry.path,
        area: activeEntry.area,
      );
      final fileRes = ctrl.fileDiffFor(fKey);
      final fileErr = ctrl.fileErrorFor(fKey);
      final fileLoading = ctrl.isLoadingFile(fKey);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SelectedFileBar(
            entry: activeEntry,
            strings: s,
            onBack: () => ctrl.setSelectedEntry(widget.targetKey, null),
          ),
          Expanded(
            child: WorkspaceFileDiffBody(
              result: fileRes,
              loading: fileLoading,
              error: fileErr,
              strings: s,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              onRetry: () => unawaited(ctrl.loadFileDiff(
                key: widget.targetKey,
                entry: activeEntry,
                workspaceId: widget.workspaceId,
                threadId: widget.threadId,
                force: true,
              )),
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (snap.readError != null && snap.readError!.trim().isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            color: c.surface,
            child: Text(
              formatUserFriendlyError(snap.readError!, s),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
            ),
          ),
        if (snap.truncated)
          Container(
            key: const Key('workspace_diff_truncated_banner'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            color: c.surface,
            child: Text(
              s.workspaceDiffTruncatedCount(
                snap.entries.length,
                snap.totalCount,
              ),
              style: TextStyle(fontSize: AppType.uiXs, color: c.warning),
            ),
          ),
        Expanded(
          child: WorkspaceChangesGroupedList(
            entries: snap.entries,
            strings: s,
            onSelect: _selectEntry,
          ),
        ),
      ],
    );
  }
}

class _SourceTogglePills extends StatelessWidget {
  const _SourceTogglePills({
    required this.active,
    required this.workspaceLabel,
    required this.sessionLabel,
    required this.onSelect,
  });

  final WorkspaceDiffSource active;
  final String workspaceLabel;
  final String sessionLabel;
  final ValueChanged<WorkspaceDiffSource> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget pill(WorkspaceDiffSource src, String label, Key key) {
      final selected = active == src;
      return Expanded(
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: () => onSelect(src),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            decoration: BoxDecoration(
              color: selected ? c.card : Colors.transparent,
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(
                color: selected ? c.borderHover : Colors.transparent,
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? c.foreground : c.foregroundSubtle,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: c.borderFaint),
      ),
      child: Row(
        children: [
          pill(WorkspaceDiffSource.workspace, workspaceLabel,
              const Key('diff_source_workspace_pill')),
          pill(WorkspaceDiffSource.session, sessionLabel,
              const Key('diff_source_session_pill')),
        ],
      ),
    );
  }
}

class _SelectedFileBar extends StatelessWidget {
  const _SelectedFileBar({
    required this.entry,
    required this.strings,
    required this.onBack,
  });

  final WorkspaceChangeEntry entry;
  final KiteonStrings strings;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final slashIdx = entry.path.lastIndexOf('/');
    final fileName =
        slashIdx >= 0 && slashIdx < entry.path.length - 1
            ? entry.path.substring(slashIdx + 1)
            : entry.path;
    final dirPrefix =
        slashIdx > 0 ? entry.path.substring(0, slashIdx) : (slashIdx == 0 ? '/' : null);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.borderFaint),
          bottom: BorderSide(color: c.borderFaint),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: strings.backAction,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            padding: EdgeInsets.zero,
            icon: const Icon(Icons.arrow_back_ios_new, size: 13),
            onPressed: onBack,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'monospace',
                    color: c.foreground,
                  ),
                ),
                if (dirPrefix != null)
                  Text(
                    dirPrefix,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontFamily: 'monospace',
                      color: c.foregroundSubtlest,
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

String _formatRenameSubtitle(String oldPath, String newPath) {
  final oldSlash = oldPath.lastIndexOf('/');
  final newSlash = newPath.lastIndexOf('/');
  final oldDir = oldSlash >= 0 ? oldPath.substring(0, oldSlash) : '';
  final newDir = newSlash >= 0 ? newPath.substring(0, newSlash) : '';
  final oldName = oldSlash >= 0 && oldSlash < oldPath.length - 1
      ? oldPath.substring(oldSlash + 1)
      : oldPath;
  final newName = newSlash >= 0 && newSlash < newPath.length - 1
      ? newPath.substring(newSlash + 1)
      : newPath;
  if (oldDir == newDir) {
    return '$oldName → $newName';
  }
  final oldDisplay = oldDir.isEmpty ? oldName : '…/$oldName';
  final newDisplay = newDir.isEmpty ? newName : '…/$newName';
  return '$oldDisplay → $newDisplay';
}

class WorkspaceChangesGroupedList extends StatelessWidget {
  const WorkspaceChangesGroupedList({
    super.key,
    required this.entries,
    required this.strings,
    required this.onSelect,
  });

  final List<WorkspaceChangeEntry> entries;
  final KiteonStrings strings;
  final ValueChanged<WorkspaceChangeEntry> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    const areaOrder = ['staged', 'unstaged', 'untracked', 'branch'];
    final groups = <String, List<WorkspaceChangeEntry>>{};
    for (final e in entries) {
      final bucket = areaOrder.contains(e.area) ? e.area : 'unstaged';
      groups.putIfAbsent(bucket, () => []).add(e);
    }

    String labelForArea(String area) => switch (area) {
          'staged' => strings.workspaceDiffGroupStaged,
          'untracked' => strings.workspaceDiffGroupUntracked,
          'branch' => strings.workspaceDiffGroupBranch,
          _ => strings.workspaceDiffGroupUnstaged,
        };

    final rows = <Widget>[];
    for (final area in areaOrder) {
      final list = groups[area];
      if (list == null || list.isEmpty) continue;
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
        child: Text(
          '${labelForArea(area)} (${list.length})',
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontWeight: FontWeight.w700,
            color: c.foregroundSubtlest,
          ),
        ),
      ));
      for (final entry in list) {
        final statusLetter = switch (entry.status) {
          'added' => 'A',
          'deleted' => 'D',
          'renamed' => 'R',
          'untracked' => 'U',
          'copied' => 'C',
          'conflicted' => '!',
          _ => 'M',
        };
        final statusColor = switch (entry.status) {
          'added' || 'untracked' => c.diffAdded,
          'deleted' || 'conflicted' => c.diffRemoved,
          'renamed' || 'copied' => c.interactionAskForeground,
          _ => c.warning,
        };
        final slashIdx = entry.path.lastIndexOf('/');
        final fileName = slashIdx >= 0 ? entry.path.substring(slashIdx + 1) : entry.path;
        final dirPrefix = slashIdx > 0 ? entry.path.substring(0, slashIdx) : null;
        final hasRename = entry.oldPath != null && entry.oldPath!.trim().isNotEmpty;
        rows.add(InkWell(
          key: Key('workspace_diff_entry_${entry.area}_${entry.path}'),
          onTap: () => onSelect(entry),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                SizedBox(
                  width: 16,
                  child: Text(
                    statusLetter,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'monospace',
                      color: statusColor,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiSm,
                          fontFamily: 'monospace',
                          color: c.foreground,
                        ),
                      ),
                      if (hasRename)
                        Text(
                          _formatRenameSubtitle(entry.oldPath!.trim(), entry.path),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontFamily: 'monospace',
                            color: c.foregroundSubtlest,
                          ),
                        )
                      else if (dirPrefix != null)
                        Text(
                          dirPrefix,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontFamily: 'monospace',
                            color: c.foregroundSubtlest,
                          ),
                        ),
                    ],
                  ),
                ),
                if (entry.binary == true) ...[
                  const SizedBox(width: 6),
                  Container(
                    key: Key(
                      'workspace_diff_binary_badge_${entry.area}_${entry.path}',
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: c.idleTaskSurface,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(color: c.borderFaint),
                    ),
                    child: Text(
                      strings.workspaceDiffBinaryBadge,
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: c.idleTask,
                      ),
                    ),
                  ),
                ] else ...[
                  if (entry.additions != null && entry.additions! > 0) ...[
                    const SizedBox(width: 6),
                    Text(
                      '+${entry.additions}',
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontFamily: 'monospace',
                        color: c.diffAdded,
                      ),
                    ),
                  ],
                  if (entry.deletions != null && entry.deletions! > 0) ...[
                    SizedBox(
                      width:
                          (entry.additions != null && entry.additions! > 0)
                              ? 4
                              : 6,
                    ),
                    Text(
                      '-${entry.deletions}',
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontFamily: 'monospace',
                        color: c.diffRemoved,
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ));
      }
    }
    return ListView(children: rows);
  }
}

class WorkspaceFileDiffBody extends StatelessWidget {
  const WorkspaceFileDiffBody({
    super.key,
    required this.result,
    required this.loading,
    required this.error,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.onRetry,
  });

  final WorkspaceFileDiffResult? result;
  final bool loading;
  final String? error;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (loading && result == null) {
      return Center(
        child: Text(strings.workspaceDiffLoading,
            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm)),
      );
    }
    if (error != null && result == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(formatUserFriendlyError(error!, strings),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: c.destructive, fontSize: AppType.uiXs)),
              TextButton(onPressed: onRetry, child: Text(strings.workspaceDiffRetry)),
            ],
          ),
        ),
      );
    }
    final res = result;
    if (res == null) return const SizedBox.shrink();
    if (res.isBinary) {
      return Center(
        key: const Key('workspace_diff_binary_placeholder'),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                res.isImage == true ? Icons.image_outlined : Icons.insert_drive_file_outlined,
                size: 28,
                color: c.foregroundSubtlest,
              ),
              const SizedBox(height: 8),
              Text(
                strings.workspaceDiffBinaryTitle,
                textAlign: TextAlign.center,
                style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
              ),
              if (res.mimeType != null || res.deleted == true) ...[
                const SizedBox(height: 4),
                Text(
                  [
                    if (res.isImage == true) strings.workspaceDiffImageLabel,
                    if (res.mimeType != null) res.mimeType!,
                    if (res.deleted == true) strings.workspaceDiffDeletedLabel,
                  ].join(' · '),
                  style: TextStyle(color: c.foregroundSubtlest, fontSize: AppType.uiXs),
                ),
              ],
            ],
          ),
        ),
      );
    }
    if (res.isTooLarge) {
      return Center(
        key: const Key('workspace_diff_too_large_placeholder'),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.data_usage_outlined, size: 28, color: c.warning),
              const SizedBox(height: 8),
              Text(
                strings.workspaceDiffTooLargeTitle,
                textAlign: TextAlign.center,
                style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
              ),
            ],
          ),
        ),
      );
    }
    if (res.diff == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (res.truncated)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            color: c.surface,
            child: Text(
              strings.workspaceDiffTruncatedNotice,
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
            ),
          ),
        Expanded(
          child: CompactDiffInspectorView(
            diffs: [res.diff!],
            strings: strings,
            initialPath: res.diff!.path,
            codeHighlightEnabled: codeHighlightEnabled,
            hideSingleFilePathHeader: true,
          ),
        ),
      ],
    );
  }
}
