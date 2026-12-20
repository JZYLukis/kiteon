import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/home_needs_attention_strip.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';
import 'package:kiteon_mobile/ui/work_item_list_view.dart';

import 'work_item_test_support.dart';

class _MixedListClient extends WorkItemFakeClient {
  _MixedListClient(super.options) : super(workItemsEnabled: true);

  final List<bool> needsOnlyCalls = [];
  int listCalls = 0;

  @override
  Future<WorkItemsListResult> listWorkItems({
    String? workspaceId,
    String? threadId,
    String? ownerId,
    bool needsAttentionOnly = false,
    String? closedCursor,
    bool closedOnly = false,
  }) async {
    listCalls += 1;
    needsOnlyCalls.add(needsAttentionOnly);
    final items = <WorkItemSummary>[
      detail.summary,
      if (!needsAttentionOnly) ...[
        makeItemDetail(
          itemId: 'itm_30',
          number: 30,
          title: 'Active task',
          status: WorkItemStatus.inProgress,
        ).summary,
        makeItemDetail(
          itemId: 'itm_31',
          number: 31,
          title: 'Planned task',
          status: WorkItemStatus.planned,
        ).summary,
        makeItemDetail(
          itemId: 'itm_32',
          number: 32,
          title: 'Closed task',
          status: WorkItemStatus.done,
        ).summary,
      ],
    ];
    return WorkItemsListResult(supported: true, items: items);
  }
}

void main() {
  const sEn = KiteonStrings(false);

  testWidgets('renders 0px SizedBox when nothing needs attention',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: false);
    final ctrl = await connectFakeController(client, selectThread: false);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: HomeNeedsAttentionStrip(
          controller: ctrl,
          strings: sEn,
          onOpenThread: (_) {},
          onOpenWorkItem: (_) {},
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home_needs_attention_strip')), findsNothing);
  });

  testWidgets('P0-1: does not poison list cache and reloads after clear()',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final client = _MixedListClient(opts);
    final ctrl = await connectFakeController(client, selectThread: false);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: Column(
          children: [
            HomeNeedsAttentionStrip(
              controller: ctrl,
              strings: sEn,
              onOpenThread: (_) {},
              onOpenWorkItem: (_) {},
            ),
            Expanded(
              child: WorkItemListView(
                controller: ctrl.workItemController,
                workspaceId: 'ws_bot',
                strings: sEn,
                onSelectItem: (_) {},
              ),
            ),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Must fetch full list (needsAttentionOnly == false) so other groups remain.
    expect(client.needsOnlyCalls, isNotEmpty);
    expect(client.needsOnlyCalls.every((v) => v == false), isTrue);
    expect(find.text('Active task'), findsOneWidget);
    expect(find.text('Closed task'), findsOneWidget);

    // After clear() (disconnect/reconnect) + new attention event, reloads cleanly.
    final beforeClear = client.listCalls;
    ctrl.workItemController.clear();
    await tester.pumpAndSettle();
    client.emitAttention({'ws_bot': 1});
    await tester.pumpAndSettle();
    expect(client.listCalls, greaterThan(beforeClear));
    expect(find.byKey(const Key('attention_item_28')), findsOneWidget);
  });

  testWidgets('P0-2: 344x778 narrow tap opens detail sheet with item title',
      (tester) async {
    tester.view.physicalSize = const Size(344, 778);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client, selectThread: false);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(body: TaskHomeShell(controller: ctrl, strings: sEn)),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('attention_item_28')), findsOneWidget);
    await tester.tap(find.byKey(const Key('attention_item_28')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_detail_sheet')), findsOneWidget);
    expect(find.byKey(const Key('work_item_detail_body')), findsOneWidget);
    expect(find.text('Phase 3 acceptance check'), findsWidgets);
    expect(find.text('Failed to load items'), findsNothing);
    expect(client.getWorkItemRefs, contains('itm_28'));
  });

  testWidgets('merges Bot items and routes unfolded 711dp tap to Inspector',
      (tester) async {
    tester.view.physicalSize = const Size(711, 770);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client, selectThread: false);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(body: TaskHomeShell(controller: ctrl, strings: sEn)),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('home_needs_attention_strip')), findsOneWidget);
    expect(find.byKey(const Key('attention_item_28')), findsOneWidget);

    await tester.tap(find.byKey(const Key('attention_item_28')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
    expect(find.byKey(const Key('work_item_detail_body')), findsOneWidget);
  });

  testWidgets('filters out snoozed Bot items', (tester) async {
    final opts = await makeFakeClientOptions();
    final now = DateTime.fromMillisecondsSinceEpoch(1766000000000);
    final snoozed = WorkItemDetail(
      summary: WorkItemSummary(
        itemId: 'itm_99',
        number: 99,
        ownerId: 'bot_1',
        workspaceId: 'ws_bot',
        title: 'Snoozed item',
        status: WorkItemStatus.needsAttention,
        needsAttention: true,
        snoozedUntil: 1766009999000,
        version: 1,
        lastActivityAt: 1766000000000,
        createdAt: 1766000000000,
        updatedAt: 1766000000000,
      ),
      links: const [],
      events: const [],
      capabilities: const WorkItemCapabilities(canReplyToPrompt: true),
    );
    final client = WorkItemFakeClient(
      opts,
      workItemsEnabled: true,
      initialDetail: snoozed,
    );
    final ctrl = await connectFakeController(client, selectThread: false);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: HomeNeedsAttentionStrip(
          controller: ctrl,
          strings: sEn,
          now: now,
          onOpenThread: (_) {},
          onOpenWorkItem: (_) {},
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('attention_item_99')), findsNothing);
    expect(find.byKey(const Key('home_needs_attention_strip')), findsNothing);
  });
}
