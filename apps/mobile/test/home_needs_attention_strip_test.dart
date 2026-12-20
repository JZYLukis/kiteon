import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/home_needs_attention_strip.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';

import 'work_item_test_support.dart';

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
