import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/session_types.dart';
import 'package:kiteon_mobile/state/workspace_diff_controller.dart';
import 'package:kiteon_mobile/ui/assistant_workspace_section.dart';
import 'package:kiteon_mobile/ui/composer_dual_control_pills.dart';
import 'package:kiteon_mobile/ui/interaction_receipt_row.dart';
import 'package:kiteon_mobile/ui/question_step_dots.dart';
import 'package:kiteon_mobile/ui/task_home_list_items.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/workspace_diff_inspector_body.dart';
import 'package:kiteon_mobile/ui/workspace_diff_sheet.dart';
import 'package:kiteon_mobile/ui/workspace_tree_ordering.dart';

Widget _wrap(Widget child, {double width = 390, double height = 700}) {
  return MaterialApp(
    theme: ThemeData.light().copyWith(extensions: const [AppThemeSpec.light]),
    home: Scaffold(
      body: SizedBox(width: width, height: height, child: child),
    ),
  );
}

void main() {
  const s = KiteonStrings(true);
  const sEn = KiteonStrings(false);

  group('Phase 2A workspace diff & fallback (locked strategy #1)', () {
    testWidgets('defaults to workspace changes, loads lazy diff, handles binary/too_large, no git write buttons',
        (tester) async {
      final ctrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async =>
            const WorkspaceChangesSnapshot(
          supported: true,
          workspaceId: 'wt_1',
          branch: 'feat/p2',
          entries: [
            WorkspaceChangeEntry(
              path: 'lib/app.dart',
              status: 'modified',
              area: 'unstaged',
              additions: 4,
              deletions: 1,
            ),
            WorkspaceChangeEntry(
              path: 'assets/logo.png',
              status: 'modified',
              area: 'staged',
              binary: true,
            ),
            WorkspaceChangeEntry(
              path: 'dump.log',
              status: 'modified',
              area: 'untracked',
            ),
          ],
        ),
        fetchFileDiff: ({
          required path,
          workspaceId,
          threadId,
          area,
          staged,
          oldPath,
        }) async {
          if (path == 'assets/logo.png') {
            return const WorkspaceFileDiffResult.binary(
              path: 'assets/logo.png',
              mimeType: 'image/png',
              isImage: true,
            );
          }
          if (path == 'dump.log') {
            return const WorkspaceFileDiffResult.tooLarge(path: 'dump.log');
          }
          return WorkspaceFileDiffResult.text(
            diff: DiffContent(
              path: path,
              oldText: 'final a = 1;\n',
              newText: 'final a = 2;\n',
            ),
          );
        },
      );

      const tKey = 'h1|ws:wt_1';
      await tester.pumpWidget(_wrap(
        WorkspaceDiffInspectorBody(
          controller: ctrl,
          targetKey: tKey,
          workspaceDiffSupported: true,
          sessionDiffs: const [
            DiffContent(path: 'turn.dart', oldText: 'x', newText: 'y'),
          ],
          strings: s,
          workspaceId: 'wt_1',
        ),
        width: 420,
      ));
      await tester.pumpAndSettle();

      // Default source is workspace changes
      expect(
        ctrl.resolveEffectiveSource(key: tKey, workspaceDiffSupported: true),
        WorkspaceDiffSource.workspace,
      );
      expect(find.byKey(const Key('diff_source_workspace_pill')), findsOneWidget);
      expect(find.byKey(const Key('diff_source_session_pill')), findsOneWidget);
      expect(find.text('app.dart'), findsOneWidget);
      expect(find.text('lib'), findsOneWidget);

      // Strictly read-only: zero Stage / Commit / Push controls
      expect(find.text('Stage'), findsNothing);
      expect(find.text('Commit'), findsNothing);
      expect(find.text('Push'), findsNothing);
      expect(find.text('暂存'), findsNothing);
      expect(find.text('提交'), findsNothing);

      // Tap binary file -> honest placeholder
      await tester.tap(find.byKey(const Key('workspace_diff_entry_staged_assets/logo.png')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_diff_binary_placeholder')), findsOneWidget);

      // Go back, tap too_large file -> honest placeholder
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace_diff_entry_untracked_dump.log')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_diff_too_large_placeholder')), findsOneWidget);

      // Go back, tap text file -> renders diff content
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace_diff_entry_unstaged_lib/app.dart')));
      await tester.pumpAndSettle();
      expect(find.textContaining('final a = 2;'), findsWidgets);

      // Switch to Session tab
      await tester.tap(find.byKey(const Key('diff_source_session_pill')));
      await tester.pumpAndSettle();
      expect(find.textContaining('turn.dart'), findsWidgets);

      ctrl.dispose();
    });

    testWidgets('P1-1, P1-2, P1-3 & P2-2: LRU eviction, force refresh invalidates stale inflight, staged/unstaged same path isolation, readError & truncated UI',
        (tester) async {
      // P1-1: LRU eviction
      final lruCtrl = WorkspaceDiffController(
        maxSnapshots: 2,
        maxFileDiffs: 2,
        fetchChanges: ({workspaceId, threadId}) async =>
            WorkspaceChangesSnapshot(supported: true, workspaceId: workspaceId, entries: const []),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async =>
            WorkspaceFileDiffResult.text(diff: DiffContent(path: path, oldText: 'a', newText: 'b')),
      );
      await lruCtrl.loadChanges(key: 'k1', workspaceId: 'w1');
      await lruCtrl.loadChanges(key: 'k2', workspaceId: 'w2');
      await lruCtrl.loadChanges(key: 'k3', workspaceId: 'w3');
      expect(lruCtrl.snapshotFor('k1'), isNull);
      expect(lruCtrl.snapshotFor('k2'), isNotNull);
      expect(lruCtrl.snapshotFor('k3'), isNotNull);
      lruCtrl.clear();
      expect(lruCtrl.snapshotFor('k2'), isNull);
      lruCtrl.dispose();

      // P1-3 & P2-2: same path staged vs unstaged + truncated banner + readError retry
      final ctrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async => const WorkspaceChangesSnapshot(
          supported: true,
          truncated: true,
          totalCount: 600,
          entries: [
            WorkspaceChangeEntry(path: 'dup.dart', status: 'modified', area: 'staged'),
            WorkspaceChangeEntry(path: 'dup.dart', status: 'modified', area: 'unstaged'),
          ],
        ),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async =>
            WorkspaceFileDiffResult.text(
              diff: DiffContent(path: path, oldText: 'old', newText: area == 'staged' ? 'STAGED_NEW' : 'UNSTAGED_NEW'),
            ),
      );
      const tKey = 'h|ws:dup';
      await tester.pumpWidget(_wrap(
        WorkspaceDiffInspectorBody(
          controller: ctrl,
          targetKey: tKey,
          workspaceDiffSupported: true,
          sessionDiffs: const [],
          strings: s,
          workspaceId: 'dup',
        ),
        width: 420,
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_diff_truncated_banner')), findsOneWidget);
      await tester.tap(find.byKey(const Key('workspace_diff_entry_unstaged_dup.dart')));
      await tester.pumpAndSettle();
      expect(find.textContaining('UNSTAGED_NEW'), findsWidgets);
      ctrl.dispose();

      // P2-2: readError stays in workspace source and displays Retry
      final errCtrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async => const WorkspaceChangesSnapshot(
          supported: true,
          readError: 'git index locked',
          entries: [],
        ),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async =>
            throw UnimplementedError(),
      );
      await tester.pumpWidget(_wrap(
        WorkspaceDiffInspectorBody(
          controller: errCtrl,
          targetKey: 'h|ws:err',
          workspaceDiffSupported: true,
          sessionDiffs: const [DiffContent(path: 'turn.dart', oldText: 'a', newText: 'b')],
          strings: s,
          workspaceId: 'err',
        ),
        width: 420,
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_diff_read_error')), findsOneWidget);
      expect(find.byKey(const Key('workspace_diff_read_error_retry_btn')), findsOneWidget);
      errCtrl.dispose();
    });

    test('P1-2: force refresh invalidates stale in-flight file diff and refetches selected entry',
        () async {
      final staleCompleter = Completer<WorkspaceFileDiffResult>();
      var diffCalls = 0;
      final raceCtrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async => const WorkspaceChangesSnapshot(
          supported: true,
          entries: [WorkspaceChangeEntry(path: 'race.dart', status: 'modified', area: 'unstaged')],
        ),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async {
          diffCalls += 1;
          if (diffCalls == 1) return staleCompleter.future;
          return const WorkspaceFileDiffResult.text(
            diff: DiffContent(path: 'race.dart', oldText: 'v1', newText: 'FRESH_V2'),
          );
        },
      );
      await raceCtrl.loadChanges(key: 'rk', workspaceId: 'rw');
      raceCtrl.setSelectedEntry('rk', const WorkspaceSelectedEntry(path: 'race.dart', area: 'unstaged'));
      final firstLoad = raceCtrl.loadFileDiff(
        key: 'rk',
        entry: const WorkspaceChangeEntry(path: 'race.dart', status: 'modified', area: 'unstaged'),
        workspaceId: 'rw',
      );
      await raceCtrl.loadChanges(key: 'rk', workspaceId: 'rw', force: true);
      await Future<void>.delayed(Duration.zero);
      staleCompleter.complete(const WorkspaceFileDiffResult.text(
        diff: DiffContent(path: 'race.dart', oldText: 'v0', newText: 'STALE_V1'),
      ));
      await firstLoad;
      final fk = WorkspaceDiffController.fileCacheKey(targetKey: 'rk', path: 'race.dart', area: 'unstaged');
      expect(raceCtrl.fileDiffFor(fk)?.diff?.newText, 'FRESH_V2');
      raceCtrl.dispose();
    });

    testWidgets('P1-5: narrow WorkspaceDiffSheet shows error & Retry on file diff failure',
        (tester) async {
      var failFile = true;
      final ctrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async => const WorkspaceChangesSnapshot(
          supported: true,
          entries: [WorkspaceChangeEntry(path: 'x.dart', status: 'modified', area: 'unstaged')],
        ),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async {
          if (failFile) throw StateError('network boom');
          return const WorkspaceFileDiffResult.binary(path: 'x.dart');
        },
      );
      await tester.pumpWidget(_wrap(
        Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () => showWorkspaceDiffSheet(
              context: ctx,
              controller: ctrl,
              targetKey: 'h|ws:s',
              strings: sEn,
              workspaceId: 's',
            ),
            child: const Text('Open'),
          ),
        ),
      ));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace_diff_entry_unstaged_x.dart')));
      await tester.pumpAndSettle();
      expect(find.textContaining('network boom'), findsOneWidget);
      failFile = false;
      await tester.tap(find.text(sEn.workspaceDiffRetry));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_diff_binary_placeholder')), findsOneWidget);
      ctrl.dispose();
    });

    testWidgets('auto-falls back to session diffs when workspace has no changes',
        (tester) async {
      final ctrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async =>
            const WorkspaceChangesSnapshot(supported: true, entries: []),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async =>
            throw UnimplementedError(),
      );
      const tKey = 'h1|ws:empty';
      await ctrl.loadChanges(key: tKey, workspaceId: 'empty');
      expect(
        ctrl.resolveEffectiveSource(key: tKey, workspaceDiffSupported: true),
        WorkspaceDiffSource.session,
      );
      expect(
        ctrl.resolveEffectiveSource(key: tKey, workspaceDiffSupported: false),
        WorkspaceDiffSource.session,
      );
      ctrl.dispose();
    });

    testWidgets('hides toggle pill when connector does not support workspaceDiff',
        (tester) async {
      final ctrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async =>
            throw StateError('must not fetch'),
        fetchFileDiff: ({required path, workspaceId, threadId, area, staged, oldPath}) async =>
            throw StateError('must not fetch'),
      );
      await tester.pumpWidget(_wrap(
        WorkspaceDiffInspectorBody(
          controller: ctrl,
          targetKey: 'h1|th:acp_1',
          workspaceDiffSupported: false,
          sessionDiffs: const [
            DiffContent(path: 'only_session.dart', oldText: 'a', newText: 'b'),
          ],
          strings: sEn,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('diff_source_workspace_pill')), findsNothing);
      expect(find.textContaining('only_session.dart'), findsWidgets);
      ctrl.dispose();
    });
  });

  group('Phase 2A Strategy B assistant section, lineage & 220dp stress', () {
    test('separates assistants to top collapsible section and stays silent when none exist', () {
      const codeProject = ProjectDescriptor(projectId: 'p1', name: 'App', rootPath: '/app');
      const parentWs = WorkspaceDescriptor(
        workspaceId: 'w_parent',
        title: 'Main',
        cwd: '/app',
        kind: 'worktree',
        projectId: 'p1',
      );
      const childWs = WorkspaceDescriptor(
        workspaceId: 'w_child',
        title: 'Sub',
        cwd: '/app-sub',
        kind: 'worktree',
        projectId: 'p1',
        parentWorkspaceId: 'w_parent',
      );
      const botWs = WorkspaceDescriptor(
        workspaceId: 'w_bot',
        title: 'Helper Bot',
        cwd: '/bot',
        kind: 'directory',
        category: 'assistant',
      );

      final withoutAssistants = buildTaskHomeItems(
        mode: TaskHomeMode.workspaces,
        otherWorkspaceLabel: 'Other',
        workspaceHierarchySupported: true,
        threads: const [],
        projects: const [codeProject],
        workspaces: const [parentWs, childWs],
        query: '',
        collapsedGroups: const {},
        groupVisibleCounts: const {},
        fullyExpandedGroups: const {},
        unreadThreadIds: const {},
      );
      expect(
        withoutAssistants.where((i) => i.kind == TaskHomeItemKind.assistantsHeader),
        isEmpty,
      );

      final withAssistants = buildTaskHomeItems(
        mode: TaskHomeMode.workspaces,
        otherWorkspaceLabel: 'Other',
        workspaceHierarchySupported: true,
        threads: const [],
        projects: const [codeProject],
        workspaces: const [parentWs, childWs, botWs],
        query: '',
        collapsedGroups: const {},
        groupVisibleCounts: const {},
        fullyExpandedGroups: const {},
        unreadThreadIds: const {},
      );
      expect(withAssistants.first.kind, TaskHomeItemKind.assistantsHeader);
      expect(withAssistants[1].workspace?.workspaceId, 'w_bot');
      final projectSublist = withAssistants.skip(2).toList();
      expect(projectSublist.any((i) => i.workspace?.isAssistant == true), isFalse);
      final orderedChild =
          projectSublist.firstWhere((i) => i.workspace?.workspaceId == 'w_child');
      expect(orderedChild.lineageDepth, 1);

      // Home thread pinned first inside workspace
      const side = ThreadSummary(
        threadId: 't_side',
        title: 'Side',
        cwd: '/bot',
        activeSegmentId: 'seg_1',
        activeEngineId: 'codex',
        status: 'waiting_permission',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 999,
      );
      const home = ThreadSummary(
        threadId: 't_home',
        title: 'Home Chat',
        cwd: '/bot',
        activeSegmentId: 'seg_1',
        activeEngineId: 'codex',
        status: 'idle',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 1,
        isHomeThread: true,
      );
      final sorted = sortThreadsForWorkspace([side, home], const {});
      expect(sorted.first.threadId, 't_home');
    });

    test('orderWorkspacesWithLineage breaks cycles and clamps depth to 2', () {
      const a = WorkspaceDescriptor(
        workspaceId: 'a',
        title: 'A',
        cwd: '/a',
        kind: 'worktree',
        parentWorkspaceId: 'b',
      );
      const b = WorkspaceDescriptor(
        workspaceId: 'b',
        title: 'B',
        cwd: '/b',
        kind: 'worktree',
        parentWorkspaceId: 'a',
      );
      final cyc = orderWorkspacesWithLineage([a, b]);
      expect(cyc, hasLength(2));

      const r = WorkspaceDescriptor(workspaceId: 'r', title: 'R', cwd: '/r', kind: 'worktree');
      const d1 = WorkspaceDescriptor(workspaceId: 'd1', title: 'D1', cwd: '/d1', kind: 'worktree', parentWorkspaceId: 'r');
      const d2 = WorkspaceDescriptor(workspaceId: 'd2', title: 'D2', cwd: '/d2', kind: 'worktree', parentWorkspaceId: 'd1');
      const d3 = WorkspaceDescriptor(workspaceId: 'd3', title: 'D3', cwd: '/d3', kind: 'worktree', parentWorkspaceId: 'd2');
      final deep = orderWorkspacesWithLineage([r, d1, d2, d3]);
      expect(deep.map((e) => e.lineageDepth).toList(), [0, 1, 2, 2]);
    });

    testWidgets('220dp narrowest sidebar renders assistant + indented PR worktree with zero overflow',
        (tester) async {
      const botWs = WorkspaceDescriptor(
        workspaceId: 'bot_1',
        title: 'Daily Assistant Workspace With Long Name',
        cwd: '/bot',
        kind: 'directory',
        category: 'assistant',
        unread: true,
      );
      const childWs = WorkspaceDescriptor(
        workspaceId: 'wt_deep',
        title: 'nested-feature-worktree-very-long',
        cwd: '/repo/sub',
        kind: 'worktree',
        parentWorkspaceId: 'wt_root',
        dirtyCount: 12,
        reviewBadge: WorkspaceReviewBadge(
          kind: 'pr',
          number: 128,
          state: 'open',
          checks: 'passing',
          url: 'https://github.com/org/repo/pull/128',
        ),
      );
      final item = TaskHomeItem.workspaceCard(
        workspace: childWs,
        threads: const [],
        running: 0,
        waiting: 0,
        latestActivityAt: 0,
        lineageDepth: 2,
      );
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
        child: _wrap(
          ListView(
            children: [
              AssistantSectionHeader(
                strings: s,
                count: 1,
                running: 0,
                waiting: 1,
                collapsed: false,
                compact: true,
                onToggle: () {},
              ),
              AssistantWorkspaceRow(
                workspace: botWs,
                threads: const [],
                strings: s,
                running: 1,
                waiting: 0,
                unread: 0,
                compact: true,
                selected: false,
                onTap: () {},
              ),
              TaskHomeCompactWorkspaceRow(
                item: item,
                selected: false,
                strings: s,
                onTap: () {},
              ),
            ],
          ),
          width: 220,
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('Phase 2A receipts, step dots, and dual Plan/Permission controls', () {
    testWidgets('renders single-line desktop/plan receipt and fires view plan callback',
        (tester) async {
      var viewed = false;
      const entry = TimelineEntry(
        id: 'r1',
        seq: 5,
        kind: TimelineEntryKind.interactionReceipt,
        text: 'Approved plan',
        title: 'Rollout plan',
        receiptDevice: PermissionResolvedDevice(kind: 'desktop', name: 'Office Mac'),
        receiptState: 'resolved',
        receiptInteractionType: 'plan',
      );
      await tester.pumpWidget(_wrap(
        InteractionReceiptRow(
          entry: entry,
          strings: sEn,
          onViewPlan: () => viewed = true,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('Office Mac'), findsOneWidget);
      await tester.tap(find.byKey(const Key('interaction_receipt_view_plan_r1')));
      expect(viewed, isTrue);

      // P2-9: cancelled desktop receipt has no contradictory wording; all-empty renders nothing
      const cancelledEntry = TimelineEntry(
        id: 'r_cancel',
        seq: 6,
        kind: TimelineEntryKind.interactionReceipt,
        text: '',
        receiptDevice: PermissionResolvedDevice(kind: 'desktop', name: 'Office Mac'),
        receiptState: 'cancelled',
      );
      await tester.pumpWidget(_wrap(InteractionReceiptRow(entry: cancelledEntry, strings: sEn)));
      await tester.pumpAndSettle();
      expect(find.textContaining('Resolved on'), findsNothing);
      expect(find.textContaining('Cancelled (Office Mac)'), findsOneWidget);

      const emptyEntry = TimelineEntry(
        id: 'r_empty',
        seq: 7,
        kind: TimelineEntryKind.interactionReceipt,
        text: '',
      );
      await tester.pumpWidget(_wrap(InteractionReceiptRow(entry: emptyEntry, strings: sEn)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('interaction_receipt_r_empty')), findsNothing);
    });

    testWidgets('QuestionStepDots jumps directly between steps', (tester) async {
      var current = 0;
      await tester.pumpWidget(StatefulBuilder(
        builder: (context, setState) => _wrap(
          QuestionStepDots(
            totalSteps: 3,
            currentStep: current,
            isStepAnswered: (i) => i == 0,
            onSelectStep: (i) => setState(() => current = i),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('question_step_dot_2')));
      await tester.pumpAndSettle();
      expect(current, 2);
    });

    testWidgets('DualPlanPermissionPills renders orthogonal Plan toggle and Permission pill',
        (tester) async {
      var planToggled = false;
      var permTapped = false;
      const planOpt = ConfigOption(
        id: 'interactionMode',
        name: 'Interaction Mode',
        category: 'plan',
        currentValue: 'plan',
        options: [
          ConfigOptionValue(value: 'default', name: 'Default'),
          ConfigOptionValue(value: 'plan', name: 'Plan'),
        ],
      );
      const permOpt = ConfigOption(
        id: 'permission_mode',
        name: 'Permission',
        category: 'permission',
        currentValue: 'default',
        options: [
          ConfigOptionValue(value: 'default', name: 'Default'),
          ConfigOptionValue(value: 'acceptEdits', name: 'Accept edits'),
        ],
      );
      const dualCfg = SessionConfigSnapshot(configOptions: [planOpt, permOpt]);
      const singleCfg = SessionConfigSnapshot(configOptions: [
        ConfigOption(id: 'mode', name: 'Mode', category: 'mode', currentValue: 'code', options: []),
      ]);
      expect(hasDualPlanPermissionControls(dualCfg), isTrue);
      expect(hasDualPlanPermissionControls(singleCfg), isFalse);

      await tester.pumpWidget(_wrap(
        DualPlanPermissionPills(
          planOption: planOpt,
          permissionOption: permOpt,
          strings: sEn,
          connected: true,
          onTogglePlan: () => planToggled = true,
          onPermissionTap: () => permTapped = true,
        ),
        width: 390,
      ));
      await tester.tap(find.byKey(const Key('plan_mode_toggle_btn')));
      await tester.tap(find.byKey(const Key('mode_picker_btn')));
      expect(planToggled, isTrue);
      expect(permTapped, isTrue);
    });
  });
}
