import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/companion_inspector_pane.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';

import 'work_item_test_support.dart';

Widget _app(
  Widget child, {
  Brightness brightness = Brightness.light,
  double bottomInset = 0,
}) =>
    MaterialApp(
      theme: buildKiteonTheme(brightness),
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(344, 778),
          viewInsets: EdgeInsets.only(bottom: bottomInset),
        ),
        child: Scaffold(body: child),
      ),
    );

void main() {
  for (final brightness in [Brightness.light, Brightness.dark]) {
    for (final isZh in [false, true]) {
      testWidgets(
        '344x778 cover screen zero overflow (${brightness.name}, ${isZh ? 'zh' : 'en'})',
        (tester) async {
          tester.view.physicalSize = const Size(344, 778);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final opts = await makeFakeClientOptions();
          final client = WorkItemFakeClient(opts, workItemsEnabled: true);
          final ctrl = await connectFakeController(client);
          addTearDown(ctrl.dispose);
          client.emitAttention({'ws_bot': 2});

          final promptCtrl = TextEditingController();
          addTearDown(promptCtrl.dispose);

          await tester.pumpWidget(_app(
            ConversationPane(
              controller: ctrl,
              promptController: promptCtrl,
              strings: KiteonStrings(isZh),
              showBackButton: true,
            ),
            brightness: brightness,
          ));
          await tester.pumpAndSettle();

          expect(find.byKey(const Key('header_work_items_btn')), findsOneWidget);
          expect(find.byKey(const Key('work_item_banner')), findsOneWidget);
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(const Key('work_item_banner_tap')));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('work_item_detail_sheet')), findsOneWidget);
          expect(find.byKey(const Key('work_item_decision_card')), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('344x778 sheet handles keyboard insets with zero overflow',
      (tester) async {
    tester.view.physicalSize = const Size(344, 778);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(_app(
      ConversationPane(
        controller: ctrl,
        promptController: promptCtrl,
        strings: const KiteonStrings(false),
        showBackButton: true,
      ),
      bottomInset: 260,
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_banner_tap')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('work_item_detail_sheet')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('711x770 unfolded foldable opens right-hand items inspector',
      (tester) async {
    tester.view.physicalSize = const Size(711, 770);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 1});

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: TaskHomeShell(controller: ctrl, strings: const KiteonStrings(false)),
      ),
    ));
    await tester.pumpAndSettle();

    expect(tapMarkdownLink(tester, 'Phase 3 验收'), isTrue);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
    expect(find.byKey(const Key('inspector_tab_items')), findsOneWidget);
    expect(find.byKey(const Key('work_item_detail_body')), findsOneWidget);
    expect(find.byKey(const Key('work_item_detail_sheet')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('non-Orca backend hides items button, banner, and 4th inspector tab',
      (tester) async {
    tester.view.physicalSize = const Size(711, 770);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: false);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: ConversationPane(
          controller: ctrl,
          promptController: promptCtrl,
          strings: const KiteonStrings(false),
          showBackButton: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('header_work_items_btn')), findsNothing);
    expect(find.byKey(const Key('work_item_banner')), findsNothing);

    expect(tapMarkdownLink(tester, 'Phase 3 验收'), isTrue);
    await tester.pumpAndSettle();
    expect(client.getWorkItemRefs, isEmpty);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: CompanionInspectorPane(
          controller: ctrl,
          state: const CompanionInspectorState(
            threadId: 'th_bot',
            tab: CompanionInspectorTab.diff,
          ),
          strings: const KiteonStrings(false),
          onStateChanged: (_) {},
          onClose: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('inspector_tab_diff')), findsOneWidget);
    expect(find.byKey(const Key('inspector_tab_subagent')), findsOneWidget);
    expect(find.byKey(const Key('inspector_tab_plan')), findsOneWidget);
    expect(find.byKey(const Key('inspector_tab_items')), findsNothing);
  });

  test('buildTaskHomeItems pins assistant workspaces with needsAttention first',
      () {
    final items = buildTaskHomeItems(
      threads: const [WorkItemFakeClient.botThread],
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      workspaceHierarchySupported: true,
      workspaces: const [
        WorkItemFakeClient.idleBotWorkspace,
        WorkItemFakeClient.botWorkspace,
      ],
      workItemNeedsAttentionByWorkspace: const {'ws_bot': 2},
    );
    final wsItems = items
        .where((i) => i.kind == TaskHomeItemKind.workspace)
        .map((i) => i.workspace!.workspaceId)
        .toList();
    expect(wsItems, ['ws_bot', 'ws_idle']);
  });
}
