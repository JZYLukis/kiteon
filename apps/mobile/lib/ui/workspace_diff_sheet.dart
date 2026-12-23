import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/workspace_diff_controller.dart';
import 'diff_viewer_page.dart';
import 'wide_layout_widgets.dart';
import 'workspace_diff_inspector_body.dart';

/// Opens the read-only Workspace Changes sheet on narrow (< 600dp) or explicit
/// long-press entry points. Contains zero Git write actions (ADR 0007).
Future<void> showWorkspaceDiffSheet({
  required BuildContext context,
  required WorkspaceDiffController controller,
  required String targetKey,
  required KiteonStrings strings,
  String? workspaceId,
  String? threadId,
  String? title,
  bool codeHighlightEnabled = true,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) => _WorkspaceDiffSheetBody(
      controller: controller,
      targetKey: targetKey,
      strings: strings,
      workspaceId: workspaceId,
      threadId: threadId,
      title: title,
      codeHighlightEnabled: codeHighlightEnabled,
    ),
  );
}

class _WorkspaceDiffSheetBody extends StatefulWidget {
  const _WorkspaceDiffSheetBody({
    required this.controller,
    required this.targetKey,
    required this.strings,
    this.workspaceId,
    this.threadId,
    this.title,
    this.codeHighlightEnabled = true,
  });

  final WorkspaceDiffController controller;
  final String targetKey;
  final KiteonStrings strings;
  final String? workspaceId;
  final String? threadId;
  final String? title;
  final bool codeHighlightEnabled;

  @override
  State<_WorkspaceDiffSheetBody> createState() =>
      _WorkspaceDiffSheetBodyState();
}

class _WorkspaceDiffSheetBodyState extends State<_WorkspaceDiffSheetBody> {
  WorkspaceChangeEntry? _selectedEntry;

  @override
  void initState() {
    super.initState();
    widget.controller.ensureLoaded(
      key: widget.targetKey,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    );
  }

  void _openEntry(WorkspaceChangeEntry entry) {
    setState(() => _selectedEntry = entry);
    unawaited(widget.controller.loadFileDiff(
      key: widget.targetKey,
      entry: entry,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    ));
  }

  void _expandTextDiff(DiffContent diff) {
    unawaited(Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DiffViewerPage(
          diffs: [diff],
          strings: widget.strings,
          initialPath: diff.path,
          subtitle: widget.strings.workspaceDiffReadOnlyHint,
          codeHighlightEnabled: widget.codeHighlightEnabled,
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.82,
        ),
        child: ListenableBuilder(
          listenable: ctrl,
          builder: (context, _) {
            final snap = ctrl.snapshotFor(widget.targetKey);
            final loading = ctrl.isLoadingSnapshot(widget.targetKey);
            final error = ctrl.snapshotErrorFor(widget.targetKey);
            final activeEntry = _selectedEntry;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 8, 8),
                  child: Row(
                    children: [
                      if (activeEntry != null)
                        IconButton(
                          tooltip: s.backAction,
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.arrow_back_ios_new, size: 15),
                          onPressed: () => setState(() => _selectedEntry = null),
                        )
                      else ...[
                        const SizedBox(width: 4),
                        Icon(Icons.difference_outlined,
                            size: 18, color: c.foregroundSubtle),
                        const SizedBox(width: 8),
                      ],
                      Expanded(
                        child: _buildSheetHeaderTitle(activeEntry, s, c),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        flex: 0,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            s.workspaceDiffReadOnlyHint,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest,
                            ),
                          ),
                        ),
                      ),
                      if (activeEntry == null)
                        IconButton(
                          tooltip: s.workspaceDiffRefreshTooltip,
                          icon: const Icon(Icons.refresh, size: 18),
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
                Divider(height: 1, color: c.border),
                Flexible(
                  child: activeEntry != null
                      ? _buildFileDetail(activeEntry, ctrl, s)
                      : loading && snap == null
                          ? Padding(
                              padding: const EdgeInsets.all(24),
                              child: Center(child: Text(s.workspaceDiffLoading)),
                            )
                          : error != null && snap == null
                              ? Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          formatUserFriendlyError(error, s),
                                          maxLines: 4,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(color: c.destructive),
                                        ),
                                        const SizedBox(height: 10),
                                        TextButton(
                                          key: const Key('workspace_diff_sheet_retry_btn'),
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
                                )
                              : (snap == null || !snap.supported)
                                  ? Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Center(
                                          child: Text(s.workspaceDiffUnsupported)),
                                    )
                                  : (snap.readError != null &&
                                          snap.readError!.trim().isNotEmpty &&
                                          snap.entries.isEmpty)
                                      ? Padding(
                                          padding: const EdgeInsets.all(24),
                                          child: Center(
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  formatUserFriendlyError(snap.readError!, s),
                                                  maxLines: 4,
                                                  overflow: TextOverflow.ellipsis,
                                                  textAlign: TextAlign.center,
                                                  style: TextStyle(color: c.destructive),
                                                ),
                                                const SizedBox(height: 10),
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
                                        )
                                      : snap.entries.isEmpty
                                          ? Padding(
                                              padding: const EdgeInsets.all(24),
                                              child: Center(
                                                  child: Text(s.workspaceDiffEmpty)),
                                            )
                                          : Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                if (snap.readError != null &&
                                                    snap.readError!.trim().isNotEmpty)
                                                  Container(
                                                    key: const Key('workspace_diff_sheet_partial_error'),
                                                    padding: const EdgeInsets.symmetric(
                                                        horizontal: 14, vertical: 6),
                                                    color: c.surface,
                                                    child: Text(
                                                      formatUserFriendlyError(
                                                          snap.readError!, s),
                                                      maxLines: 2,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                          fontSize: AppType.uiXs,
                                                          color: c.destructive),
                                                    ),
                                                  ),
                                                if (snap.truncated)
                                                  Container(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                            horizontal: 14,
                                                            vertical: 4),
                                                    color: c.surface,
                                                    child: Text(
                                                      s.workspaceDiffTruncatedCount(
                                                        snap.entries.length,
                                                        snap.totalCount,
                                                      ),
                                                      style: TextStyle(
                                                          fontSize: AppType.uiXs,
                                                          color: c.warning),
                                                    ),
                                                  ),
                                                Flexible(
                                                  child: WorkspaceChangesGroupedList(
                                                    entries: snap.entries,
                                                    strings: s,
                                                    onSelect: _openEntry,
                                                  ),
                                                ),
                                              ],
                                            ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildSheetHeaderTitle(
    WorkspaceChangeEntry? activeEntry,
    KiteonStrings s,
    AppColors c,
  ) {
    if (activeEntry != null) {
      final path = activeEntry.path;
      final slash = path.lastIndexOf('/');
      final fileName =
          (slash >= 0 && slash < path.length - 1) ? path.substring(slash + 1) : path;
      final dirPath = slash > 0 ? path.substring(0, slash) : (slash == 0 ? '/' : null);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            fileName,
            key: const Key('workspace_diff_sheet_file_title'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: AppType.uiBase,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (dirPath != null)
            Text(
              dirPath,
              key: const Key('workspace_diff_sheet_file_dir'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontFamily: 'monospace',
                color: c.foregroundSubtle,
              ),
            ),
        ],
      );
    }

    final wsTitle = widget.title?.trim();
    if (wsTitle != null && wsTitle.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            wsTitle,
            key: const Key('workspace_diff_sheet_ws_title'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: AppType.uiBase,
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            s.workspaceDiffTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w500,
              color: c.foregroundSubtle,
            ),
          ),
        ],
      );
    }

    return Text(
      s.workspaceDiffTitle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        fontSize: AppType.uiBase,
        fontWeight: FontWeight.w700,
      ),
    );
  }

  Widget _buildFileDetail(
    WorkspaceChangeEntry entry,
    WorkspaceDiffController ctrl,
    KiteonStrings s,
  ) {
    final fKey = WorkspaceDiffController.fileCacheKey(
      targetKey: widget.targetKey,
      path: entry.path,
      area: entry.area,
    );
    final result = ctrl.fileDiffFor(fKey);
    final loading = ctrl.isLoadingFile(fKey);
    final error = ctrl.fileErrorFor(fKey);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (result != null && result.isText && result.diff != null)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => _expandTextDiff(result.diff!),
              icon: const Icon(Icons.open_in_full, size: 15),
              label: Text(s.inspectorExpandTooltip),
            ),
          ),
        Flexible(
          child: SizedBox(
            height: 360,
            child: WorkspaceFileDiffBody(
              result: result,
              loading: loading,
              error: error,
              strings: s,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              onRetry: () => unawaited(ctrl.loadFileDiff(
                key: widget.targetKey,
                entry: entry,
                workspaceId: widget.workspaceId,
                threadId: widget.threadId,
                force: true,
              )),
            ),
          ),
        ),
      ],
    );
  }
}
