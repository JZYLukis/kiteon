import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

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
  @override
  void initState() {
    super.initState();
    widget.controller.ensureLoaded(
      key: widget.targetKey,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    );
  }

  Future<void> _openEntry(WorkspaceChangeEntry entry) async {
    final result = await widget.controller.loadFileDiff(
      key: widget.targetKey,
      entry: entry,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
    );
    if (!mounted || result == null) return;
    if (result.isText && result.diff != null) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => DiffViewerPage(
            diffs: [result.diff!],
            strings: widget.strings,
            initialPath: result.diff!.path,
            subtitle: widget.strings.workspaceDiffReadOnlyHint,
            codeHighlightEnabled: widget.codeHighlightEnabled,
          ),
        ),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        title: Text(entry.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: AppType.uiBase, fontFamily: 'monospace')),
        content: SizedBox(
          width: 320,
          height: 160,
          child: WorkspaceFileDiffBody(
            result: result,
            loading: false,
            error: null,
            strings: widget.strings,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            onRetry: () {},
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(),
            child: Text(widget.strings.close),
          ),
        ],
      ),
    );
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
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
                  child: Row(
                    children: [
                      Icon(Icons.difference_outlined,
                          size: 18, color: c.foregroundSubtle),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          widget.title != null && widget.title!.isNotEmpty
                              ? '${s.workspaceDiffTitle} · ${widget.title}'
                              : s.workspaceDiffTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: AppType.uiBase,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Text(
                          s.workspaceDiffReadOnlyHint,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: s.workspaceDiffRetry,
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
                  child: loading && snap == null
                      ? Padding(
                          padding: const EdgeInsets.all(24),
                          child: Center(child: Text(s.workspaceDiffLoading)),
                        )
                      : error != null && snap == null
                          ? Padding(
                              padding: const EdgeInsets.all(24),
                              child: Center(
                                child: Text(error,
                                    style: TextStyle(color: c.destructive)),
                              ),
                            )
                          : (snap == null || !snap.supported)
                              ? Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Center(
                                      child: Text(s.workspaceDiffUnsupported)),
                                )
                              : snap.entries.isEmpty
                                  ? Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Center(
                                          child: Text(s.workspaceDiffEmpty)),
                                    )
                                  : WorkspaceChangesGroupedList(
                                      entries: snap.entries,
                                      strings: s,
                                      onSelect: (e) => unawaited(_openEntry(e)),
                                    ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
