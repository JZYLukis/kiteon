import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/workspace_dialogs.dart';

class _HierarchyFakeClient extends KiteonClient {
  _HierarchyFakeClient(super.options);

  bool _connected = false;
  int _nextTab = 1;
  int _nextWs = 1;
  final List<String> createdThreadWorkspaceIds = [];
  final List<String> createdWorkspacesLog = [];
  final List<String> renamedWorkspacesLog = [];
  final List<String> archivedWorkspacesLog = [];

  final StreamController<EventRecord> _ev = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<WorkspaceDirectorySnapshot> _wsUpd =
      StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final StreamController<KiteonConnectionState> _st =
      StreamController<KiteonConnectionState>.broadcast();

  final List<ProjectDescriptor> _projects = [
    const ProjectDescriptor(
      projectId: 'proj_alpha',
      name: 'Alpha Repo',
      rootPath: '/workspace/alpha',
      kind: 'git',
    ),
    const ProjectDescriptor(
      projectId: 'proj_empty',
      name: 'Beta Empty Project',
      rootPath: '/workspace/beta',
      kind: 'git',
    ),
  ];

  final List<WorkspaceDescriptor> _workspaces = [
    const WorkspaceDescriptor(
      workspaceId: 'ws_main',
      title: 'main',
      cwd: '/workspace/alpha',
      projectId: 'proj_alpha',
      projectName: 'Alpha Repo',
      kind: 'directory',
      branch: 'main',
      pinned: true,
      updatedAt: 1763000000000,
    ),
    const WorkspaceDescriptor(
      workspaceId: 'ws_wt_empty',
      title: 'feat/empty-wt',
      cwd: '/worktrees/alpha-empty',
      projectId: 'proj_alpha',
      projectName: 'Alpha Repo',
      kind: 'worktree',
      branch: 'feat/empty-wt',
      updatedAt: 1762900000000,
    ),
  ];

  final List<ThreadSummary> _threads = [
    const ThreadSummary(
      threadId: 'tab_idle',
      title: 'Refactor API client',
      cwd: '/workspace/alpha',
      activeSegmentId: 's1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
      projectId: 'proj_alpha',
      projectName: 'Alpha Repo',
      workspaceId: 'ws_main',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
    ),
    const ThreadSummary(
      threadId: 'tab_running',
      title: 'Run integration suite',
      cwd: '/workspace/alpha',
      activeSegmentId: 's2',
      activeEngineId: 'codex',
      status: 'running',
      latestSeq: 3,
      createdAt: 1763000000000,
      updatedAt: 1763000100000,
      projectId: 'proj_alpha',
      projectName: 'Alpha Repo',
      workspaceId: 'ws_main',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
    ),
  ];

  void emitRemoteThread(ThreadSummary thread) {
    _threads.add(thread);
    _upd.add(thread);
  }

  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _wsUpd.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_paseo_ui',
      daemonName: 'Paseo Desktop',
      paired: true,
    );
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'claude', name: 'Claude', isDefault: true),
          EngineDescriptor(id: 'codex', name: 'Codex'),
        ],
        defaultEngineId: 'claude',
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(_threads);

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async => WorkspaceDirectorySnapshot(
        supported: true,
        projects: List.unmodifiable(_projects),
        workspaces: List.unmodifiable(_workspaces),
      );

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    if (workspaceId != null) createdThreadWorkspaceIds.add(workspaceId);
    final ws = workspaceId != null
        ? _workspaces.where((w) => w.workspaceId == workspaceId).firstOrNull
        : null;
    final created = ThreadSummary(
      threadId: 'tab_new_${_nextTab++}',
      title: title ?? 'New Workspace Tab',
      cwd: cwd,
      activeSegmentId: 'seg_new',
      activeEngineId: engineId ?? 'claude',
      status: 'idle',
      latestSeq: 0,
      createdAt: 1763000500000,
      updatedAt: 1763000500000,
      projectId: ws?.projectId,
      projectName: ws?.projectName,
      workspaceId: workspaceId,
      workspaceTitle: ws?.title,
      workspaceKind: ws?.kind,
      branch: ws?.branch,
    );
    _threads.add(created);
    return created;
  }

  @override
  Future<WorkspaceDescriptor> createWorkspace({
    required String kind,
    String? path,
    String? projectId,
    String? title,
    String? mode,
    String? branchName,
    String? baseBranch,
  }) async {
    createdWorkspacesLog.add('$kind:${projectId ?? path}:${mode ?? ''}:${branchName ?? ''}');
    final proj = _projects.where((p) => p.projectId == projectId).firstOrNull;
    final ws = WorkspaceDescriptor(
      workspaceId: 'ws_created_${_nextWs++}',
      title: title ?? branchName ?? 'Created Workspace',
      cwd: path ?? '/worktrees/created_$_nextWs',
      projectId: projectId ?? 'proj_alpha',
      projectName: proj?.name ?? 'Alpha Repo',
      kind: kind,
      branch: branchName,
      updatedAt: 1763000600000,
    );
    _workspaces.add(ws);
    return ws;
  }

  @override
  Future<WorkspaceDescriptor> renameWorkspace({
    required String workspaceId,
    required String title,
  }) async {
    renamedWorkspacesLog.add('$workspaceId:$title');
    final idx = _workspaces.indexWhere((w) => w.workspaceId == workspaceId);
    final updated = _workspaces[idx].copyWith(title: title);
    _workspaces[idx] = updated;
    return updated;
  }

  @override
  Future<void> archiveWorkspace(String workspaceId) async {
    archivedWorkspacesLog.add(workspaceId);
    _workspaces.removeWhere((w) => w.workspaceId == workspaceId);
    _threads.removeWhere((t) => t.workspaceId == workspaceId);
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    final t = _threads.firstWhere((x) => x.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: const [],
      latestSeq: t.latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {}

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _wsUpd.close();
    await _st.close();
    await super.dispose();
  }
}

Future<void> _pumpFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 260));
}

Future<({SessionController controller, _HierarchyFakeClient client})> _bootHierarchyController() async {
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  final pub = toBase64Url(randomBytes(32));
  final host = HostProfile(
    daemonId: 'd_paseo_ui',
    daemonName: 'Paseo Desktop',
    url: 'ws://127.0.0.1:47821/ws',
    daemonIdentityPub: pub,
    addedAt: 1,
  );
  await hostStore.saveHost(host);
  late _HierarchyFakeClient client;
  final controller = SessionController(
    hostStore: hostStore,
    clientFactory: (opts) {
      client = _HierarchyFakeClient(opts);
      return client;
    },
  );
  await controller.initialize(autoConnect: false);
  await controller.connectSavedHost(host);
  return (controller: controller, client: client);
}

void main() {
  test('buildTaskHomeItems builds 2-level Project -> Workspace tree, preserves empty projects/workspaces, search & ACP fallback',
      () {
    const projects = [
      ProjectDescriptor(projectId: 'p1', name: 'Alpha', rootPath: '/workspace/alpha', kind: 'git'),
      ProjectDescriptor(projectId: 'p2', name: 'EmptyProj', rootPath: '/workspace/empty', kind: 'git'),
    ];
    const workspaces = [
      WorkspaceDescriptor(
        workspaceId: 'w_recent',
        title: 'feat/recent',
        cwd: '/worktrees/recent',
        projectId: 'p1',
        projectName: 'Alpha',
        kind: 'worktree',
        branch: 'feat/recent',
        updatedAt: 500,
      ),
      WorkspaceDescriptor(
        workspaceId: 'w_pinned',
        title: 'main',
        cwd: '/workspace/alpha',
        projectId: 'p1',
        projectName: 'Alpha',
        kind: 'directory',
        branch: 'main',
        pinned: true,
        updatedAt: 100,
      ),
    ];
    const threads = [
      ThreadSummary(
        threadId: 't1',
        title: 'Fix login OAuth',
        cwd: '/worktrees/recent',
        activeSegmentId: 's1',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 1,
        createdAt: 10,
        updatedAt: 600,
        projectId: 'p1',
        projectName: 'Alpha',
        workspaceId: 'w_recent',
        workspaceTitle: 'feat/recent',
        workspaceKind: 'worktree',
        branch: 'feat/recent',
      ),
      ThreadSummary(
        threadId: 't_orphan',
        title: 'Standalone ACP chat',
        cwd: '/workspace/other',
        activeSegmentId: 's2',
        activeEngineId: 'agy',
        status: 'idle',
        latestSeq: 1,
        createdAt: 10,
        updatedAt: 50,
      ),
    ];

    final items = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      workspaceHierarchySupported: true,
      projects: projects,
      workspaces: workspaces,
    );

    // Project Alpha -> Pinned workspace 'main' first -> 'feat/recent' -> EmptyProj -> Standalone Threads group
    expect(items[0].kind, equals(TaskHomeItemKind.project));
    expect(items[0].project?.projectId, equals('p1'));
    expect(items[1].kind, equals(TaskHomeItemKind.workspace));
    expect(items[1].workspace?.workspaceId, equals('w_pinned'));
    expect(items[1].count, equals(0)); // empty workspace shown cleanly!
    expect(items[2].kind, equals(TaskHomeItemKind.workspace));
    expect(items[2].workspace?.workspaceId, equals('w_recent'));
    expect(items[2].count, equals(1));
    expect(items.any((i) => i.kind == TaskHomeItemKind.project && i.project?.projectId == 'p2'), isTrue);
    expect(items.any((i) => i.kind == TaskHomeItemKind.thread && i.thread?.threadId == 't_orphan'), isTrue);

    // Search matches nested tab title inside workspace
    final searched = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      workspaceHierarchySupported: true,
      projects: projects,
      workspaces: workspaces,
      query: 'oauth',
    );
    expect(searched.where((i) => i.kind == TaskHomeItemKind.workspace).single.workspace?.workspaceId, equals('w_recent'));

    // Native ACP fallback (workspaceHierarchySupported: false) uses legacy cwd grouping
    final legacy = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      workspaceHierarchySupported: false,
      projects: projects,
      workspaces: workspaces,
    );
    expect(legacy.any((i) => i.kind == TaskHomeItemKind.project), isFalse);
    expect(legacy.any((i) => i.kind == TaskHomeItemKind.workspace), isFalse);
    expect(legacy.where((i) => i.kind == TaskHomeItemKind.group).length, equals(2));
  });

  test('isValidGitBranchRef mirrors protocol validation rules', () {
    expect(isValidGitBranchRef('feat/mobile-tabs'), isTrue);
    expect(isValidGitBranchRef('origin/main'), isTrue);
    expect(isValidGitBranchRef(''), isFalse);
    expect(isValidGitBranchRef('@'), isFalse);
    expect(isValidGitBranchRef('-c'), isFalse);
    expect(isValidGitBranchRef('feat..bad'), isFalse);
    expect(isValidGitBranchRef('feat/.hidden'), isFalse);
    expect(isValidGitBranchRef('feat/foo.lock/bar'), isFalse);
    expect(isValidGitBranchRef('feat/end.lock'), isFalse);
    expect(isValidGitBranchRef('has space'), isFalse);
  });

  testWidgets(
    'Narrow Task Home Project->Workspace tree, default-collapsed Tab dropdown, Empty Workspace & CRUD dialogs',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final boot = await _bootHierarchyController();
      final ctrl = boot.controller;
      final client = boot.client;
      addTearDown(ctrl.dispose);

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);

      await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
      await _pumpFrames(tester);

      // Switch Task Home to Workspaces mode -> shows Project headers & Workspace cards (including empty workspace)
      await tester.tap(find.byKey(const Key('task_mode_workspaces')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('project_group_proj_alpha')), findsOneWidget);
      expect(find.byKey(const Key('project_group_proj_empty')), findsOneWidget);
      expect(find.byKey(const Key('workspace_row_ws_main')), findsOneWidget);
      expect(find.byKey(const Key('workspace_row_ws_wt_empty')), findsOneWidget);
      expect(find.byKey(const Key('create_workspace_btn')), findsOneWidget);

      // Tap workspace with 2 tabs -> opens highest-priority running tab; Tab dropdown is COLLAPSED by default!
      await tester.tap(find.byKey(const Key('workspace_row_ws_main')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(ctrl.selectedThreadId, equals('tab_running'));
      expect(find.byKey(const Key('workspace_tab_dropdown_trigger')), findsOneWidget);
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);

      // Open Tab dropdown -> switch to sibling idle tab -> auto-collapses & shows sibling running dot on header!
      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsOneWidget);
      expect(find.byKey(const Key('workspace_tab_item_tab_idle')), findsOneWidget);
      expect(find.byKey(const Key('workspace_tab_item_tab_running')), findsOneWidget);

      await tester.tap(find.byKey(const Key('workspace_tab_item_tab_idle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(ctrl.selectedThreadId, equals('tab_idle'));
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);
      expect(find.byKey(const Key('sibling_tab_running_indicator')), findsOneWidget);

      // Open dropdown -> tap "+ New Tab" -> locked workspace dialog -> creates tab bound to ws_main!
      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('workspace_dropdown_new_tab_btn')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('locked_workspace_banner')), findsOneWidget);
      expect(find.byKey(const Key('new_thread_cwd_field')), findsNothing);
      await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(client.createdThreadWorkspaceIds, contains('ws_main'));

      // Back to Task Home -> open empty workspace -> shows EmptyWorkspaceView + 1-tap "+ New Tab"
      await tester.tap(find.byKey(const Key('back_to_threads_btn')));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const Key('workspace_row_ws_wt_empty')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('empty_workspace_view')), findsOneWidget);
      expect(find.byKey(const Key('empty_workspace_new_tab_btn')), findsOneWidget);

      // Rename empty workspace inline
      await tester.tap(find.byKey(const Key('empty_workspace_rename_btn')));
      await _pumpFrames(tester);
      await tester.enterText(find.byKey(const Key('rename_ws_field')), 'Renamed Empty WT');
      await tester.tap(find.byKey(const Key('confirm_rename_ws_btn')));
      await _pumpFrames(tester);
      expect(client.renamedWorkspacesLog, contains('ws_wt_empty:Renamed Empty WT'));

      // Archive empty workspace -> confirms & returns cleanly to Task Home
      await tester.tap(find.byKey(const Key('empty_workspace_archive_btn')));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const Key('confirm_archive_ws_btn')));
      await _pumpFrames(tester);
      expect(client.archivedWorkspacesLog, contains('ws_wt_empty'));
      expect(find.byKey(const Key('narrow_thread_list')), findsOneWidget);

      // Create new worktree workspace via per-project '+' button (validates invalid branch first)
      await tester.tap(find.byKey(const Key('project_add_ws_proj_alpha')));
      await _pumpFrames(tester);
      await tester.enterText(find.byKey(const Key('create_ws_branch_field')), '-bad..branch');
      await tester.tap(find.byKey(const Key('confirm_create_ws_btn')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('create_ws_error_text')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('create_ws_branch_field')), 'feat/clean-ui');
      await tester.enterText(find.byKey(const Key('create_ws_title_field')), 'Clean UI WT');
      await tester.tap(find.byKey(const Key('confirm_create_ws_btn')));
      await _pumpFrames(tester);
      expect(client.createdWorkspacesLog, contains('worktree:proj_alpha:branch-off:feat/clean-ui'));
      expect(find.byKey(const Key('empty_workspace_view')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wide dual-pane (760dp) and tight narrow 320x568 @ 2.0x text scale EN/ZH render with zero overflow',
    (tester) async {
      final boot = await _bootHierarchyController();
      final ctrl = boot.controller;
      addTearDown(ctrl.dispose);

      // 1. Wide dual-pane (>= 600dp)
      tester.view.physicalSize = const Size(760, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(KiteonApp(controller: ctrl));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const Key('task_mode_workspaces')));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const Key('workspace_row_ws_wt_empty')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
      expect(find.byKey(const Key('empty_workspace_view')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Ultra-tight 320x568 @ 2.0x text scale in ZH with Tab dropdown expanded
      await ctrl.selectWorkspace('ws_main');
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      final prefs = UiPrefsController(
        InMemoryBlobStore(),
        initialLocale: const Locale('zh', 'CN'),
      );
      addTearDown(prefs.dispose);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 568),
            textScaler: TextScaler.linear(2.0),
          ),
          child: KiteonApp(controller: ctrl, uiPrefs: prefs),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Dismiss dropdown via scrim tap
      await tester.tapAt(const Offset(160, 540));
      await tester.pump();
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Batch 3 audit review regressions: Android Back dismisses Tab dropdown first, tight 360x260 @ 2.0x IME & 600dp sidebar zero overflow, actions sheet scroll & remote tab auto-focus',
    (tester) async {
      final boot = await _bootHierarchyController();
      final ctrl = boot.controller;
      final client = boot.client;
      addTearDown(ctrl.dispose);

      // P3-9: isValidGitBranchRef rejects pre-trim control chars and oversized input
      expect(isValidGitBranchRef('\nmain'), isFalse);
      expect(isValidGitBranchRef('a' * 201), isFalse);

      // P3-9: buildTaskHomeItems deduplicates duplicate workspaceIds
      final dedupItems = buildTaskHomeItems(
        threads: const [],
        mode: TaskHomeMode.workspaces,
        otherWorkspaceLabel: 'Other',
        workspaceHierarchySupported: true,
        projects: const [
          ProjectDescriptor(projectId: 'p1', name: 'Repo', rootPath: '/workspace/r', kind: 'git'),
        ],
        workspaces: const [
          WorkspaceDescriptor(workspaceId: 'dup_w', title: 'main', cwd: '/workspace/r', projectId: 'p1', kind: 'directory'),
          WorkspaceDescriptor(workspaceId: 'dup_w', title: 'main', cwd: '/workspace/r', projectId: 'p1', kind: 'directory'),
        ],
      );
      expect(dedupItems.where((i) => i.kind == TaskHomeItemKind.workspace).length, equals(1));

      final prefs = UiPrefsController(
        InMemoryBlobStore(),
        initialLocale: const Locale('zh', 'CN'),
      );
      addTearDown(prefs.dispose);

      // 1. P2-1 (Narrow): Android Back collapses open Tab dropdown WITHOUT leaving conversation
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
      await _pumpFrames(tester);
      await ctrl.selectWorkspace('ws_main');
      await _pumpFrames(tester);

      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await _pumpFrames(tester);
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);
      expect(ctrl.selectedThreadId, isNotNull); // Still inside conversation!

      // Second Back returns to Task Home cleanly
      await tester.binding.handlePopRoute();
      await _pumpFrames(tester);
      expect(ctrl.selectedThreadId, isNull);
      expect(find.byKey(const Key('narrow_thread_list')), findsOneWidget);

      // 2. P2-2 & P2-4: Ultra-tight 360x260 @ 2.0x ZH with Tab dropdown AND actions sheet -> zero overflow
      await ctrl.selectWorkspace('ws_main');
      tester.view.physicalSize = const Size(360, 260);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 260),
            textScaler: TextScaler.linear(2.0),
          ),
          child: KiteonApp(controller: ctrl, uiPrefs: prefs),
        ),
      );
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsOneWidget);
      expect(find.byKey(const Key('workspace_dropdown_new_tab_btn')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Back closes dropdown cleanly
      await tester.binding.handlePopRoute();
      await _pumpFrames(tester);
      expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);

      // 3. P2-3: 600dp dual-pane compact sidebar @ 2.0x ZH + long-press workspace actions sheet -> zero overflow
      tester.view.physicalSize = const Size(600, 320);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(600, 320),
            textScaler: TextScaler.linear(2.0),
          ),
          child: KiteonApp(controller: ctrl, uiPrefs: prefs),
        ),
      );
      await _pumpFrames(tester);
      // ADR 0009: unfolding from an active narrow conversation auto-collapses the sidebar;
      // expand it explicitly here to verify zero overflow on the 600dp compact sidebar @ 2.0x ZH.
      if (find.byKey(const Key('toggle_pane_expanded_btn')).evaluate().isNotEmpty) {
        await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
        await _pumpFrames(tester);
      }
      await tester.tap(find.byKey(const Key('task_mode_workspaces')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('project_group_proj_alpha')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Long-press workspace row on tight 320dp height -> scrollable actions sheet with zero overflow
      await tester.longPress(find.byKey(const Key('workspace_row_ws_main')));
      await _pumpFrames(tester);
      expect(find.byKey(const Key('workspace_actions_sheet')), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byKey(const Key('workspace_actions_sheet')))).pop();
      await _pumpFrames(tester);

      // 4. P2-5 & P3-6: Remote tab arriving while viewing Empty Workspace auto-focuses the new tab
      await ctrl.selectWorkspace('ws_wt_empty');
      await _pumpFrames(tester);
      expect(find.byKey(const Key('empty_workspace_view')), findsOneWidget);
      const remoteTab = ThreadSummary(
        threadId: 'tab_remote_1',
        title: 'Desktop Started Tab',
        cwd: '/worktrees/alpha-empty',
        activeSegmentId: 's_remote',
        activeEngineId: 'claude',
        status: 'running',
        latestSeq: 1,
        createdAt: 1763000900000,
        updatedAt: 1763000900000,
        projectId: 'proj_alpha',
        projectName: 'Alpha Repo',
        workspaceId: 'ws_wt_empty',
        workspaceTitle: 'feat/empty-wt',
        workspaceKind: 'worktree',
        branch: 'feat/empty-wt',
      );
      client.emitRemoteThread(remoteTab);
      await _pumpFrames(tester);
      expect(ctrl.selectedThreadId, equals('tab_remote_1'));
      expect(find.byKey(const Key('empty_workspace_view')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
