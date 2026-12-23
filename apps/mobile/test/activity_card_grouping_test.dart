import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/activity_card_widgets.dart';
import 'package:kiteon_mobile/ui/activity_update_group_row.dart';
import 'package:kiteon_mobile/ui/conversation_turn_model.dart';

TimelineEntry _cardEntry(
  String id,
  ActivityCardKind kind, {
  required bool collapsible,
  ActivityCardTone tone = ActivityCardTone.neutral,
  String title = 'Update',
  String? targetItemRef,
  String? body,
  List<ActivityCardMailEntry> mailEntries = const [],
}) =>
    TimelineEntry(
      id: id,
      seq: id.hashCode.abs() % 1000,
      kind: TimelineEntryKind.activityCard,
      activityCard: ActivityCardPayload(
        cardId: id,
        cardKind: kind,
        collapsible: collapsible,
        title: title,
        timestamp: 1766000000000,
        tone: tone,
        targetItemRef: targetItemRef,
        body: body,
        mailEntries: mailEntries,
      ),
    );

void main() {
  const sEn = KiteonStrings(false);

  test('2+ consecutive collapsible cards group into CollapsedUpdatesDisplayItem',
      () {
    final items = buildConversationDisplayItems(
      [
        _cardEntry('c1', ActivityCardKind.workItemNote,
            collapsible: true, title: 'Created #1'),
        _cardEntry('c2', ActivityCardKind.waitEnded,
            collapsible: true, title: 'Wait ended'),
        _cardEntry('c3', ActivityCardKind.toolAdded,
            collapsible: true, title: 'Tool added'),
      ],
      threadIsRunning: false,
    );
    expect(items.length, 1);
    expect(items.first, isA<CollapsedUpdatesDisplayItem>());
    expect((items.first as CollapsedUpdatesDisplayItem).entries.length, 3);
  });

  test('work_item_prompt, error tone, and user messages never collapse', () {
    final items = buildConversationDisplayItems(
      [
        _cardEntry('c1', ActivityCardKind.workItemNote, collapsible: true),
        _cardEntry('c2', ActivityCardKind.waitEnded, collapsible: true),
        _cardEntry('p1', ActivityCardKind.workItemPrompt,
            collapsible: false, title: 'Needs decision', targetItemRef: '28'),
        _cardEntry('c3', ActivityCardKind.toolAdded, collapsible: true),
        _cardEntry('e1', ActivityCardKind.automation,
            collapsible: false, tone: ActivityCardTone.error, title: 'Failed'),
        const TimelineEntry(
          id: 'u1',
          seq: 99,
          kind: TimelineEntryKind.userMessage,
          text: 'Hello',
        ),
        _cardEntry('c4', ActivityCardKind.workItemNote, collapsible: true),
      ],
      threadIsRunning: false,
    );

    expect(items[0], isA<CollapsedUpdatesDisplayItem>());
    expect(items[1], isA<ActivityCardDisplayItem>());
    expect(
      (items[1] as ActivityCardDisplayItem).item.entry.activityCard?.cardKind,
      ActivityCardKind.workItemPrompt,
    );
    expect(items[2], isA<ActivityCardDisplayItem>()); // lone c3
    expect(items[3], isA<ActivityCardDisplayItem>()); // error card
    expect(items[4], isA<UserMessageDisplayItem>());
    expect(items[5], isA<ActivityCardDisplayItem>()); // lone c4
  });

  testWidgets('WorkItemPromptCard tap invokes onOpenWorkItem', (tester) async {
    String? openedRef;
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: ActivityCardWidget(
          card: const ActivityCardPayload(
            cardId: 'wp_28',
            cardKind: ActivityCardKind.workItemPrompt,
            collapsible: false,
            title: 'Approve Wave 2',
            subtitle: 'Please confirm scope',
            timestamp: 1766000000000,
            tone: ActivityCardTone.attention,
            targetItemRef: '28',
          ),
          strings: sEn,
          onOpenWorkItem: (ref) => openedRef = ref,
        ),
      ),
    ));
    await tester.tap(find.byKey(const Key('activity_prompt_wp_28')));
    await tester.pumpAndSettle();
    expect(openedRef, '28');
  });

  testWidgets('AgentMailCard opens detail sheet with mail entries',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: ActivityCardWidget(
          card: const ActivityCardPayload(
            cardId: 'mail_1',
            cardKind: ActivityCardKind.agentMail,
            collapsible: true,
            senderName: 'Worker A, Worker B',
            title: 'Mail batch',
            timestamp: 1766000000000,
            mailEntries: [
              ActivityCardMailEntry(
                messageId: 'm1',
                senderName: 'Worker A',
                subject: 'Done',
                body: 'All **tests** green.',
              ),
              ActivityCardMailEntry(
                messageId: 'm2',
                senderName: 'Worker B',
                subject: 'Follow-up',
                body: 'Review ready.',
              ),
            ],
          ),
          strings: sEn,
        ),
      ),
    ));
    await tester.tap(find.byKey(const Key('activity_mail_mail_1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('activity_detail_sheet')), findsOneWidget);
    expect(find.textContaining('Worker A · Done'), findsOneWidget);
    expect(find.textContaining('Worker B · Follow-up'), findsOneWidget);
  });

  testWidgets('ActivityUpdateGroupRow toggles expanded state cleanly',
      (tester) async {
    var expanded = false;
    final entries = [
      _cardEntry('c1', ActivityCardKind.workItemNote,
          collapsible: true, title: 'Note 1'),
      _cardEntry('c2', ActivityCardKind.waitEnded,
          collapsible: true, title: 'Wait done'),
    ];
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: StatefulBuilder(
        builder: (context, setState) => Scaffold(
          body: ActivityUpdateGroupRow(
            groupKey: 'updates_c1',
            entries: entries,
            expanded: expanded,
            strings: sEn,
            onToggle: () => setState(() => expanded = !expanded),
            itemBuilder: (_, e) => Text(e.activityCard!.title),
          ),
        ),
      ),
    ));
    expect(find.text('2 updates'), findsOneWidget);
    expect(find.text('Note 1'), findsNothing);
    await tester.tap(find.byKey(const Key('activity_update_group_toggle_updates_c1')));
    await tester.pumpAndSettle();
    expect(find.text('Note 1'), findsOneWidget);
  });
}
