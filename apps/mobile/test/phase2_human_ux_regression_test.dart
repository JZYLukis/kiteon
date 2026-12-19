import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/server_queue_controller.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/workspace_diff_controller.dart';
import 'package:kiteon_mobile/ui/composer_dual_control_pills.dart';
import 'package:kiteon_mobile/ui/multi_pane_cockpit.dart';
import 'package:kiteon_mobile/ui/server_queue_section.dart';
import 'package:kiteon_mobile/ui/task_home_list_items.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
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
}
