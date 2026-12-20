import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

void main() {
  test('BackendCapabilityExtensions activityCards round-trips cleanly', () {
    final ext = BackendCapabilityExtensions.tryFromJson({
      'workItems': true,
      'activityCards': true,
    });
    expect(ext, isNotNull);
    expect(ext!.activityCards, isTrue);
    expect(ext.toJson(), {'workItems': true, 'activityCards': true});
    expect(
      ext,
      equals(const BackendCapabilityExtensions(
        workItems: true,
        activityCards: true,
      )),
    );
  });

  test('WorkItemSummary quickPrompt round-trips through JSON', () {
    final summary = WorkItemSummary.tryFromJson({
      'itemId': 'itm_28',
      'number': 28,
      'ownerId': 'bot_1',
      'title': 'Ship Wave 2',
      'status': 'needs_attention',
      'needsAttention': true,
      'version': 2,
      'lastActivityAt': 1000,
      'createdAt': 900,
      'updatedAt': 1000,
      'quickPrompt': {
        'promptId': 'e413',
        'questions': [
          {
            'prompt': 'Proceed?',
            'options': [
              {'label': 'Yes', 'detail': 'Ship now', 'recommended': true},
              {'label': 'No'},
            ],
          },
        ],
        'createdAt': 1000,
      },
    });
    expect(summary, isNotNull);
    expect(summary!.quickPrompt?.promptId, 'e413');
    final roundTrip = WorkItemSummary.tryFromJson(summary.toJson());
    expect(roundTrip?.quickPrompt?.questions.single.options.first.recommended, isTrue);
    expect(roundTrip?.quickPrompt?.questions.single.options.first.label, 'Yes');
  });

  test('ActivityCardPayload clamps work_item_prompt and error collapsible to false', () {
    final prompt = ActivityCardPayload.tryFromJson({
      'cardId': 'c1',
      'cardKind': 'work_item_prompt',
      'collapsible': true,
      'title': 'Need ok',
      'timestamp': 1000.9,
      'tone': 'attention',
    });
    expect(prompt, isNotNull);
    expect(prompt!.collapsible, isFalse);
    expect(prompt.timestamp, 1000);

    final errCard = ActivityCardPayload.tryFromJson({
      'cardId': 'c2',
      'cardKind': 'automation',
      'collapsible': true,
      'title': 'Failed',
      'timestamp': 1001,
      'tone': 'error',
    });
    expect(errCard!.collapsible, isFalse);
  });

  test('ThreadTimelineState applies activity_card in-place by cardId and advances seq on unknown events', () {
    final state = ThreadTimelineState(threadId: 'th_1');
    final applied1 = state.applyEvent(const EventRecord(
      seq: 1,
      ts: 100,
      threadId: 'th_1',
      segmentId: 'seg_1',
      kind: 'activity_card',
      payload: {
        'cardId': 'orca-card:n1',
        'cardKind': 'work_item_note',
        'collapsible': true,
        'title': 'Rev 1',
        'timestamp': 100,
      },
    ));
    expect(applied1, isTrue);
    expect(state.entries.length, 1);
    expect(state.entries.first.kind, TimelineEntryKind.activityCard);
    expect(state.entries.first.activityCard?.title, 'Rev 1');
    expect(state.lastSeq, 1);

    // Same cardId updates in-place instead of duplicating
    final applied2 = state.applyEvent(const EventRecord(
      seq: 2,
      ts: 110,
      threadId: 'th_1',
      segmentId: 'seg_1',
      kind: 'activity_card',
      payload: {
        'cardId': 'orca-card:n1',
        'cardKind': 'work_item_prompt',
        'collapsible': false,
        'title': 'Rev 2 Needs You',
        'timestamp': 110,
        'tone': 'attention',
      },
    ));
    expect(applied2, isTrue);
    expect(state.entries.length, 1);
    expect(state.entries.first.activityCard?.title, 'Rev 2 Needs You');
    expect(state.entries.first.activityCard?.collapsible, isFalse);
    expect(state.lastSeq, 2);

    // Unknown event advances seq safely without adding entry
    final appliedUnknown = state.applyEvent(const EventRecord(
      seq: 3,
      ts: 120,
      threadId: 'th_1',
      segmentId: 'seg_1',
      kind: 'future_event_v9',
      payload: {'foo': 'bar'},
    ));
    expect(appliedUnknown, isTrue);
    expect(state.entries.length, 1);
    expect(state.lastSeq, 3);

    // Persistence round-trip preserves activityCard
    final restored = TimelineEntry.tryFromJson(state.entries.first.toJson());
    expect(restored?.activityCard?.cardId, 'orca-card:n1');
    expect(restored?.activityCard?.cardKind, ActivityCardKind.workItemPrompt);
  });
}
