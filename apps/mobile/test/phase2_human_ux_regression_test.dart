import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/breakpoints.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/server_queue_controller.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/workspace_diff_controller.dart';
import 'package:kiteon_mobile/ui/composer_dual_control_pills.dart';
import 'package:kiteon_mobile/ui/conversation_composer.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_widgets.dart';
import 'package:kiteon_mobile/ui/diff_viewer_page.dart';
import 'package:kiteon_mobile/ui/multi_pane_cockpit.dart';
import 'package:kiteon_mobile/ui/server_queue_section.dart';
import 'package:kiteon_mobile/ui/task_home_dialogs.dart';
import 'package:kiteon_mobile/ui/task_home_list_items.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/workspace_diff_inspector_body.dart';
import 'package:kiteon_mobile/ui/workspace_diff_sheet.dart';
import 'package:kiteon_mobile/ui/workspace_meta_badges.dart';

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) {
  return MaterialApp(
    theme: buildKiteonTheme(brightness),
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: inner ?? const SizedBox.shrink(),
    ),
    home: Scaffold(body: child),
  );
}

double _relativeLuminance(Color c) {
  double chan(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * chan(c.r) + 0.7152 * chan(c.g) + 0.0722 * chan(c.b);
}

Color _alphaBlend(Color fg, Color bg, double alpha) {
  return Color.from(
    alpha: 1.0,
    red: fg.r * alpha + bg.r * (1 - alpha),
    green: fg.g * alpha + bg.g * (1 - alpha),
    blue: fg.b * alpha + bg.b * (1 - alpha),
  );
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

const _allNative = BackendCapabilitiesMap(
  compliantAccess: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  sessionCrud: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  turnStreaming: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  losslessSync: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  liveDesktopContinuity:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  processTransparency:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  structuredDiff: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  permissionApproval:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  runtimeControls: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  imageAttachments: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  historyPagination: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  commandsAndContext:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  workspaceHierarchy:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  crossEngineHandoff:
      CapabilityItemStatus(level: CapabilitySupportLevel.native),
  providerUsage: CapabilityItemStatus(level: CapabilitySupportLevel.native),
);

class _R2DemoClient extends DemoKiteonClient {
  _R2DemoClient(super.options, {required this.caps, required this.dualConfig});

  final BackendCapabilitiesSnapshot caps;
  final SessionConfigSnapshot dualConfig;
  final List<String> deliveries = [];
  String? waitingThreadId;

  @override
  Future<BackendCapabilitiesSnapshot> getCapabilities() async => caps;

  @override
  Future<List<ThreadSummary>> listThreads() async {
    final base = await super.listThreads();
    if (base.isNotEmpty) waitingThreadId = base.first.threadId;
    return [
      for (var i = 0; i < base.length; i++)
        ThreadSummary(
          threadId: base[i].threadId,
          title: i == 0
              ? 'Very Long Thread Zero Title That Should Never Overlap With Badge'
              : base[i].title,
          cwd: base[i].cwd,
          activeSegmentId: base[i].activeSegmentId,
          activeEngineId: base[i].activeEngineId,
          status: i == 0 ? 'waiting_permission' : 'running',
          latestSeq: base[i].latestSeq,
          createdAt: base[i].createdAt,
          updatedAt: base[i].updatedAt,
          workspaceId: base[i].workspaceId,
          workspaceTitle: base[i].workspaceTitle,
          projectId: base[i].projectId,
          projectName: base[i].projectName,
        ),
    ];
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final base = await super.subscribeThread(
      threadId,
      afterSeq: afterSeq,
      syncEpoch: syncEpoch,
    );
    final st = threadId == waitingThreadId ? 'waiting_permission' : 'running';
    final bt = base.thread;
    return SyncBatch(
      threadId: base.threadId,
      thread: ThreadSummary(
        threadId: bt.threadId,
        title: bt.title,
        cwd: bt.cwd,
        activeSegmentId: bt.activeSegmentId,
        activeEngineId: bt.activeEngineId,
        status: st,
        latestSeq: bt.latestSeq,
        createdAt: bt.createdAt,
        updatedAt: bt.updatedAt,
        workspaceId: bt.workspaceId,
        workspaceTitle: bt.workspaceTitle,
        projectId: bt.projectId,
        projectName: bt.projectName,
      ),
      segments: base.segments,
      events: base.events,
      latestSeq: base.latestSeq,
      pendingPermissions: base.pendingPermissions,
      config: dualConfig,
      syncEpoch: base.syncEpoch,
      fullReset: base.fullReset,
    );
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    deliveries.add(delivery ?? 'auto');
  }
}

void main() {
  const sEn = KiteonStrings(false);
  const sZh = KiteonStrings(true);

  testWidgets(
      'P1-M1: ServerQueueSection at 390x844 @ 1.35x EN has zero overflow and wide preview text',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final actions = <String>[];
    final ctrl = ServerQueueController(
      performQueueAction: ({
        required threadId,
        required action,
        messageId,
        text,
        includeBeforeMessageId = false,
        beforeMessageId,
        afterMessageId,
      }) async {
        actions.add('$action:${messageId ?? ''}');
        return null;
      },
      skipAsyncQuestionAction: ({required threadId, required itemId}) async {},
    );
    addTearDown(ctrl.dispose);

    const snap = ServerQueueSnapshot(
      items: [
        ServerQueuedMessageItem(
          messageId: 'm1',
          position: 0,
          text: 'Refactor session reconnect backoff timing logic',
          state: 'queued',
          sendActionHint: 'interrupt',
          editable: true,
        ),
      ],
      nextMessageId: 'm1',
      steeringMode: 'interrupt',
    );

    await tester.pumpWidget(_wrap(
      ServerQueueSection(
        threadId: 't1',
        snapshot: snap,
        controller: ctrl,
        strings: sEn,
      ),
      textScale: 1.35,
    ));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final previewFinder =
        find.text('Refactor session reconnect backoff timing logic');
    expect(previewFinder, findsOneWidget);
    final rect = tester.getRect(previewFinder);
    expect(rect.width, greaterThan(100));

    // P2-8: interrupt action shows confirmation dialog before calling sendNow
    await tester.tap(find.byKey(const Key('server_queue_send_m1')));
    await tester.pumpAndSettle();
    expect(actions, isEmpty);
    await tester.tap(find.byKey(const Key('server_queue_interrupt_confirm_m1')));
    await tester.pumpAndSettle();
    expect(actions, ['send_now:m1']);
  });

  testWidgets(
      'P1-M5 & P2-7: empty queue still displays friendly mapped error; image-only edit has no immediate empty error',
      (tester) async {
    final ctrl = ServerQueueController(
      performQueueAction: ({
        required threadId,
        required action,
        messageId,
        text,
        includeBeforeMessageId = false,
        beforeMessageId,
        afterMessageId,
      }) async {
        throw KiteonClientException(
          'conflict',
          code: 'QUEUE_EDIT_CONFLICT',
        );
      },
      skipAsyncQuestionAction: ({required threadId, required itemId}) async {},
    );
    addTearDown(ctrl.dispose);
    await ctrl.editItem('t1', 'm_gone', 'hello');

    await tester.pumpWidget(_wrap(
      ServerQueueSection(
        threadId: 't1',
        snapshot: const ServerQueueSnapshot(),
        controller: ctrl,
        strings: sZh,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server_queue_error_text')), findsOneWidget);
    expect(find.textContaining('KiteonClientException'), findsNothing);
    expect(find.textContaining('另一端修改'), findsOneWidget);

    for (final code in [
      'ORCA_UNPAIRED',
      'ORCA_RECONNECTING',
      'RPC_TIMEOUT',
      'QUEUE_EDIT_CONFLICT',
      'QUEUE_NOT_EDITABLE',
      'QUEUE_ITEM_NOT_FOUND',
      'QUEUE_ITEM_ALREADY_SENT',
      'QUEUE_MOVE_STALE',
      'QUEUE_REFUSED',
      'PERMISSION_STALE',
      'ORCA_MUTATION_REFUSED',
      'UNSUPPORTED_IN_BRIDGE',
    ]) {
      final msgZh =
          formatUserFriendlyError('KiteonClientException($code: raw)', sZh);
      final msgEn =
          formatUserFriendlyError('KiteonClientException($code: raw)', sEn);
      expect(msgZh.contains('KiteonClientException'), isFalse, reason: code);
      expect(msgEn.contains('KiteonClientException'), isFalse, reason: code);
      expect(msgZh.contains(code), isFalse, reason: code);
      expect(msgEn.contains(code), isFalse, reason: code);
    }

    // P2-7: image-only queued item edit dialog doesn't show empty error immediately
    final ctrl2 = ServerQueueController(
      performQueueAction: ({
        required threadId,
        required action,
        messageId,
        text,
        includeBeforeMessageId = false,
        beforeMessageId,
        afterMessageId,
      }) async =>
          null,
      skipAsyncQuestionAction: ({required threadId, required itemId}) async {},
    );
    addTearDown(ctrl2.dispose);
    await tester.pumpWidget(_wrap(
      ServerQueueSection(
        threadId: 't2',
        snapshot: const ServerQueueSnapshot(
          items: [
            ServerQueuedMessageItem(
              messageId: 'm_img',
              position: 0,
              text: '',
              attachmentCount: 2,
              editable: true,
            ),
          ],
        ),
        controller: ctrl2,
        strings: sEn,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('server_queue_edit_m_img')));
    await tester.pumpAndSettle();
    expect(find.text(sEn.serverQueueEditEmpty), findsNothing);
  });

  testWidgets(
      'P1-M6: WorkspaceDiffSheet displays partial snap.readError banner when entries are non-empty',
      (tester) async {
    final diffCtrl = WorkspaceDiffController(
      fetchChanges: ({workspaceId, threadId}) async =>
          const WorkspaceChangesSnapshot(
        supported: true,
        readError: 'KiteonClientException(ORCA_RECONNECTING: sync)',
        truncated: true,
        totalCount: 500,
        entries: [
          WorkspaceChangeEntry(
            path: 'packages/daemon/src/index.ts',
            status: 'modified',
            area: 'unstaged',
            additions: 4,
            deletions: 1,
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
      }) async =>
          const WorkspaceFileDiffResult.binary(path: 'empty'),
    );
    addTearDown(diffCtrl.dispose);

    await tester.pumpWidget(_wrap(
      Builder(
        builder: (ctx) => ElevatedButton(
          onPressed: () => showWorkspaceDiffSheet(
            context: ctx,
            controller: diffCtrl,
            targetKey: 'ws_1',
            strings: sZh,
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('workspace_diff_sheet_partial_error')),
        findsOneWidget);
    expect(find.textContaining('重连同步'), findsOneWidget);
    expect(find.text('仅显示前 1 / 500 项'), findsOneWidget);
  });

  testWidgets(
      'P1-M2, P1-M3, P1-M4 & P2-11: MultiPane needs_input has 0 title overlap, DualPlanPermissionPills in dock, Steer button works, and grid4 shows hidden top-row jump banner',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const dualConfig = SessionConfigSnapshot(
      configOptions: [
        ConfigOption(
          id: 'interactionMode',
          name: 'Plan',
          category: 'plan',
          currentValue: 'plan',
          options: [
            ConfigOptionValue(value: 'normal', name: 'Normal'),
            ConfigOptionValue(value: 'plan', name: 'Plan'),
          ],
        ),
        ConfigOption(
          id: 'permission_mode',
          name: 'Permission',
          category: 'permission',
          currentValue: 'ask',
          options: [
            ConfigOptionValue(value: 'ask', name: 'Ask'),
            ConfigOptionValue(value: 'full_access', name: 'Full access'),
          ],
        ),
      ],
    );
    expect(nextPlanToggleValue(dualConfig.configOptions.first), 'normal');

    const caps = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'orca',
      displayName: 'Orca',
      continuityMode: BackendContinuityMode.liveDesktop,
      protocolSummary: 'Orca E2EE v2',
      deleteSemantics: ThreadDeleteSemantics.archive,
      capabilities: _allNative,
      extensions: BackendCapabilityExtensions(
        workspaceDiff: true,
        resolvedByDevice: true,
        serverQueue: true,
        turnSteering: true,
        asyncQuestions: true,
      ),
    );

    final hostStore = HostStore(InMemoryKeyValueStore());
    const host = HostProfile(
      daemonId: 'd_r2_ux',
      daemonName: 'R2 UX',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_r2_ux',
      addedAt: 1000,
    );
    await hostStore.saveHost(host);

    late _R2DemoClient fakeClient;
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        fakeClient = _R2DemoClient(opts, caps: caps, dualConfig: dualConfig);
        return fakeClient;
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    final t0 = ctrl.threads[0].threadId;
    final t1 = ctrl.threads[1].threadId;
    final t2 = ctrl.threads.length > 2 ? ctrl.threads[2].threadId : t1;
    final t3 = ctrl.threads.length > 3 ? ctrl.threads[3].threadId : t1;
    await ctrl.selectThread(t2);
    await ctrl.selectThread(t0);
    final promptCtrl = TextEditingController(text: 'Quick steer');
    addTearDown(promptCtrl.dispose);

    // 1. split2: verify 0 overlap between title and needs_input badge
    await tester.pumpWidget(_wrap(
      MultiPaneCockpitWorkspace(
        controller: ctrl,
        promptController: promptCtrl,
        strings: sEn,
        mode: MultiPaneLayoutMode.split2,
        paneSlots: [t0, t1],
        focusedPaneIndex: 0,
        replyExpanded: true,
        onReplyExpandedChanged: (_) {},
        leftOffsetPx: 0,
        onFocusPane: (_) {},
        onToggleMaximize: (_) {},
        onClosePane: (_) {},
        onSwapPaneThread: (_) {},
        onCreateThreadForPane: (_) {},
        onInspectDiff: (_, __, {initialPath}) {},
        onInspectSubagent: (_, __) {},
        onInspectPlan: (_, __, ___) {},
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final badgeRect =
        tester.getRect(find.byKey(const Key('multi_pane_needs_input_0')));
    final titleRect = tester.getRect(find.text(ctrl.threads[0].title));
    expect(badgeRect.overlaps(titleRect), isFalse);
    // P1-M4: DualPlanPermissionPills present in multi-pane global reply dock
    expect(find.byKey(const Key('plan_mode_toggle_btn')), findsOneWidget);
    expect(find.byKey(const Key('mode_picker_btn')), findsOneWidget);

    // 2. grid4 focused on bottom row: hidden top-row jump banner + Steer button
    int? focusedTarget;
    await tester.pumpWidget(_wrap(
      MultiPaneCockpitWorkspace(
        controller: ctrl,
        promptController: promptCtrl,
        strings: sEn,
        mode: MultiPaneLayoutMode.grid4,
        paneSlots: [t0, t1, t2, t3],
        focusedPaneIndex: 2,
        replyExpanded: true,
        onReplyExpandedChanged: (_) {},
        leftOffsetPx: 0,
        onFocusPane: (i) => focusedTarget = i,
        onToggleMaximize: (_) {},
        onClosePane: (_) {},
        onSwapPaneThread: (_) {},
        onCreateThreadForPane: (_) {},
        onInspectDiff: (_, __, {initialPath}) {},
        onInspectSubagent: (_, __) {},
        onInspectPlan: (_, __, ___) {},
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byKey(const Key('multi_pane_hidden_needs_input_0')),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('multi_pane_hidden_needs_input_0')));
    expect(focusedTarget, 0);

    // P1-M3: Steer button triggers direct 'steer' delivery
    promptCtrl.text = 'Quick steer';
    await tester.pump();
    expect(find.byKey(const Key('steer_prompt_btn')), findsOneWidget);
    expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);
    await tester.tap(find.byKey(const Key('steer_prompt_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(fakeClient.deliveries, ['steer']);
  });

  testWidgets(
      'P1-M7, P1-M8 & P2-10: Recent promotes stale waiting assistant; 220dp sidebar ZH/EN has zero overflow and shows assistant icon',
      (tester) async {
    final now = DateTime(2026, 12, 20, 12, 0);
    final freshIdle = ThreadSummary(
      threadId: 'th_fresh_idle',
      title: 'Fresh Idle Thread',
      cwd: '/repo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'codex',
      status: 'idle',
      latestSeq: 1,
      createdAt:
          now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
      updatedAt:
          now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
    );
    final staleWaitAssistant = ThreadSummary(
      threadId: 'th_stale_wait',
      title: 'Assistant Waiting Three Days',
      cwd: '/assistant',
      activeSegmentId: 'seg_2',
      activeEngineId: 'codex',
      status: 'waiting_permission',
      latestSeq: 1,
      workspaceCategory: 'assistant',
      createdAt: now.subtract(const Duration(days: 4)).millisecondsSinceEpoch,
      updatedAt: now.subtract(const Duration(days: 3)).millisecondsSinceEpoch,
    );
    final items = buildTaskHomeItems(
      threads: [freshIdle, staleWaitAssistant],
      mode: TaskHomeMode.recent,
      otherWorkspaceLabel: 'Other',
      now: now,
    );
    final firstThread =
        items.firstWhere((i) => i.kind == TaskHomeItemKind.thread);
    expect(firstThread.thread!.threadId, 'th_stale_wait');

    for (final strings in [sZh, sEn]) {
      await tester.pumpWidget(_wrap(
        SizedBox(
          width: 220,
          height: 600,
          child: ListView(
            children: [
              TaskHomeCompactThreadRow(
                thread: staleWaitAssistant,
                selected: false,
                strings: strings,
                onTap: () {},
              ),
              TaskHomeCompactThreadRow(
                thread: freshIdle,
                selected: true,
                strings: strings,
                paneBadgeNumber: 1,
                showConnectorTag: true,
                onTap: () {},
              ),
              WorkspaceMetaBadges(
                workspace: const WorkspaceDescriptor(
                  workspaceId: 'ws1',
                  projectId: 'p1',
                  title: 'feature/very-long-branch-name',
                  cwd: '/repo',
                  kind: 'worktree',
                  dirtyCount: 12,
                  unread: true,
                  reviewBadge: WorkspaceReviewBadge(
                    kind: 'pr',
                    number: 128,
                    state: 'open',
                    checks: 'passing',
                    url: 'https://example.com/pr/128',
                  ),
                ),
                strings: strings,
                compact: true,
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('compact_thread_assistant_icon_th_stale_wait')),
        findsOneWidget,
      );
    }
  });

  testWidgets(
      'P1-8: 220dp sidebar TaskHomeCompactWorkspaceRow(lineageDepth: 2) with PR #999 & PR #12345 has zero overflow in ZH/EN',
      (tester) async {
    final now = DateTime(2026, 12, 20, 12, 0);
    final oldTs = now.subtract(const Duration(days: 3)).millisecondsSinceEpoch;
    final recentTs =
        now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
    final wsOld = const WorkspaceDescriptor(
      workspaceId: 'ws_gc_old',
      projectId: 'p1',
      title: 'grandChild-nested-worktree-old',
      cwd: '/repo/gc-old',
      kind: 'worktree',
      dirtyCount: 7,
      unread: true,
      reviewBadge: WorkspaceReviewBadge(
        kind: 'pr',
        number: 999,
        state: 'open',
        checks: 'passing',
        url: 'https://example.com/pr/999',
      ),
    );
    final wsRecent = const WorkspaceDescriptor(
      workspaceId: 'ws_gc_new',
      projectId: 'p1',
      title: 'grandChild-nested-worktree-new',
      cwd: '/repo/gc-new',
      kind: 'worktree',
      dirtyCount: 14,
      unread: true,
      reviewBadge: WorkspaceReviewBadge(
        kind: 'pr',
        number: 12345,
        state: 'merged',
        checks: 'passing',
        url: 'https://example.com/pr/12345',
      ),
    );

    for (final strings in [sZh, sEn]) {
      await tester.pumpWidget(_wrap(
        SizedBox(
          width: 220,
          height: 400,
          child: ListView(
            children: [
              TaskHomeCompactWorkspaceRow(
                item: TaskHomeItem.workspaceCard(
                  workspace: wsOld,
                  threads: const [],
                  running: 0,
                  waiting: 0,
                  unread: 1,
                  latestActivityAt: oldTs,
                  lineageDepth: 2,
                ),
                selected: false,
                strings: strings,
                now: now,
                onTap: () {},
              ),
              TaskHomeCompactWorkspaceRow(
                item: TaskHomeItem.workspaceCard(
                  workspace: wsRecent,
                  threads: const [],
                  running: 0,
                  waiting: 0,
                  unread: 1,
                  latestActivityAt: recentTs,
                  lineageDepth: 2,
                ),
                selected: true,
                strings: strings,
                now: now,
                onTap: () {},
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  test(
      'P1-M9 & P2-2: PR/MR badges and diff R/C status token meet WCAG 2.1 AA >= 4.5:1 across light and dark themes',
      () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final spec = brightness == Brightness.dark
          ? AppThemeSpec.dark
          : AppThemeSpec.light;
      final surfaces = [spec.colors.sidebar, spec.colors.card];
      for (final state in ['open', 'draft', 'merged', 'closed']) {
        final palette = resolveReviewBadgeColors(state, brightness);
        for (final surface in surfaces) {
          final bg = _alphaBlend(palette.foreground, surface, palette.tintAlpha);
          final ratio = _contrastRatio(palette.foreground, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason:
                '$brightness $state on $surface was ${ratio.toStringAsFixed(2)}:1',
          );
        }
      }
      final rcRatio = _contrastRatio(
        spec.colors.interactionAskForeground,
        spec.colors.background,
      );
      expect(
        rcRatio,
        greaterThanOrEqualTo(4.5),
        reason: '$brightness R/C status color was ${rcRatio.toStringAsFixed(2)}:1',
      );
    }
  });

  group('Cover-screen worst-case stacking & narrow polish regressions', () {
    testWidgets(
        'UI-P0-01: 344.6x777.8dp and 320x568dp with multi-question + approval + ServerQueueSection(2) + AsyncQuestionCard + Plan/Ask + Composer (incl. soft keyboard) has zero overflow and keeps composer visible & editable',
        (tester) async {
      const dualConfig = SessionConfigSnapshot(
        configOptions: [
          ConfigOption(
            id: 'interactionMode',
            name: 'Plan',
            category: 'plan',
            currentValue: 'plan',
            options: [
              ConfigOptionValue(value: 'normal', name: 'Normal'),
              ConfigOptionValue(value: 'plan', name: 'Plan'),
            ],
          ),
          ConfigOption(
            id: 'permission_mode',
            name: 'Permission',
            category: 'permission',
            currentValue: 'ask',
            options: [
              ConfigOptionValue(value: 'ask', name: 'Ask'),
              ConfigOptionValue(value: 'accept_edits', name: 'Accept edits'),
            ],
          ),
        ],
      );
      const caps = BackendCapabilitiesSnapshot(
        schemaVersion: 1,
        backendId: 'orca',
        displayName: 'Orca',
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Orca E2EE v2',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: _allNative,
        extensions: BackendCapabilityExtensions(
          workspaceDiff: true,
          resolvedByDevice: true,
          serverQueue: true,
          turnSteering: true,
          asyncQuestions: true,
        ),
      );

      final hostStore = HostStore(InMemoryKeyValueStore());
      const host = HostProfile(
        daemonId: 'd_ui_p0_01',
        daemonName: 'Stack Test',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_ui_p0_01',
        addedAt: 1000,
      );
      await hostStore.saveHost(host);

      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) =>
            _R2DemoClient(opts, caps: caps, dualConfig: dualConfig),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);

      final tid = ctrl.threads.first.threadId;
      await ctrl.selectThread(tid);
      final tl = ctrl.timelineFor(tid)!;
      tl.applyEvent(EventRecord.fromJson({
        'seq': 9001,
        'ts': 9001,
        'threadId': tid,
        'segmentId': 'seg_1',
        'kind': 'permission_requested',
        'payload': {
          'requestId': 'req_multi_q',
          'threadId': tid,
          'segmentId': 'seg_1',
          'interactionType': 'question',
          'title': 'Choose rollout plan before applying edits',
          'createdAt': 9001,
          'questions': [
            {
              'id': 'q1',
              'header': 'Scope',
              'question': 'Which modules should be updated in this batch?',
              'options': [
                {'label': 'Mobile only', 'description': 'Fastest targeted fix'},
                {'label': 'Mobile + daemon', 'description': 'End-to-end sync'},
              ],
            },
            {
              'id': 'q2',
              'header': 'Tests',
              'question': 'Add narrow cover-screen regression coverage?',
              'options': [
                {'label': 'Yes, full suite'},
                {'label': 'Smoke only'},
              ],
            },
          ],
          'options': [
            {'optionId': 'submit', 'name': 'Submit', 'kind': 'allow_once'},
          ],
        },
      }));
      tl.applyEvent(EventRecord.fromJson({
        'seq': 9002,
        'ts': 9002,
        'threadId': tid,
        'segmentId': 'seg_1',
        'kind': 'permission_requested',
        'payload': {
          'requestId': 'req_perm_2',
          'threadId': tid,
          'segmentId': 'seg_1',
          'interactionType': 'permission',
          'title': 'Run regression checks in workspace',
          'description': 'Execute flutter test for conversation layout',
          'createdAt': 9002,
          'options': [
            {'optionId': 'allow_once', 'name': 'Allow once', 'kind': 'allow_once'},
            {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
          ],
        },
      }));
      tl.applyEvent(EventRecord.fromJson({
        'seq': 9003,
        'ts': 9003,
        'threadId': tid,
        'segmentId': 'seg_1',
        'kind': 'server_queue_updated',
        'payload': {
          'items': [
            {
              'messageId': 'qm_1',
              'position': 0,
              'text': 'First queued follow-up prompt after current turn',
              'state': 'queued',
              'sendActionHint': 'steer',
              'editable': true,
            },
            {
              'messageId': 'qm_2',
              'position': 1,
              'text': 'Second queued prompt verifying overflow safety',
              'state': 'queued',
              'sendActionHint': 'queue',
              'editable': true,
            },
          ],
          'nextMessageId': 'qm_1',
          'steeringMode': 'steer',
        },
      }));
      tl.applyEvent(EventRecord.fromJson({
        'seq': 9004,
        'ts': 9004,
        'threadId': tid,
        'segmentId': 'seg_1',
        'kind': 'async_question_updated',
        'payload': {
          'question': {
            'itemId': 'aq_stack',
            'text': 'Non-blocking check: should we keep compact spacing on outer screens?',
            'nonBlocking': true,
          },
        },
      }));

      final promptCtrl = TextEditingController();
      addTearDown(promptCtrl.dispose);

      final scenarios = <({String label, Size size, double bottomPad, double imeInset})>[
        (
          label: 'cover 344.6x777.8',
          size: const Size(344.6, 777.8),
          bottomPad: 24.0,
          imeInset: 0.0,
        ),
        (
          label: 'cover 344.6x777.8 + IME',
          size: const Size(344.6, 777.8),
          bottomPad: 0.0,
          imeInset: 260.0,
        ),
        (
          label: 'compact 320x568',
          size: const Size(320.0, 568.0),
          bottomPad: 16.0,
          imeInset: 0.0,
        ),
        (
          label: 'compact 320x568 + IME',
          size: const Size(320.0, 568.0),
          bottomPad: 0.0,
          imeInset: 240.0,
        ),
      ];

      for (final sc in scenarios) {
        tester.view.physicalSize = sc.size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        promptCtrl.clear();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            builder: (context, inner) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                padding: EdgeInsets.only(bottom: sc.bottomPad),
                viewPadding: EdgeInsets.only(bottom: sc.bottomPad),
                viewInsets: EdgeInsets.only(bottom: sc.imeInset),
              ),
              child: inner ?? const SizedBox.shrink(),
            ),
            home: Scaffold(
              resizeToAvoidBottomInset: true,
              body: ConversationPane(
                controller: ctrl,
                promptController: promptCtrl,
                strings: sEn,
                showBackButton: true,
                autoDrainQueue: false,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(tester.takeException(), isNull, reason: sc.label);
        expect(
          find.byKey(const Key('conversation_bottom_panels_scroll')),
          findsOneWidget,
          reason: sc.label,
        );

        final visibleBottom = sc.size.height - sc.imeInset;
        final bubbleFinder = find.byKey(const Key('composer_bubble'));
        final inputFinder = find.byKey(const Key('prompt_input_field'));
        expect(bubbleFinder, findsOneWidget, reason: sc.label);
        expect(inputFinder, findsOneWidget, reason: sc.label);

        final bubbleRect = tester.getRect(bubbleFinder);
        expect(bubbleRect.top, greaterThanOrEqualTo(0.0), reason: sc.label);
        expect(
          bubbleRect.bottom,
          lessThanOrEqualTo(visibleBottom - sc.bottomPad + 0.5),
          reason: sc.label,
        );
        expect(bubbleRect.height, greaterThanOrEqualTo(44.0), reason: sc.label);

        // Composer remains interactive and accepts text input.
        await tester.tap(inputFinder);
        await tester.enterText(inputFinder, 'reply ok');
        await tester.pump();
        expect(promptCtrl.text, 'reply ok', reason: sc.label);
        expect(tester.takeException(), isNull, reason: sc.label);

        // UX-P1-01: In the non-IME cover-screen stack, dragging directly on a
        // queued item drives the outer scroll view to reveal AsyncQuestionCard.
        if (sc.label == 'cover 344.6x777.8') {
          expect(
            find.byKey(const Key('conversation_bottom_panels_scrollbar')),
            findsOneWidget,
          );
          final scrollFinder = find.byKey(
            const Key('conversation_bottom_panels_scroll_view'),
          );
          final outerScroll = tester.widget<SingleChildScrollView>(scrollFinder);
          expect(outerScroll.controller, isNotNull);
          expect(outerScroll.controller!.position.maxScrollExtent, greaterThan(0));
          final queueSection = tester.widget<ServerQueueSection>(
            find.byType(ServerQueueSection),
          );
          expect(queueSection.embedInOuterScroll, isTrue);

          final beforeOffset = outerScroll.controller!.offset;
          await tester.drag(
            find.text('First queued follow-up prompt after current turn'),
            const Offset(0, -320),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            outerScroll.controller!.offset,
            greaterThan(beforeOffset),
            reason: 'Dragging ServerQueueSection row must scroll outer panel',
          );

          final panelBounds = tester.getRect(
            find.byKey(const Key('conversation_bottom_panels_scroll')),
          );
          final skipBtnFinder = find.byKey(const Key('async_question_skip_btn'));
          expect(skipBtnFinder, findsOneWidget);
          final skipRect = tester.getRect(skipBtnFinder);
          expect(skipRect.top, greaterThanOrEqualTo(panelBounds.top - 0.5));
          expect(skipRect.bottom, lessThanOrEqualTo(panelBounds.bottom + 0.5));
          await tester.tap(skipBtnFinder);
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      }
    });

    testWidgets(
        'UI-P2-01: narrow Recent assistant card replaces verbose prefix with compact smart_toy icon',
        (tester) async {
      tester.view.physicalSize = const Size(344.6, 777.8);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final now = DateTime(2026, 12, 20, 12, 0);
      final assistantThread = ThreadSummary(
        threadId: 'th_pa',
        title: 'Home Chat',
        cwd: '/assistant',
        activeSegmentId: 'seg_1',
        activeEngineId: 'codex',
        status: 'running',
        latestSeq: 1,
        workspaceCategory: 'assistant',
        workspaceTitle: 'Personal Assistant',
        createdAt: now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
        updatedAt: now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch,
      );

      for (final strings in [sEn, sZh]) {
        await tester.pumpWidget(_wrap(
          SizedBox(
            width: 344.6,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: TaskHomeThreadRowCard(
                thread: assistantThread,
                selected: false,
                strings: strings,
                showWorkspaceTag: true,
                now: now,
                onTap: () {},
              ),
            ),
          ),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('thread_assistant_icon_th_pa')),
          findsOneWidget,
        );
        expect(
          find.textContaining('${strings.assistantThreadPrefix} · '),
          findsNothing,
        );
        expect(find.text('Personal Assistant'), findsOneWidget);
      }
    });

    testWidgets(
        'UI-P2-02 & UI-P2-03: diff headers prioritize workspace name & basename; binary rows show WCAG-AA Binary/二进制 pill',
        (tester) async {
      // WCAG 2.1 AA contrast check for Binary pill semantic tokens.
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final spec = brightness == Brightness.dark
            ? AppThemeSpec.dark
            : AppThemeSpec.light;
        for (final surface in [spec.colors.card, spec.colors.background]) {
          final bg = _alphaBlend(
            spec.colors.idleTaskSurface,
            surface,
            spec.colors.idleTaskSurface.a,
          );
          final ratio = _contrastRatio(spec.colors.idleTask, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$brightness binary badge ratio was ${ratio.toStringAsFixed(2)}:1',
          );
        }
      }

      tester.view.physicalSize = const Size(344.6, 777.8);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final diffCtrl = WorkspaceDiffController(
        fetchChanges: ({workspaceId, threadId}) async =>
            const WorkspaceChangesSnapshot(
          supported: true,
          entries: [
            WorkspaceChangeEntry(
              path: 'apps/mobile/lib/ui/workspace_diff_sheet.dart',
              status: 'modified',
              area: 'unstaged',
              additions: 5,
              deletions: 2,
            ),
            WorkspaceChangeEntry(
              path: 'assets/logo-preview.png',
              status: 'modified',
              area: 'staged',
              binary: true,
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
        }) async =>
            WorkspaceFileDiffResult.text(
          diff: DiffContent(
            path: path,
            oldText: 'old line\n',
            newText: 'new line\n',
          ),
        ),
      );
      addTearDown(diffCtrl.dispose);

      for (final strings in [sEn, sZh]) {
        await tester.pumpWidget(_wrap(
          Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showWorkspaceDiffSheet(
                context: ctx,
                controller: diffCtrl,
                targetKey: 'ws_p2_${strings.isZh}',
                strings: strings,
                title: 'Alpha Main',
              ),
              child: const Text('open_diff'),
            ),
          ),
        ));
        await tester.tap(find.text('open_diff'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('workspace_diff_sheet_ws_title')),
            findsOneWidget);
        expect(find.text('Alpha Main'), findsOneWidget);
        expect(
          find.byKey(const Key('workspace_diff_binary_badge_staged_assets/logo-preview.png')),
          findsOneWidget,
        );
        expect(find.text(strings.workspaceDiffBinaryBadge), findsOneWidget);
        expect(
          find.byKey(const Key('workspace_diff_binary_badge_unstaged_apps/mobile/lib/ui/workspace_diff_sheet.dart')),
          findsNothing,
        );

        await tester.tap(find.byKey(
          const Key('workspace_diff_entry_unstaged_apps/mobile/lib/ui/workspace_diff_sheet.dart'),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.widget<Text>(find.byKey(const Key('workspace_diff_sheet_file_title'))).data,
          'workspace_diff_sheet.dart',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('workspace_diff_sheet_file_dir'))).data,
          'apps/mobile/lib/ui',
        );

        Navigator.of(tester.element(find.byKey(const Key('workspace_diff_sheet_file_title')))).pop();
        await tester.pumpAndSettle();
      }

      // Narrow single-file DiffViewerPage AppBar prioritizes basename + dir subtitle.
      await tester.pumpWidget(_wrap(
        DiffViewerPage(
          diffs: const [
            DiffContent(
              path: 'apps/mobile/lib/ui/workspace_diff_sheet.dart',
              oldText: 'final a = 1;\n',
              newText: 'final a = 2;\n',
            ),
          ],
          initialPath: 'apps/mobile/lib/ui/workspace_diff_sheet.dart',
          strings: sEn,
          subtitle: sEn.workspaceDiffReadOnlyHint,
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.widget<Text>(find.byKey(const Key('diff_viewer_appbar_title'))).data,
        'workspace_diff_sheet.dart',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('diff_viewer_appbar_subtitle'))).data,
        'apps/mobile/lib/ui',
      );
    });

    testWidgets(
        'UI-P2-04: 344.6dp running composer with Stop+Steer+Queue keeps model chip readable with zero overflow',
        (tester) async {
      final promptCtrl = TextEditingController(text: 'Follow up instruction');
      final focusNode = FocusNode();
      addTearDown(promptCtrl.dispose);
      addTearDown(focusNode.dispose);

      for (final width in [344.6, 320.0]) {
        tester.view.physicalSize = Size(width, 600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(_wrap(
          Align(
            alignment: Alignment.bottomCenter,
            child: UnifiedComposerBar(
              controller: promptCtrl,
              focusNode: focusNode,
              strings: sEn,
              connected: true,
              running: true,
              sending: false,
              hasAttachments: false,
              canQueue: true,
              canSteer: true,
              onSteer: () {},
              statusColor: const Color(0xFF0F766E),
              statusProgress: 0.42,
              modelLabel: 'GPT-5.4',
              thoughtSubLabel: 'High',
              modelBrandAsset: 'assets/brands/openai.svg',
              onModelTap: () {},
              onAddTap: () {},
              onSend: () {},
              onQueue: () {},
              onStop: () {},
            ),
          ),
        ));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull, reason: 'width=$width');
        expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);
        expect(find.byKey(const Key('steer_prompt_btn')), findsOneWidget);
        expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);

        final modelTextFinder = find.descendant(
          of: find.byKey(const Key('composer_model_chip')),
          matching: find.text('GPT-5.4'),
        );
        expect(modelTextFinder, findsOneWidget);
        if (width >= 344.0) {
          expect(tester.getRect(modelTextFinder).width, greaterThan(45.0));
        }
      }
    });

    testWidgets(
        'UI-P2-05: 220dp compact project group header expands + button hit target to >=44x44dp with zero overflow',
        (tester) async {
      final item = TaskHomeItem.projectGroup(
        project: const ProjectDescriptor(
          projectId: 'proj_alpha',
          name: 'Alpha Core Engineering',
          kind: 'git',
          rootPath: '/repo/alpha',
        ),
        workspaceCount: 12,
        running: 2,
        waiting: 1,
        unread: 3,
        collapsed: false,
      );

      for (final strings in [sEn, sZh]) {
        await tester.pumpWidget(_wrap(
          SizedBox(
            width: 220,
            child: TaskHomeProjectGroupHeader(
              item: item,
              strings: strings,
              compact: true,
              canCreateWorkspace: true,
              onToggle: () {},
              onCreateWorkspace: () {},
            ),
          ),
        ));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final btnSize =
            tester.getSize(find.byKey(const Key('project_add_ws_proj_alpha')));
        expect(btnSize.width, greaterThanOrEqualTo(44.0));
        expect(btnSize.height, greaterThanOrEqualTo(44.0));
      }
    });

    testWidgets(
        'UX-P2-01..06: interrupt title, rename basenames, compact jump orb, concise minimized hints, conflict localization, and no duplicate single-file diff path',
        (tester) async {
      // UX-P2-01: concise interrupt confirmation title avoids orphan wrap on 344.6dp
      expect(sZh.serverQueueInterruptConfirmTitle, '打断并立即发送？');
      expect(sEn.serverQueueInterruptConfirmTitle, 'Interrupt and send?');

      // UX-P2-04: concise minimized card hints drop verbose tap-to-expand suffix
      expect(sZh.minimizedApprovalHint('Run tests'), 'Run tests · 待处理');
      expect(sEn.minimizedApprovalHint('Run tests'), 'Run tests · Pending');
      expect(sZh.minimizedQuestionHint('Pick mode'), 'Pick mode · 待回答');
      expect(sEn.minimizedQuestionHint('Pick mode'), 'Pick mode · Question pending');
      expect(sZh.minimizedPlanHint('Refactor'), 'Refactor · 待审批计划');
      expect(sEn.minimizedPlanHint('Refactor'), 'Refactor · Plan pending');

      // UX-P2-05: conflict / stale_version / queue_conflict map cleanly in ZH & EN
      for (final raw in [
        'conflict',
        'queue_conflict',
        'stale_version',
        'KiteonClientException(QUEUE_REFUSED: conflict: Queue item changed on desktop)',
        'Queue item changed on desktop',
      ]) {
        expect(formatUserFriendlyError(raw, sZh), sZh.errQueueConflict, reason: raw);
        expect(formatUserFriendlyError(raw, sEn), sEn.errQueueConflict, reason: raw);
      }
      expect(
        formatUserFriendlyError('KiteonClientException(QUEUE_REFUSED: policy)', sZh),
        sZh.errQueueRefused,
      );

      // UX-P2-02: rename subtitle prioritizes basenames in same-dir & cross-dir cases
      tester.view.physicalSize = const Size(344.6, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_wrap(
        SizedBox(
          width: 344.6,
          height: 300,
          child: WorkspaceChangesGroupedList(
            entries: const [
              WorkspaceChangeEntry(
                path: 'apps/mobile/lib/ui/new_panel_name.dart',
                oldPath: 'apps/mobile/lib/ui/old_panel_name.dart',
                status: 'renamed',
                area: 'staged',
              ),
              WorkspaceChangeEntry(
                path: 'packages/daemon/src/renamed_b.ts',
                oldPath: 'packages/core/src/renamed_a.ts',
                status: 'renamed',
                area: 'unstaged',
              ),
            ],
            strings: sEn,
            onSelect: (_) {},
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('old_panel_name.dart → new_panel_name.dart'), findsOneWidget);
      expect(find.text('…/renamed_a.ts → …/renamed_b.ts'), findsOneWidget);

      // UX-P2-03: DraggableJumpOrb renders compact 34x34dp button
      await tester.pumpWidget(_wrap(
        LayoutBuilder(
          builder: (_, box) => Stack(
            children: [
              DraggableJumpOrb(
                threadId: 'th_orb',
                strings: sEn,
                viewport: box,
                snapRight: true,
                top: null,
                onSnapped: (_, __) {},
                onTapJumpToBottom: () {},
                onLongPressQuickActions: () {},
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final orbSize = tester.getSize(find.byKey(const Key('scroll_to_bottom_btn')));
      expect(orbSize.width, 34.0);
      expect(orbSize.height, 34.0);

      // UX-P2-06: WorkspaceFileDiffBody omits redundant full path inside single-file card header
      await tester.pumpWidget(_wrap(
        const WorkspaceFileDiffBody(
          result: WorkspaceFileDiffResult.text(
            diff: DiffContent(
              path: 'apps/mobile/lib/ui/workspace_diff_sheet.dart',
              oldText: 'final a = 1;\n',
              newText: 'final a = 2;\n',
            ),
          ),
          loading: false,
          error: null,
          strings: sEn,
          codeHighlightEnabled: false,
          onRetry: _noop,
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('apps/mobile/lib/ui/workspace_diff_sheet.dart'), findsNothing);
      expect(find.text('+1'), findsOneWidget);
      expect(find.text('-1'), findsOneWidget);
      expect(find.byIcon(Icons.copy_outlined), findsOneWidget);
    });

    testWidgets('P2-U1..U4: unfolded Approve badge, wide engine chip, sidebar width & compact connector row', (tester) async {
      const sEn = KiteonStrings(false);
      const sZh = KiteonStrings(true);

      // P2-U1: compact English badge fits cleanly without ellipsis in 2-pane header
      expect(sEn.multiPaneNeedsInputBadge, 'Approve');
      expect(sZh.multiPaneNeedsInputBadge, '待审批');

      // P2-U3: unfolded wide default sidebar widens to 272-280dp while keeping 220dp min drag
      expect(defaultWideSidebarWidth(711.4), inInclusiveRange(272.0, 280.0));
      expect(resolveWideSidebarWidth(711.4, null), inInclusiveRange(272.0, 280.0));
      expect(resolveWideSidebarWidth(711.4, 220.0), kiteonSidebarMinWidth);
      expect(defaultWideSidebarWidth(600.0), 232.0);

      // P2-U3 & P2-U4: multi-connector compact row places connector tag + time on Row 2
      // and renders cleanly with zero overflow at both 276dp (default wide) and 220dp (min drag).
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final thread = ThreadSummary(
        threadId: 'th_orca_u3',
        title: 'Alpha Main Session',
        cwd: '/repo/alpha',
        activeSegmentId: 'seg_1',
        activeEngineId: 'codex',
        status: 'idle',
        latestSeq: 1,
        createdAt: nowMs - 120000,
        updatedAt: nowMs - 120000,
        connectorId: 'orca',
        connectorName: 'Orca',
      );
      for (final w in [276.0, 220.0]) {
        await tester.pumpWidget(_wrap(
          SizedBox(
            width: w,
            child: TaskHomeCompactThreadRow(
              thread: thread,
              selected: false,
              showConnectorTag: true,
              strings: sEn,
              paneBadgeNumber: 1,
              onTap: _noop,
            ),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'No overflow at sidebar width $w');
        expect(find.text('Alpha Main Session'), findsOneWidget);
        expect(find.byKey(const Key('compact_thread_connector_tag_th_orca_u3')), findsOneWidget);
        final titleTop = tester.getTopLeft(find.text('Alpha Main Session')).dy;
        final tagTop = tester.getTopLeft(find.byKey(const Key('compact_thread_connector_tag_th_orca_u3'))).dy;
        expect(tagTop, greaterThan(titleTop), reason: 'Connector badge sits on secondary row so title gets full width');
      }

      // P2-U2: wide new-thread dialog engine chips expand beyond hardcoded 210dp
      final hostStore = HostStore(InMemoryKeyValueStore());
      final host = HostProfile(
        daemonId: 'd_u2_wide',
        daemonName: 'Wide Hub',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_u2_wide',
        addedAt: 1000,
      );
      await hostStore.saveHost(host);
      final aggCaps = BackendCapabilitiesSnapshot(
        schemaVersion: 1,
        backendId: 'aggregate',
        displayName: 'Multi-Backend Hub',
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'ACP + Orca',
        deleteSemantics: ThreadDeleteSemantics.delete,
        capabilities: _allNative,
        connectors: const [
          ConnectorCapabilitySummary(
            connectorId: 'acp',
            displayName: 'Native ACP Host',
            status: ConnectorHealthStatus.online,
            continuityMode: BackendContinuityMode.headlessLocal,
            protocolSummary: 'ACP',
            deleteSemantics: ThreadDeleteSemantics.delete,
            capabilities: _allNative,
          ),
          ConnectorCapabilitySummary(
            connectorId: 'orca',
            displayName: 'Orca',
            status: ConnectorHealthStatus.online,
            continuityMode: BackendContinuityMode.liveDesktop,
            protocolSummary: 'Orca E2EE v2',
            deleteSemantics: ThreadDeleteSemantics.archive,
            capabilities: _allNative,
          ),
        ],
      );
      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _P2U2FakeClient(opts, caps: aggCaps),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);

      tester.view.physicalSize = const Size(711, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_wrap(
        Center(
          child: CreateThreadDialog(
            controller: ctrl,
            strings: sEn,
            recentWorkspaces: const ['/repo/alpha'],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final chipBoxFinder = find.descendant(
        of: find.byKey(const Key('new_thread_engine_kconn::acp::agy')),
        matching: find.byType(ConstrainedBox),
      );
      final chipMaxW = tester.widgetList<ConstrainedBox>(chipBoxFinder)
          .map((b) => b.constraints.maxWidth)
          .where((w) => w.isFinite)
          .fold<double>(0.0, math.max);
      expect(chipMaxW, greaterThan(210.0));
      expect(find.text('Antigravity (agy) · Native ACP Host'), findsOneWidget);
    });
  });
}

class _P2U2FakeClient extends DemoKiteonClient {
  _P2U2FakeClient(super.options, {required this.caps});
  final BackendCapabilitiesSnapshot caps;

  @override
  Future<BackendCapabilitiesSnapshot> getCapabilities() async => caps;

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        defaultEngineId: 'kconn::acp::agy',
        engines: [
          EngineDescriptor(
            id: 'kconn::acp::agy',
            name: 'Antigravity (agy)',
            isDefault: true,
            connectorId: 'acp',
            connectorName: 'Native ACP Host',
          ),
          EngineDescriptor(
            id: 'kconn::orca::codex',
            name: 'Codex',
            isDefault: false,
            connectorId: 'orca',
            connectorName: 'Orca',
          ),
        ],
      );
}

void _noop() {}
