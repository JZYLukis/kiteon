import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/home_needs_attention_strip.dart';
import 'package:kiteon_mobile/ui/work_item_banner.dart';
import 'package:kiteon_mobile/ui/work_item_decision_card.dart';
import 'package:kiteon_mobile/ui/work_item_status_widgets.dart';

import 'work_item_test_support.dart';

Color _blend(Color fg, Color bg) => Color.alphaBlend(fg, bg);

double _srgbToLinear(double c) =>
    c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _srgbToLinear(c.r) +
    0.7152 * _srgbToLinear(c.g) +
    0.0722 * _srgbToLinear(c.b);

double _contrastRatio(Color fg, Color bg) {
  final l1 = _luminance(_blend(fg, bg));
  final l2 = _luminance(bg);
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

WorkItemDecisionPrompt _fiveQuestionPrompt() => WorkItemDecisionPrompt(
      promptId: 'p_5q',
      createdAt: 1766000000000,
      questions: [
        for (var i = 1; i <= 5; i++)
          WorkItemDecisionQuestion(
            prompt: 'Question $i decision scope?',
            options: [
              WorkItemDecisionOption(
                label: 'Option A$i',
                recommended: i == 1,
              ),
              WorkItemDecisionOption(label: 'Option B$i'),
            ],
          ),
      ],
    );

class _SevenAttentionClient extends WorkItemFakeClient {
  _SevenAttentionClient(super.options) : super(workItemsEnabled: true);

  @override
  Future<WorkItemsListResult> listWorkItems({
    String? workspaceId,
    String? threadId,
    String? ownerId,
    bool needsAttentionOnly = false,
    String? closedCursor,
    bool closedOnly = false,
  }) async {
    return WorkItemsListResult(
      supported: true,
      items: [
        for (var i = 1; i <= 7; i++)
          makeItemDetail(
            itemId: 'itm_$i',
            number: i,
            title: 'Attention item #$i needing quick confirmation',
            status: WorkItemStatus.needsAttention,
          ).summary,
      ],
    );
  }
}

void main() {
  const sZh = KiteonStrings(true);

  test('WCAG 2.1 AA >= 4.50:1 for all 11 previously failing Light/Dark pairs',
      () {
    const light = AppThemeSpec.light;
    const dark = AppThemeSpec.dark;
    final lc = light.colors;
    final dc = dark.colors;

    // 1 & 2: Selected AssistantWorkspaceRow Amber badge (opaque card/bg).
    expect(_contrastRatio(lc.warning, lc.card), greaterThanOrEqualTo(4.5));
    expect(
      _contrastRatio(dc.warning, dc.background),
      greaterThanOrEqualTo(4.5),
    );

    // 3, 4 & 5: WorkItemGroupLabel full-opacity counts.
    expect(
      _contrastRatio(lc.warning, const Color(0xFFFAFAFA)),
      greaterThanOrEqualTo(4.5),
    );
    expect(
      _contrastRatio(lc.brandAccentBright, const Color(0xFFFAFAFA)),
      greaterThanOrEqualTo(4.5),
    );
    expect(
      _contrastRatio(dc.warning, const Color(0xFF2B2B2B)),
      greaterThanOrEqualTo(4.5),
    );

    // 6 & 7: Light WorkItemStatusPill done on sheetBg and header.
    final lightDoneFg = workItemStatusPillForeground(
      WorkItemStatus.done,
      lc,
      false,
    );
    final lightDoneBgSheet = _blend(
      lightDoneFg.withValues(alpha: 0.08),
      const Color(0xFFFAFAFA),
    );
    final lightDoneBgHeader = _blend(
      lightDoneFg.withValues(alpha: 0.08),
      lc.header,
    );
    expect(
      _contrastRatio(lightDoneFg, lightDoneBgSheet),
      greaterThanOrEqualTo(4.5),
    );
    expect(
      _contrastRatio(lightDoneFg, lightDoneBgHeader),
      greaterThanOrEqualTo(4.5),
    );

    // 8: Dark WorkItemStatusPill canceled on sheetBg.
    final darkCancelFg = workItemStatusPillForeground(
      WorkItemStatus.canceled,
      dc,
      true,
    );
    final darkCancelBg = _blend(
      darkCancelFg.withValues(alpha: 0.12),
      dc.card,
    );
    expect(
      _contrastRatio(darkCancelFg, darkCancelBg),
      greaterThanOrEqualTo(4.5),
    );

    // 9: Light WorkItemQuickReplyChips sent status on warning@0.06 over sheetBg.
    final warnStripBg = _blend(
      lc.warning.withValues(alpha: 0.06),
      const Color(0xFFFAFAFA),
    );
    expect(
      _contrastRatio(workItemSuccessTextColor(lc, false), warnStripBg),
      greaterThanOrEqualTo(4.5),
    );

    // 10: Light WorkItemQuickReplyChips Answer chip on opaque card.
    expect(
      _contrastRatio(lc.brandAccent, lc.card),
      greaterThanOrEqualTo(4.5),
    );

    // 11: Dark submitError / comment error banner.
    final darkErrBg = _blend(dc.destructive.withValues(alpha: 0.10), dc.card);
    expect(
      _contrastRatio(const Color(0xFFFF9A9A), darkErrBg),
      greaterThanOrEqualTo(4.5),
    );
  });

  testWidgets(
      'Track 2 P1-1 & P2-2: 344.6x777.8 @ 1.35x Bot header keeps readable title and folds search',
      (tester) async {
    tester.view.physicalSize = const Size(344.6, 777.8);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);

    client.emitAttention({'ws_bot': 12});
    await ctrl.selectThread(WorkItemFakeClient.botThread.threadId);
    await tester.pumpAndSettle();

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(344.6, 777.8),
          textScaler: TextScaler.linear(1.35),
        ),
        child: Scaffold(
          body: ConversationPane(
            controller: ctrl,
            promptController: promptCtrl,
            strings: sZh,
            showBackButton: true,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final itemsBtn = find.byKey(const Key('header_work_items_btn'));
    expect(itemsBtn, findsOneWidget);
    expect(tester.getSize(itemsBtn).height, greaterThanOrEqualTo(36));

    // Search is folded into overflow menu on < 380dp Bot header.
    expect(find.byKey(const Key('toggle_search_btn')), findsNothing);
    final trigger = find.byKey(const Key('workspace_tab_dropdown_trigger'));
    expect(tester.getSize(trigger).width, greaterThanOrEqualTo(90));

    await tester.tap(find.byKey(const Key('conversation_more_menu')));
    await tester.pumpAndSettle();
    expect(find.text(sZh.searchInThread), findsOneWidget);
  });

  testWidgets(
      'Track 2 P2-1: WorkItemDecisionCard survives h=160 @ 1.35x with banners and Other expanded',
      (tester) async {
    final prompt = _fiveQuestionPrompt();
    final draft = WorkItemPromptDraft(
      otherSelectedByQuestion: {4: true},
      otherTextByQuestion: {4: 'Custom direction'},
      currentQuestionIndex: 4,
    );

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.dark),
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(344.6, 777.8),
          textScaler: TextScaler.linear(1.35),
        ),
        child: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 344.6,
              height: 160,
              child: WorkItemDecisionCard(
                itemId: 'itm_5q',
                prompt: prompt,
                capabilities: const WorkItemCapabilities(
                  canReplyToPrompt: true,
                  supportsPlainComment: true,
                ),
                draft: draft,
                strings: sZh,
                submitting: false,
                conflictNotice: 'Remote item changed, reloaded latest prompt.',
                submitError: 'Network timeout while sending decision reply.',
                maxHeight: 160,
                onDraftChanged: () {},
                onSubmit: () {},
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final cardRect = tester.getRect(find.byKey(const Key('work_item_decision_card')));
    final sendBtn = find.byKey(const Key('work_item_send_answer_btn'));
    expect(sendBtn, findsOneWidget);
    expect(tester.getRect(sendBtn).bottom, lessThanOrEqualTo(cardRect.bottom + 0.5));
  });

  testWidgets(
      'Track 2 P2-2 & P2-3: HomeNeedsAttentionStrip bounds 7+ items and meets 36dp targets',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final client = _SevenAttentionClient(opts);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);
    client.emitAttention({'ws_bot': 7});
    await tester.pump();
    await ctrl.workItemController.loadList(workspaceId: 'ws_bot', force: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 320,
          child: HomeNeedsAttentionStrip(
            controller: ctrl,
            strings: sZh,
            onOpenThread: (_) {},
            onOpenWorkItem: (_) {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(
      tester.getSize(find.byKey(const Key('home_needs_attention_toggle'))).height,
      greaterThanOrEqualTo(36),
    );
    expect(
      tester
          .getSize(find.byKey(const Key('home_needs_attention_expand_more')))
          .height,
      greaterThanOrEqualTo(36),
    );

    await tester.tap(find.byKey(const Key('home_needs_attention_expand_more')));
    await tester.pumpAndSettle();
    final expandedHeight =
        tester.getSize(find.byKey(const Key('home_needs_attention_strip'))).height;
    expect(expandedHeight, lessThanOrEqualTo(320));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Track 2 P2-2: WorkItemBanner meets 36dp collapse/expand targets',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemBanner(
          count: 2,
          firstItemTitle: 'Approve release',
          strings: sZh,
          onOpen: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final collapseBtn = find.byKey(const Key('work_item_banner_collapse'));
    expect(tester.getSize(collapseBtn).width, greaterThanOrEqualTo(36));
    expect(tester.getSize(collapseBtn).height, greaterThanOrEqualTo(36));

    await tester.tap(collapseBtn);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const Key('work_item_banner_expand'))).height,
      greaterThanOrEqualTo(36),
    );
  });
}
