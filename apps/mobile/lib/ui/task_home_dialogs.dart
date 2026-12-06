import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';
import 'workspace_dialogs.dart';

typedef CreateThreadDialogResult = ({
  String cwd,
  String? engineId,
  String? modelId,
  String? workspaceId,
});

Future<String?> showThreadActionsSheet(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
  final displayTitle =
      threadDisplayTitle(thread, fallback: strings.otherWorkspace);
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
          final liveThread = controller.threads
              .where((t) => t.threadId == thread.threadId)
              .firstOrNull;
          final liveTitle = liveThread != null
              ? threadDisplayTitle(liveThread, fallback: strings.otherWorkspace)
              : displayTitle;
          final canModify = controller.isConnected &&
              !controller.isBusy &&
              liveThread != null;
          final effectiveStatus = liveThread?.status ?? thread.status;
          final isUnread = effectiveStatus == 'idle' &&
              controller.isThreadUnread(thread.threadId);
          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: SingleChildScrollView(
                child: Column(
                  key: const Key('thread_actions_sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                      child: Text(
                        liveTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: AppType.uiBase,
                            fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (!controller.isConnected)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: Text(
                          strings.offlineThreadActionHint,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle),
                        ),
                      )
                    else if (liveThread == null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: Text(
                          strings.errThreadNotFound,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle),
                        ),
                      ),
                    if (isWideLayout(MediaQuery.sizeOf(listCtx).width))
                      ListTile(
                        key: const Key('thread_action_add_split'),
                        dense: true,
                        leading:
                            const Icon(Icons.vertical_split_outlined, size: 19),
                        title: Text(strings.multiPaneAddToSplitAction),
                        onTap: () => Navigator.of(sheetCtx).pop('add_split'),
                      ),
                    if (isUnread)
                      ListTile(
                        key: const Key('thread_action_mark_read'),
                        dense: true,
                        leading: Icon(Icons.mark_chat_read_outlined,
                            size: 19, color: c.success),
                        title: Text(strings.markAsReadAction),
                        onTap: () => Navigator.of(sheetCtx).pop('mark_read'),
                      ),
                    ListTile(
                      key: const Key('thread_action_rename'),
                      dense: true,
                      enabled: canModify,
                      leading: const Icon(Icons.drive_file_rename_outline,
                          size: 19),
                      title: Text(strings.renameThreadAction),
                      onTap: canModify
                          ? () => Navigator.of(sheetCtx).pop('rename')
                          : null,
                    ),
                    ListTile(
                      key: const Key('thread_action_copy_id'),
                      dense: true,
                      leading: const Icon(Icons.copy_outlined, size: 19),
                      title: Text(strings.copyThreadIdAction),
                      onTap: () => Navigator.of(sheetCtx).pop('copy_id'),
                    ),
                    ListTile(
                      key: const Key('thread_action_delete'),
                      dense: true,
                      enabled: canModify,
                      leading: Icon(
                          controller.usesArchiveDeleteSemanticsFor(thread)
                              ? Icons.archive_outlined
                              : Icons.delete_outline,
                          size: 19,
                          color: canModify
                              ? (controller
                                      .usesArchiveDeleteSemanticsFor(thread)
                                  ? c.foregroundSubtle
                                  : c.destructive)
                              : null),
                      title: Text(
                        controller.usesArchiveDeleteSemanticsFor(thread)
                            ? strings.archiveThreadAction
                            : strings.deleteThreadAction,
                        style: TextStyle(
                            color: canModify
                                ? (controller
                                        .usesArchiveDeleteSemanticsFor(thread)
                                    ? c.foreground
                                    : c.destructive)
                                : null),
                      ),
                      onTap: canModify
                          ? () => Navigator.of(sheetCtx).pop('delete')
                          : null,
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

Future<String?> showRenameThreadDialog(
  BuildContext context, {
  required String initialTitle,
  required KiteonStrings strings,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) =>
        RenameThreadDialog(initialTitle: initialTitle, strings: strings),
  );
}

Future<bool?> showDeleteThreadConfirmDialog(
  BuildContext context, {
  required String displayTitle,
  required bool isActive,
  required bool isArchive,
  required KiteonStrings strings,
}) {
  return showDialog<bool>(
    context: context,
    builder: (dlgCtx) {
      final dc = dlgCtx.colors;
      return AlertDialog(
        title: Text(isArchive
            ? strings.archiveThreadConfirmTitle
            : strings.deleteThreadConfirmTitle),
        content: Text(isArchive
            ? strings.archiveThreadConfirmBody(displayTitle, isActive: isActive)
            : strings.deleteThreadConfirmBody(displayTitle,
                isActive: isActive)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            key: const Key('confirm_delete_thread_btn'),
            style: FilledButton.styleFrom(
              backgroundColor: isArchive ? dc.brandAccent : dc.destructive,
              foregroundColor: isArchive
                  ? dc.onBrandAccent
                  : (Theme.of(dlgCtx).brightness == Brightness.dark
                      ? dc.onBrand
                      : Colors.white),
            ),
            onPressed: () => Navigator.of(dlgCtx).pop(true),
            child: Text(isArchive ? strings.archiveAction : strings.deleteAction),
          ),
        ],
      );
    },
  );
}

Future<CreateThreadDialogResult?> showCreateThreadDialog(
  BuildContext context, {
  required SessionController controller,
  required KiteonStrings strings,
  List<String> recentWorkspaces = const [],
  WorkspaceDescriptor? lockedWorkspace,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showDialog<CreateThreadDialogResult>(
    context: context,
    builder: (_) => CreateThreadDialog(
      controller: controller,
      strings: strings,
      recentWorkspaces: recentWorkspaces,
      lockedWorkspace: lockedWorkspace,
    ),
  );
}

Future<void> runCreateThreadFlow(
  BuildContext context, {
  required SessionController controller,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
  WorkspaceDescriptor? lockedWorkspace,
  VoidCallback? onBeforeCreate,
}) async {
  final result = await showCreateThreadDialog(
    context,
    controller: controller,
    strings: strings,
    recentWorkspaces: controller.recentWorkspaces,
    lockedWorkspace: lockedWorkspace,
  );
  if (!context.mounted) return;
  if (result != null && result.cwd.isNotEmpty) {
    onBeforeCreate?.call();
    final ok = await controller.createThread(
      result.cwd,
      engineId: result.engineId,
      modelId: result.modelId,
      workspaceId: result.workspaceId,
    );
    if (ok && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.removeCurrentSnackBar();
    } else if (!ok && context.mounted) {
      final err = controller.lastError?.trim();
      onNotice(
        (err != null && err.isNotEmpty)
            ? formatUserFriendlyError(err, strings)
            : strings.createThreadFailedError,
      );
    }
  }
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
  if (action == 'copy_path') {
    unawaited(
      Clipboard.setData(ClipboardData(text: liveWorkspace.cwd))
          .catchError((Object _) {}),
    );
    onNotice(strings.workspacePathCopied);
    return;
  }
  if (action == 'new_tab') {
    await runCreateThreadFlow(
      context,
      controller: controller,
      strings: strings,
      onNotice: onNotice,
      lockedWorkspace: liveWorkspace,
    );
  } else if (action == 'rename') {
    await runRenameWorkspaceFlow(
      context,
      controller: controller,
      workspace: liveWorkspace,
      strings: strings,
      onNotice: onNotice,
    );
  } else if (action == 'archive') {
    await runArchiveWorkspaceFlow(
      context,
      controller: controller,
      workspace: liveWorkspace,
      strings: strings,
      onNotice: onNotice,
    );
  }
}

Future<void> runRenameThreadFlow(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  final displayTitle =
      threadDisplayTitle(thread, fallback: strings.otherWorkspace);
  final newTitle = await showRenameThreadDialog(
    context,
    initialTitle: displayTitle,
    strings: strings,
  );
  if (!context.mounted || newTitle == null || newTitle.trim().isEmpty) return;
  final ok = await controller.renameThread(thread.threadId, newTitle.trim());
  if (ok && context.mounted) {
    onNotice(strings.threadRenamedNotice);
  }
}

Future<void> runDeleteThreadFlow(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  final displayTitle =
      threadDisplayTitle(thread, fallback: strings.otherWorkspace);
  final isActive =
      thread.status == 'running' || thread.status == 'waiting_permission';
  final isArchive = controller.usesArchiveDeleteSemanticsFor(thread);
  final confirmed = await showDeleteThreadConfirmDialog(
    context,
    displayTitle: displayTitle,
    isActive: isActive,
    isArchive: isArchive,
    strings: strings,
  );
  if (!context.mounted || confirmed != true) return;
  final ok = await controller.deleteThread(thread.threadId);
  if (ok && context.mounted) {
    onNotice(
        isArchive ? strings.threadArchivedNotice : strings.threadDeletedNotice);
  }
}

Future<void> runThreadActionsFlow(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
  required ValueChanged<String> onAddToSplitPane,
}) async {
  final action = await showThreadActionsSheet(
    context,
    controller: controller,
    thread: thread,
    strings: strings,
  );
  if (!context.mounted || action == null) return;

  if (action == 'add_split') {
    onAddToSplitPane(thread.threadId);
    return;
  }
  if (action == 'mark_read') {
    controller.markThreadRead(thread.threadId);
    onNotice(strings.threadMarkedReadNotice);
    return;
  }
  if (action == 'copy_id') {
    unawaited(Clipboard.setData(ClipboardData(text: thread.threadId))
        .catchError((Object _) {}));
    onNotice(strings.threadIdCopied);
    return;
  }
  if (action == 'rename') {
    await runRenameThreadFlow(
      context,
      controller: controller,
      thread: thread,
      strings: strings,
      onNotice: onNotice,
    );
  } else if (action == 'delete') {
    await runDeleteThreadFlow(
      context,
      controller: controller,
      thread: thread,
      strings: strings,
      onNotice: onNotice,
    );
  }
}

class RenameThreadDialog extends StatefulWidget {
  const RenameThreadDialog({
    super.key,
    required this.initialTitle,
    required this.strings,
  });

  final String initialTitle;
  final KiteonStrings strings;

  @override
  State<RenameThreadDialog> createState() => _RenameThreadDialogState();
}

class _RenameThreadDialogState extends State<RenameThreadDialog> {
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
    if (text.isEmpty ||
        text.length > 160 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      setState(() => _error = widget.strings.errInvalidThreadTitle);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.renameThreadTitle),
      content: TextField(
        key: const Key('rename_thread_field'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 160,
        decoration: InputDecoration(
          labelText: s.threadTitleLabel,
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
            child: Text(s.cancel)),
        FilledButton(
          key: const Key('confirm_rename_thread_btn'),
          onPressed: _submit,
          child: Text(s.saveAction),
        ),
      ],
    );
  }
}

class CreateThreadDialog extends StatefulWidget {
  const CreateThreadDialog({
    super.key,
    required this.controller,
    required this.strings,
    this.recentWorkspaces = const [],
    this.lockedWorkspace,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final List<String> recentWorkspaces;
  final WorkspaceDescriptor? lockedWorkspace;

  @override
  State<CreateThreadDialog> createState() => _CreateThreadDialogState();
}

class _CreateThreadDialogState extends State<CreateThreadDialog> {
  final TextEditingController _cwdController = TextEditingController();
  final TextEditingController _modelFilterController = TextEditingController();
  String _modelFilter = '';
  String? _selectedEngineId;
  final Map<String, String?> _selectedModelByEngine = {};
  bool _refreshingModels = false;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    if (widget.lockedWorkspace != null) {
      _cwdController.text = widget.lockedWorkspace!.cwd;
    }
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = widget.lockedWorkspace?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    if (engines.isNotEmpty) {
      final preferredDefault = widget.controller.defaultEngineId;
      _selectedEngineId = (preferredDefault != null &&
              engines.any((e) => e.id == preferredDefault))
          ? preferredDefault
          : (engines.where((e) => e.isDefault).firstOrNull?.id ??
              engines.first.id);
      for (final eng in engines) {
        _selectedModelByEngine[eng.id] = eng.preferredModelId;
      }
    }
  }

  @override
  void dispose() {
    _cwdController.dispose();
    _modelFilterController.dispose();
    super.dispose();
  }

  EngineDescriptor? _resolveActiveEngine(List<EngineDescriptor> engines) {
    if (engines.isEmpty) return null;
    if (_selectedEngineId != null) {
      final exact = engines.where((e) => e.id == _selectedEngineId).firstOrNull;
      if (exact != null) return exact;
    }
    final defaultId = widget.controller.defaultEngineId;
    if (defaultId != null) {
      final byDefault = engines.where((e) => e.id == defaultId).firstOrNull;
      if (byDefault != null) return byDefault;
    }
    return engines.where((e) => e.isDefault).firstOrNull ?? engines.first;
  }

  String? _effectiveModelFor(EngineDescriptor? eng) {
    if (eng == null) return null;
    final chosen = _selectedModelByEngine[eng.id];
    if (chosen != null &&
        (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller
          .probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines
          .where((e) => e.id == engineId)
          .firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null ||
            (refreshed.models.isNotEmpty &&
                !refreshed.models.any((m) => m.value == cur))) {
          _selectedModelByEngine[engineId] = refreshed.preferredModelId;
        }
      }
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  void _submit() {
    final s = widget.strings;
    if (widget.controller.isBusy) {
      setState(() => _validationError = s.operationInProgressError);
      return;
    }
    final locked = widget.lockedWorkspace;
    final cwd = locked != null ? locked.cwd.trim() : _cwdController.text.trim();
    if (cwd.isEmpty) {
      setState(() => _validationError = s.emptyWorkspacePathError);
      return;
    }
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = locked?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    final activeEng = _resolveActiveEngine(engines);
    Navigator.pop<CreateThreadDialogResult>(
      context,
      (
        cwd: cwd,
        engineId: activeEng?.id ?? _selectedEngineId,
        modelId: _effectiveModelFor(activeEng),
        workspaceId: locked?.workspaceId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final locked = widget.lockedWorkspace;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final allEngines = widget.controller.availableEngines;
        final lockedConnectorId = locked?.connectorId;
        final engines = (lockedConnectorId != null &&
                lockedConnectorId.isNotEmpty)
            ? allEngines
                .where((e) => e.connectorId == lockedConnectorId)
                .toList(growable: false)
            : allEngines;
        final isMultiConnector = widget.controller.isMultiConnector;
        final activeEng = _resolveActiveEngine(engines);
        final effectiveModelId = _effectiveModelFor(activeEng);
        final dialogWidth = math.min(
            480.0, math.max(240.0, MediaQuery.sizeOf(context).width - 80.0));
        final activeModels = activeEng?.models ?? const <ConfigOptionValue>[];
        final showModelFilter = activeModels.length > 8;
        final filterNeedle =
            showModelFilter ? _modelFilter.trim().toLowerCase() : '';
        final filteredModels = filterNeedle.isEmpty
            ? activeModels
            : activeModels
                .where(
                  (m) =>
                      m.name.toLowerCase().contains(filterNeedle) ||
                      m.value.toLowerCase().contains(filterNeedle),
                )
                .toList(growable: false);

        return AlertDialog(
          title: Text(locked != null ? s.newTabAction : s.newThread),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (locked != null)
                    Container(
                      key: const Key('locked_workspace_banner'),
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: c.border),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            locked.isWorktree
                                ? Icons.account_tree_outlined
                                : Icons.folder_outlined,
                            size: 16,
                            color: c.foregroundSubtle,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  locked.projectName != null &&
                                          locked.projectName!.isNotEmpty
                                      ? '${locked.projectName} / ${locked.title}'
                                      : locked.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600,
                                    color: c.foreground,
                                  ),
                                ),
                                Text(
                                  locked.cwd,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    TextField(
                      key: const Key('new_thread_cwd_field'),
                      controller: _cwdController,
                      decoration: InputDecoration(
                        labelText: s.workspacePathLabel,
                        hintText: s.workspacePathHint,
                        errorText: _validationError,
                      ),
                      autofocus: false,
                      onChanged: (_) {
                        if (_validationError != null) {
                          setState(() => _validationError = null);
                        }
                      },
                      onSubmitted: (_) => _submit(),
                    ),
                    if (widget.recentWorkspaces.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        s.recentWorkspacesLabel,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtle,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (var i = 0;
                              i < widget.recentWorkspaces.length;
                              i++)
                            Tooltip(
                              message: widget.recentWorkspaces[i],
                              child: ActionChip(
                                key: Key('recent_ws_chip_$i'),
                                visualDensity: VisualDensity.compact,
                                avatar: Icon(Icons.folder_outlined,
                                    size: 14, color: c.foregroundSubtle),
                                label: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 160),
                                  child: Text(
                                    workspaceLabelForCwd(
                                      widget.recentWorkspaces[i],
                                      fallback: widget.recentWorkspaces[i],
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        const TextStyle(fontSize: AppType.uiXs),
                                  ),
                                ),
                                onPressed: () {
                                  final ws = widget.recentWorkspaces[i];
                                  if (_validationError != null) {
                                    setState(() => _validationError = null);
                                  }
                                  _cwdController.value = TextEditingValue(
                                    text: ws,
                                    selection: TextSelection.collapsed(
                                        offset: ws.length),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
                  ],
                  if (locked != null && _validationError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _validationError!,
                      key: const Key('new_thread_validation_error'),
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.destructive,
                      ),
                    ),
                  ],
                  if (engines.length >= 2) ...[
                    const SizedBox(height: 14),
                    Text(
                      s.engineLabel,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.foregroundSubtle,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: engines.map((eng) {
                        final selected = activeEng?.id == eng.id;
                        return ChoiceChip(
                          key: Key('new_thread_engine_${eng.id}'),
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 210),
                            child: Text(
                              isMultiConnector &&
                                      (eng.connectorName?.isNotEmpty == true ||
                                          eng.connectorId?.isNotEmpty == true)
                                  ? '${eng.name} · ${eng.connectorName ?? eng.connectorId}'
                                  : (eng.isDefault
                                      ? '${eng.id} (${s.defaultEngineTag})'
                                      : eng.id),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontFamily: 'monospace',
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          selected: selected,
                          onSelected: (_) {
                            _modelFilterController.clear();
                            setState(() {
                              _selectedEngineId = eng.id;
                              _modelFilter = '';
                              _selectedModelByEngine.putIfAbsent(
                                  eng.id, () => eng.preferredModelId);
                            });
                          },
                        );
                      }).toList(growable: false),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeEng.verificationTier != null ||
                          activeEng.capabilities?.supportsImages == false)) ...[
                    SizedBox(height: engines.length >= 2 ? 6 : 10),
                    Text(
                      [
                        if (activeEng.verificationTier != null)
                          s.verificationTierLabel(activeEng.verificationTier!),
                        if (activeEng.capabilities?.supportsImages == false)
                          s.engineTextOnlyTag,
                      ].join(' · '),
                      key: const Key('new_thread_engine_meta_hint'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foregroundSubtlest,
                      ),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeModels.isNotEmpty || engines.length >= 2)) ...[
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            s.modelLabel,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w600,
                              color: c.foregroundSubtle,
                            ),
                          ),
                        ),
                        if (widget.controller.isConnected)
                          SizedBox(
                            width: 28,
                            height: 28,
                            child: _refreshingModels
                                ? Padding(
                                    padding: const EdgeInsets.all(6),
                                    child: CircularProgressIndicator(
                                        strokeWidth: 1.5,
                                        color: c.brandAccentBright),
                                  )
                                : IconButton(
                                    key: const Key(
                                        'new_thread_refresh_models_btn'),
                                    padding: EdgeInsets.zero,
                                    visualDensity: VisualDensity.compact,
                                    tooltip: s.refreshModelsTooltip,
                                    icon: Icon(Icons.refresh,
                                        size: 15, color: c.foregroundSubtle),
                                    onPressed: () => unawaited(
                                        _refreshModelsFor(activeEng.id)),
                                  ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (showModelFilter) ...[
                      TextField(
                        key: const Key('new_thread_model_filter_field'),
                        controller: _modelFilterController,
                        onChanged: (v) => setState(() => _modelFilter = v),
                        style: const TextStyle(fontSize: AppType.uiCaption),
                        decoration: InputDecoration(
                          hintText: s.filterModelsHint,
                          isDense: true,
                          prefixIcon: Icon(Icons.search,
                              size: 16, color: c.foregroundSubtlest),
                          prefixIconConstraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          suffixIcon: _modelFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: s.close,
                                  icon: Icon(Icons.close,
                                      size: 15, color: c.foregroundSubtlest),
                                  onPressed: () {
                                    _modelFilterController.clear();
                                    setState(() => _modelFilter = '');
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (activeModels.isNotEmpty)
                      filteredModels.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Text(
                                s.noMatchingModels,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest),
                              ),
                            )
                          : ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 180),
                              child: SingleChildScrollView(
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: filteredModels.map((m) {
                                    final selected =
                                        effectiveModelId == m.value;
                                    final isLast =
                                        activeEng.lastModelId == m.value;
                                    return ChoiceChip(
                                      key: Key('new_thread_model_${m.value}'),
                                      visualDensity: VisualDensity.compact,
                                      label: ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 220),
                                        child: Text(
                                          isLast
                                              ? '${m.name} · ${s.lastUsedModelTag}'
                                              : m.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontWeight: selected
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      selected: selected,
                                      onSelected: (_) {
                                        setState(() => _selectedModelByEngine[
                                            activeEng.id] = m.value);
                                      },
                                    );
                                  }).toList(growable: false),
                                ),
                              ),
                            )
                    else
                      Text(
                        s.engineDefaultModelFallback,
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
                      ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context), child: Text(s.cancel)),
            FilledButton(
              key: const Key('confirm_create_thread_btn'),
              onPressed: _submit,
              child: Text(s.create),
            ),
          ],
        );
      },
    );
  }
}
