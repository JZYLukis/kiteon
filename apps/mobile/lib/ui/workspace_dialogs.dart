import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/workspace_diff_controller.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';
import 'workspace_diff_sheet.dart';
import 'workspace_meta_badges.dart';

final RegExp _controlCharsRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _invalidGitRefCharsRe = RegExp(r'[\x00-\x1f\x7f\s~^:?*\[\\]');

/// Validates a Git branch / ref name with exact parity to `@kiteon/protocol`
/// `parseOptionalGitRef` (prevents option injection and invalid git ref syntax).
bool isValidGitBranchRef(String raw) {
  if (raw.length > 200 || _controlCharsRe.hasMatch(raw)) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 200) return false;
  if (trimmed == '@') return false;
  if (trimmed.startsWith('-') || trimmed.startsWith('/') || trimmed.endsWith('/')) return false;
  if (trimmed.startsWith('.') || trimmed.endsWith('.') || trimmed.endsWith('.lock')) return false;
  if (trimmed.contains('..') || trimmed.contains('//') || trimmed.contains('@{')) return false;
  if (_invalidGitRefCharsRe.hasMatch(trimmed)) return false;
  for (final segment in trimmed.split('/')) {
    if (segment.isEmpty || segment.startsWith('.') || segment.endsWith('.lock')) {
      return false;
    }
  }
  return true;
}

/// Validates a workspace title (1–160 visible characters, no control chars).
bool isValidWorkspaceTitle(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 160) return false;
  return !_controlCharsRe.hasMatch(trimmed);
}

@immutable
class CreateWorkspaceDialogResult {
  const CreateWorkspaceDialogResult({
    required this.kind,
    this.path,
    this.projectId,
    this.title,
    this.mode,
    this.branchName,
    this.baseBranch,
  });

  final String kind; // 'directory' | 'worktree'
  final String? path;
  final String? projectId;
  final String? title;
  final String? mode; // 'branch-off' | 'checkout'
  final String? branchName;
  final String? baseBranch;
}

Future<CreateWorkspaceDialogResult?> showCreateWorkspaceDialog(
  BuildContext context, {
  required List<ProjectDescriptor> projects,
  required List<String> recentPaths,
  required KiteonStrings strings,
  String? preselectedProjectId,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showDialog<CreateWorkspaceDialogResult>(
    context: context,
    builder: (_) => _CreateWorkspaceDialog(
      projects: projects,
      recentPaths: recentPaths,
      strings: strings,
      preselectedProjectId: preselectedProjectId,
    ),
  );
}

Future<String?> showRenameWorkspaceDialog(
  BuildContext context, {
  required String initialTitle,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showDialog<String>(
    context: context,
    builder: (_) => _RenameWorkspaceDialog(
      initialTitle: initialTitle,
      strings: strings,
    ),
  );
}

Future<bool?> showArchiveWorkspaceConfirmDialog(
  BuildContext context, {
  required WorkspaceDescriptor workspace,
  required int tabCount,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showDialog<bool>(
    context: context,
    builder: (dlgCtx) {
      final dc = dlgCtx.colors;
      return AlertDialog(
        title: Text(strings.archiveWorkspaceConfirmTitle),
        content: Text(
          strings.archiveWorkspaceConfirmBody(workspace.title, tabCount: tabCount),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            key: const Key('confirm_archive_ws_btn'),
            style: FilledButton.styleFrom(
              backgroundColor: dc.destructive,
              foregroundColor: Theme.of(dlgCtx).brightness == Brightness.dark
                  ? dc.onBrand
                  : Colors.white,
            ),
            onPressed: () => Navigator.of(dlgCtx).pop(true),
            child: Text(strings.archiveAction),
          ),
        ],
      );
    },
  );
}

Future<String?> showWorkspaceActionsSheet(
  BuildContext context, {
  required SessionController controller,
  required WorkspaceDescriptor workspace,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (listCtx, _) {
          final c = listCtx.colors;
          final maxSheetHeight = MediaQuery.sizeOf(listCtx).height * 0.85;
          final liveWs = controller.workspaces
              .where((w) => w.workspaceId == workspace.workspaceId)
              .firstOrNull;
          final liveTitle = liveWs?.title ?? workspace.title;
          final canModify = controller.isConnected && !controller.isBusy && liveWs != null;
          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: SingleChildScrollView(
                child: Column(
                  key: const Key('workspace_actions_sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
                      child: Row(
                        children: [
                          Icon(
                            workspace.isWorktree
                                ? Icons.account_tree_outlined
                                : Icons.folder_outlined,
                            size: 17,
                            color: c.foregroundSubtle,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              liveTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: AppType.uiBase,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        liveWs?.cwd ?? workspace.cwd,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          color: c.foregroundSubtlest,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    if (!controller.isConnected)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        child: Text(
                          strings.offlineThreadActionHint,
                          style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                        ),
                      )
                    else if (liveWs == null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        child: Text(
                          strings.errWorkspaceNotFound,
                          style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                        ),
                      ),
                    ListTile(
                      key: const Key('workspace_action_new_tab'),
                      dense: true,
                      enabled: canModify,
                      leading: const Icon(Icons.add_comment_outlined, size: 19),
                      title: Text(strings.newTabInWorkspaceAction),
                      onTap: canModify ? () => Navigator.of(sheetCtx).pop('new_tab') : null,
                    ),
                    ListTile(
                      key: const Key('workspace_action_rename'),
                      dense: true,
                      enabled: canModify,
                      leading: const Icon(Icons.drive_file_rename_outline, size: 19),
                      title: Text(strings.renameWorkspaceAction),
                      onTap: canModify ? () => Navigator.of(sheetCtx).pop('rename') : null,
                    ),
                    if (controller.supportsWorkspaceDiffForWorkspace(workspace))
                      ListTile(
                        key: const Key('workspace_action_diff'),
                        dense: true,
                        leading: const Icon(Icons.difference_outlined, size: 19),
                        title: Text(strings.workspaceDiffAction),
                        onTap: () => Navigator.of(sheetCtx).pop('workspace_diff'),
                      ),
                    if (sanitizeWorkspaceReviewUrl(workspace.reviewBadge?.url) != null)
                      ListTile(
                        key: const Key('workspace_action_copy_review'),
                        dense: true,
                        leading: const Icon(Icons.link_outlined, size: 19),
                        title: Text(strings.copyReviewLinkAction),
                        onTap: () => Navigator.of(sheetCtx).pop('copy_review'),
                      ),
                    ListTile(
                      key: const Key('workspace_action_copy_path'),
                      dense: true,
                      leading: const Icon(Icons.copy_outlined, size: 19),
                      title: Text(strings.copyWorkspacePathAction),
                      onTap: () => Navigator.of(sheetCtx).pop('copy_path'),
                    ),
                    if (!workspace.isAssistant)
                      ListTile(
                        key: const Key('workspace_action_archive'),
                        dense: true,
                        enabled: canModify,
                        leading: Icon(
                          Icons.archive_outlined,
                          size: 19,
                          color: canModify ? c.destructive : null,
                        ),
                        title: Text(
                          strings.archiveWorkspaceAction,
                          style: TextStyle(color: canModify ? c.destructive : null),
                        ),
                        onTap: canModify ? () => Navigator.of(sheetCtx).pop('archive') : null,
                      ),
                    const SizedBox(height: 6),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

Future<void> runCreateWorkspaceFlow(
  BuildContext context, {
  required SessionController controller,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
  String? preselectedProjectId,
}) async {
  if (!controller.isConnected || controller.isBusy) return;
  final res = await showCreateWorkspaceDialog(
    context,
    projects: controller.projects,
    recentPaths: controller.recentWorkspaces,
    strings: strings,
    preselectedProjectId: preselectedProjectId,
  );
  if (!context.mounted || res == null) return;
  final created = await controller.createWorkspace(
    kind: res.kind,
    path: res.path,
    projectId: res.projectId,
    title: res.title,
    mode: res.mode,
    branchName: res.branchName,
    baseBranch: res.baseBranch,
  );
  if (created != null && context.mounted) {
    onNotice(strings.workspaceCreatedNotice);
  }
}

Future<void> runRenameWorkspaceFlow(
  BuildContext context, {
  required SessionController controller,
  required WorkspaceDescriptor workspace,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  final newTitle = await showRenameWorkspaceDialog(
    context,
    initialTitle: workspace.title,
    strings: strings,
  );
  if (!context.mounted || newTitle == null || newTitle.trim().isEmpty) return;
  final ok =
      await controller.renameWorkspace(workspace.workspaceId, newTitle.trim());
  if (ok && context.mounted) {
    onNotice(strings.workspaceRenamedNotice);
  }
}

Future<void> runArchiveWorkspaceFlow(
  BuildContext context, {
  required SessionController controller,
  required WorkspaceDescriptor workspace,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  final tabCount = controller.threadsForWorkspace(workspace.workspaceId).length;
  final confirmed = await showArchiveWorkspaceConfirmDialog(
    context,
    workspace: workspace,
    tabCount: tabCount,
    strings: strings,
  );
  if (!context.mounted || confirmed != true) return;
  final ok = await controller.archiveWorkspace(workspace.workspaceId);
  if (ok && context.mounted) {
    onNotice(strings.workspaceArchivedNotice);
  }
}

Future<void> runWorkspaceActionsFlow(
  BuildContext context, {
  required SessionController controller,
  required WorkspaceDescriptor workspace,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
  required Future<void> Function(WorkspaceDescriptor workspace)
      onCreateTabInWorkspace,
  bool codeHighlightEnabled = true,
}) async {
  final action = await showWorkspaceActionsSheet(
    context,
    controller: controller,
    workspace: workspace,
    strings: strings,
  );
  if (!context.mounted || action == null) return;
  final liveWorkspace = controller.workspaces
          .where((w) => w.workspaceId == workspace.workspaceId)
          .firstOrNull ??
      workspace;
  if (action == 'workspace_diff') {
    await showWorkspaceDiffSheet(
      context: context,
      controller: controller.workspaceDiffController,
      targetKey: WorkspaceDiffController.targetKey(
        hostKey: controller.activeHostKey,
        workspaceId: liveWorkspace.workspaceId,
      ),
      strings: strings,
      workspaceId: liveWorkspace.workspaceId,
      title: liveWorkspace.title,
      codeHighlightEnabled: codeHighlightEnabled,
    );
    return;
  }
  if (action == 'copy_review') {
    await copySafeReviewUrl(context, liveWorkspace.reviewBadge?.url, strings);
    return;
  }
  if (action == 'copy_path') {
    unawaited(
      Clipboard.setData(ClipboardData(text: liveWorkspace.cwd))
          .catchError((Object _) {}),
    );
    onNotice(strings.workspacePathCopied);
    return;
  }
  if (action == 'new_tab') {
    await onCreateTabInWorkspace(liveWorkspace);
  } else if (action == 'rename') {
    await runRenameWorkspaceFlow(
      context,
      controller: controller,
      workspace: liveWorkspace,
      strings: strings,
      onNotice: onNotice,
    );
  } else if (action == 'archive' && !liveWorkspace.isAssistant) {
    await runArchiveWorkspaceFlow(
      context,
      controller: controller,
      workspace: liveWorkspace,
      strings: strings,
      onNotice: onNotice,
    );
  }
}

class _CreateWorkspaceDialog extends StatefulWidget {
  const _CreateWorkspaceDialog({
    required this.projects,
    required this.recentPaths,
    required this.strings,
    this.preselectedProjectId,
  });

  final List<ProjectDescriptor> projects;
  final List<String> recentPaths;
  final KiteonStrings strings;
  final String? preselectedProjectId;

  @override
  State<_CreateWorkspaceDialog> createState() => _CreateWorkspaceDialogState();
}

class _CreateWorkspaceDialogState extends State<_CreateWorkspaceDialog> {
  final TextEditingController _pathCtrl = TextEditingController();
  final TextEditingController _branchCtrl = TextEditingController();
  final TextEditingController _baseBranchCtrl = TextEditingController();
  final TextEditingController _titleCtrl = TextEditingController();

  late String _kind; // 'directory' | 'worktree'
  bool _userToggledKind = false;
  String _mode = 'branch-off'; // 'branch-off' | 'checkout'
  String? _selectedProjectId; // null => custom path
  String? _error;

  @override
  void initState() {
    super.initState();
    final pre = widget.preselectedProjectId?.trim();
    ProjectDescriptor? initialProj;
    if (pre != null && pre.isNotEmpty) {
      initialProj = widget.projects.where((p) => p.projectId == pre).firstOrNull;
    }
    initialProj ??= widget.projects.firstOrNull;
    _selectedProjectId = initialProj?.projectId;
    // Default to Git Worktree when a git project is selected, Local Directory otherwise.
    _kind = (initialProj != null && initialProj.isGit) ? 'worktree' : 'directory';
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    _branchCtrl.dispose();
    _baseBranchCtrl.dispose();
    _titleCtrl.dispose();
    super.dispose();
  }

  void _clearError() {
    if (_error != null) setState(() => _error = null);
  }

  void _submit() {
    final s = widget.strings;
    final useCustomPath = _selectedProjectId == null || widget.projects.isEmpty;
    final path = useCustomPath ? _pathCtrl.text.trim() : null;
    if (useCustomPath && (path == null || path.isEmpty)) {
      setState(() => _error = s.errWorkspacePathRequired);
      return;
    }

    final rawTitle = _titleCtrl.text.trim();
    if (rawTitle.isNotEmpty && !isValidWorkspaceTitle(rawTitle)) {
      setState(() => _error = s.errInvalidWorkspaceTitle);
      return;
    }

    String? branchName;
    String? baseBranch;
    if (_kind == 'worktree') {
      final rawBranch = _branchCtrl.text.trim();
      if (_mode == 'checkout' && rawBranch.isEmpty) {
        setState(() => _error = s.errBranchRequiredForCheckout);
        return;
      }
      if (rawBranch.isNotEmpty) {
        if (!isValidGitBranchRef(rawBranch)) {
          setState(() => _error = s.errInvalidBranchName);
          return;
        }
        branchName = rawBranch;
      }
      if (_mode == 'branch-off') {
        final rawBase = _baseBranchCtrl.text.trim();
        if (rawBase.isNotEmpty) {
          if (!isValidGitBranchRef(rawBase)) {
            setState(() => _error = s.errInvalidBranchName);
            return;
          }
          baseBranch = rawBase;
        }
      }
    }

    Navigator.of(context).pop(
      CreateWorkspaceDialogResult(
        kind: _kind,
        path: useCustomPath ? path : null,
        projectId: useCustomPath ? null : _selectedProjectId,
        title: rawTitle.isNotEmpty ? rawTitle : null,
        mode: _kind == 'worktree' ? _mode : null,
        branchName: branchName,
        baseBranch: baseBranch,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final dialogWidth =
        math.min(480.0, math.max(240.0, MediaQuery.sizeOf(context).width - 48.0));
    final useCustomPath = _selectedProjectId == null || widget.projects.isEmpty;

    Widget buildProjectChips() => Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final proj in widget.projects)
              ChoiceChip(
                key: Key('create_ws_project_${proj.projectId}'),
                visualDensity: VisualDensity.compact,
                avatar: Icon(
                  proj.isGit ? Icons.source_outlined : Icons.folder_outlined,
                  size: 14,
                  color: _selectedProjectId == proj.projectId
                      ? c.brandAccentBright
                      : c.foregroundSubtle,
                ),
                label: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(
                    proj.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: AppType.uiXs),
                  ),
                ),
                selected: _selectedProjectId == proj.projectId,
                onSelected: (_) => setState(() {
                  _selectedProjectId = proj.projectId;
                  if (!_userToggledKind) {
                    _kind = proj.isGit ? 'worktree' : 'directory';
                  }
                  _error = null;
                }),
              ),
            ChoiceChip(
              key: const Key('create_ws_custom_path_chip'),
              visualDensity: VisualDensity.compact,
              avatar: Icon(
                Icons.create_new_folder_outlined,
                size: 14,
                color: useCustomPath ? c.brandAccentBright : c.foregroundSubtle,
              ),
              label: Text(
                s.workspaceCustomPathOption,
                style: const TextStyle(fontSize: AppType.uiXs),
              ),
              selected: useCustomPath,
              onSelected: (_) => setState(() {
                _selectedProjectId = null;
                _error = null;
              }),
            ),
          ],
        );

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: Text(s.newWorkspaceTitle),
      content: SizedBox(
        width: dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.workspaceKindLabel,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.foregroundSubtle,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        key: const Key('create_ws_kind_segmented'),
                        showSelectedIcon: false,
                        style: SegmentedButton.styleFrom(
                          minimumSize: const Size(0, 36),
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          selectedBackgroundColor: c.brandAccent.withValues(alpha: AppAlpha.faint),
                          selectedForegroundColor: c.brandAccentBright,
                          side: BorderSide(color: c.border),
                        ),
                        segments: [
                          ButtonSegment<String>(
                            value: 'directory',
                            label: Text(
                              s.workspaceKindDirectory,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ButtonSegment<String>(
                            value: 'worktree',
                            label: Text(
                              s.workspaceKindWorktree,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                        selected: {_kind},
                        onSelectionChanged: (sel) {
                          if (sel.isNotEmpty) {
                            setState(() {
                              _kind = sel.first;
                              _userToggledKind = true;
                              _error = null;
                            });
                          }
                        },
                      ),
                    ),
                    if (widget.projects.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Text(
                        s.workspaceProjectLabel,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtle,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (widget.projects.length > 6)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 132),
                          child: SingleChildScrollView(child: buildProjectChips()),
                        )
                      else
                        buildProjectChips(),
                    ],
                    if (useCustomPath) ...[
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('create_ws_path_field'),
                        controller: _pathCtrl,
                        onChanged: (_) => _clearError(),
                        decoration: InputDecoration(
                          labelText: s.workspacePathLabel,
                          hintText: s.workspacePathHint,
                        ),
                      ),
                      if (widget.recentPaths.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            for (var i = 0; i < math.min(4, widget.recentPaths.length); i++)
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                label: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 150),
                                  child: Text(
                                    workspaceLabelForCwd(
                                      widget.recentPaths[i],
                                      fallback: widget.recentPaths[i],
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: AppType.uiXs),
                                  ),
                                ),
                                onPressed: () {
                                  final p = widget.recentPaths[i];
                                  _pathCtrl.value = TextEditingValue(
                                    text: p,
                                    selection: TextSelection.collapsed(offset: p.length),
                                  );
                                  _clearError();
                                },
                              ),
                          ],
                        ),
                      ],
                    ],
                    if (_kind == 'worktree') ...[
                      const SizedBox(height: 14),
                      Text(
                        s.worktreeModeLabel,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtle,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          key: const Key('create_ws_mode_segmented'),
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            selectedBackgroundColor:
                                c.brandAccent.withValues(alpha: AppAlpha.faint),
                            selectedForegroundColor: c.brandAccentBright,
                            side: BorderSide(color: c.border),
                          ),
                          segments: [
                            ButtonSegment<String>(
                              value: 'branch-off',
                              label: Text(
                                s.worktreeModeBranchOff,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            ButtonSegment<String>(
                              value: 'checkout',
                              label: Text(
                                s.worktreeModeCheckout,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                          selected: {_mode},
                          onSelectionChanged: (sel) {
                            if (sel.isNotEmpty) {
                              setState(() {
                                _mode = sel.first;
                                _error = null;
                              });
                            }
                          },
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('create_ws_branch_field'),
                        controller: _branchCtrl,
                        onChanged: (_) => _clearError(),
                        decoration: InputDecoration(
                          labelText: s.branchNameLabel,
                          hintText: _mode == 'checkout'
                              ? s.branchNameHintCheckout
                              : s.branchNameHintBranchOff,
                        ),
                      ),
                      if (_mode == 'branch-off') ...[
                        const SizedBox(height: 10),
                        TextField(
                          key: const Key('create_ws_base_branch_field'),
                          controller: _baseBranchCtrl,
                          onChanged: (_) => _clearError(),
                          decoration: InputDecoration(
                            labelText: s.baseBranchLabel,
                            hintText: s.baseBranchHint,
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('create_ws_title_field'),
                      controller: _titleCtrl,
                      maxLength: 160,
                      onChanged: (_) => _clearError(),
                      onSubmitted: (_) => _submit(),
                      decoration: InputDecoration(
                        labelText: s.workspaceTitleLabel,
                        hintText: s.workspaceTitleOptionalHint,
                        counterText: '',
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                key: const Key('create_ws_error_text'),
                style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const Key('confirm_create_ws_btn'),
          onPressed: _submit,
          child: Text(s.create),
        ),
      ],
    );
  }
}

class _RenameWorkspaceDialog extends StatefulWidget {
  const _RenameWorkspaceDialog({
    required this.initialTitle,
    required this.strings,
  });

  final String initialTitle;
  final KiteonStrings strings;

  @override
  State<_RenameWorkspaceDialog> createState() => _RenameWorkspaceDialogState();
}

class _RenameWorkspaceDialogState extends State<_RenameWorkspaceDialog> {
  late final TextEditingController _ctrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (!isValidWorkspaceTitle(text)) {
      setState(() => _error = widget.strings.errInvalidWorkspaceTitle);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.renameWorkspaceTitle),
      content: TextField(
        key: const Key('rename_ws_field'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 160,
        decoration: InputDecoration(
          labelText: s.workspaceTitleLabel,
          errorText: _error,
          counterText: '',
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const Key('confirm_rename_ws_btn'),
          onPressed: _submit,
          child: Text(s.saveAction),
        ),
      ],
    );
  }
}
