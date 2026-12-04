import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/interaction_cards.dart';

Widget _wrapCard(Widget child, {Size size = const Size(390, 800), double textScale = 1.0}) {
  return MaterialApp(
    theme: KiteonTheme.light(),
    home: MediaQuery(
      data: MediaQueryData(size: size, textScaler: TextScaler.linear(textScale)),
      child: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: size.height * 0.85),
            child: SingleChildScrollView(child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  test('extractUnansweredTimelineQuestion handles native lists, JSON strings, answered turns, and dismissals', () {
    // 1. Native List rawInput (direct agy acp daemon)
    final nativeEntries = [
      const TimelineEntry(id: 'u1', seq: 1, kind: TimelineEntryKind.userMessage, text: 'Ask me a color'),
      const TimelineEntry(
        id: 'tc_ask',
        seq: 2,
        kind: TimelineEntryKind.toolCall,
        toolName: 'ask_question',
        title: 'ask_question',
        status: 'completed',
        rawInput: {
          'questions': [
            {
              'question': 'Pick a color',
              'is_multi_select': false,
              'options': ['Red', 'Blue'],
            },
          ],
        },
      ),
      const TimelineEntry(
        id: 'a1',
        seq: 3,
        kind: TimelineEntryKind.assistantTurn,
        text: 'Pick a color\n- [1] Red\n- [2] Blue',
      ),
    ];
    final q1 = extractUnansweredTimelineQuestion(nativeEntries);
    expect(q1, isNotNull);
    expect(q1!.questions.length, equals(1));
    expect(q1.questions.first.question, equals('Pick a color'));
    expect(q1.questions.first.options.map((o) => o.label).toList(), equals(['Red', 'Blue']));

    // Dismissed key hides it
    expect(
      extractUnansweredTimelineQuestion(nativeEntries, dismissedKeys: {q1.dismissKey}),
      isNull,
    );

    // 2. JSON-stringified questions (Paseo bridge sanitizeRawInput)
    final paseoEntries = [
      const TimelineEntry(id: 'u1', seq: 1, kind: TimelineEntryKind.userMessage, text: 'Ask me'),
      const TimelineEntry(
        id: 'tc_paseo_ask',
        seq: 2,
        kind: TimelineEntryKind.toolCall,
        toolName: 'ask_question',
        title: 'ask_question',
        status: 'completed',
        rawInput: {
          'questions': '[{"question":"Deploy target?","is_multi_select":true,"options":["Staging","Prod"]}]',
        },
      ),
    ];
    final q2 = extractUnansweredTimelineQuestion(paseoEntries);
    expect(q2, isNotNull);
    expect(q2!.questions.first.multiSelect, isTrue);
    expect(q2.questions.first.options.map((o) => o.label).toList(), equals(['Staging', 'Prod']));

    // 3. Already answered by userMessage -> null
    final answeredByUser = [
      ...nativeEntries,
      const TimelineEntry(id: 'u2', seq: 4, kind: TimelineEntryKind.userMessage, text: 'Blue'),
    ];
    expect(extractUnansweredTimelineQuestion(answeredByUser), isNull);

    // 4. Already answered inline (non-empty rawOutput or later non-question tool) -> null
    final answeredInline = [
      const TimelineEntry(id: 'u1', seq: 1, kind: TimelineEntryKind.userMessage, text: 'Ask'),
      const TimelineEntry(
        id: 'tc_answered',
        seq: 2,
        kind: TimelineEntryKind.toolCall,
        toolName: 'AskUserQuestion',
        status: 'completed',
        rawInput: {
          'questions': [
            {'question': 'Color?', 'options': ['Red', 'Blue']},
          ],
        },
        rawOutput: 'User answered: Blue',
      ),
    ];
    expect(extractUnansweredTimelineQuestion(answeredInline), isNull);

    final followedByOtherTool = [
      ...nativeEntries,
      const TimelineEntry(
        id: 'tc_other',
        seq: 4,
        kind: TimelineEntryKind.toolCall,
        toolName: 'read_file',
        status: 'completed',
      ),
    ];
    expect(extractUnansweredTimelineQuestion(followedByOtherTool), isNull);

    // 5. Failed ask_question -> null
    final failedAsk = [
      const TimelineEntry(
        id: 'tc_fail',
        seq: 2,
        kind: TimelineEntryKind.toolCall,
        toolName: 'AskUserQuestion',
        status: 'failed',
        rawInput: {
          'questions': [
            {'question': 'Color?', 'options': ['Red']},
          ],
        },
      ),
    ];
    expect(extractUnansweredTimelineQuestion(failedAsk), isNull);
  });

  test('formatQuestionAnswersForPrompt and formatApprovalRawInputPreview format cleanly', () {
    final singlePrompt = formatQuestionAnswersForPrompt(
      const [
        InteractionQuestion(
          question: 'Pick a color',
          options: [InteractionQuestionOption(label: 'Red'), InteractionQuestionOption(label: 'Blue')],
        ),
      ],
      const {'Pick a color': 'Blue'},
    );
    expect(singlePrompt, equals('Blue'));

    final multiPrompt = formatQuestionAnswersForPrompt(
      const [
        InteractionQuestion(header: 'Color', question: 'Pick a color', options: []),
        InteractionQuestion(header: 'Scope', question: 'Which modules?', multiSelect: true, options: []),
      ],
      const {
        'Pick a color': 'Blue',
        'Which modules?': ['Auth', 'Relay'],
      },
    );
    expect(multiPrompt, equals('- Color: Blue\n- Scope: Auth, Relay'));

    final cmdPerm = PendingPermission.fromJson({
      'requestId': 'p_cmd',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'run_command',
      'rawInput': {'CommandLine': 'npm test -- --watch=false', 'Cwd': '/workspace/app'},
      'options': [
        {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
      ],
      'createdAt': 1,
    });
    expect(
      formatApprovalRawInputPreview(cmdPerm),
      equals('npm test -- --watch=false\ncwd: /workspace/app'),
    );
  });

  testWidgets('Approval card shows description and monospace rawInput command preview', (tester) async {
    String? selectedId;
    final perm = PendingPermission.fromJson({
      'requestId': 'perm_cmd_1',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'run_command',
      'description': 'Execute unit test suite in workspace',
      'rawInput': {'CommandLine': 'flutter test test/interaction_cards_test.dart'},
      'options': [
        {'optionId': 'allow', 'name': 'Allow Once', 'kind': 'allow_once'},
        {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
      ],
      'createdAt': 100,
    });

    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: perm,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (id) => selectedId = id,
          onSubmitAnswers: (_, {optionId}) {},
          onCancel: () {},
        ),
      ),
    );

    expect(find.byKey(const Key('permission_description_perm_cmd_1')), findsOneWidget);
    expect(find.byKey(const Key('permission_raw_input_perm_cmd_1')), findsOneWidget);
    expect(find.text('flutter test test/interaction_cards_test.dart'), findsOneWidget);

    await tester.tap(find.byKey(const Key('perm_opt_allow')));
    await tester.pump();
    expect(selectedId, equals('allow'));
  });

  testWidgets('Direct action-ID Question Card (Paseo ZCode repaseo:q:0:*) renders label+description and dispatches optionId', (tester) async {
    String? selectedId;
    final perm = PendingPermission.fromJson({
      'requestId': 'perm_zcode_q',
      'threadId': 't1',
      'segmentId': 's1',
      'title': '[Color] Pick a color',
      'interactionType': 'question',
      'description': 'Select one option to continue.',
      'questions': [
        {
          'header': 'Color',
          'question': 'Pick a color',
          'multiSelect': false,
          'allowOther': false,
          'options': [
            {'label': 'Red', 'description': 'Warm shade', 'optionId': 'repaseo:q:0:0'},
            {'label': 'Blue', 'description': 'Cool shade', 'optionId': 'repaseo:q:0:1'},
          ],
        },
      ],
      'options': [
        {'optionId': 'repaseo:q:0:0', 'name': 'Red\nWarm shade', 'kind': 'allow_once'},
        {'optionId': 'repaseo:q:0:1', 'name': 'Blue\nCool shade', 'kind': 'allow_once'},
        {'optionId': 'repaseo:q:0:decline', 'name': 'Decline', 'kind': 'reject_once'},
      ],
      'createdAt': 100,
    });

    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: perm,
          strings: const KiteonStrings(true),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (id) => selectedId = id,
          onSubmitAnswers: (_, {optionId}) {},
          onCancel: () {},
        ),
      ),
    );

    expect(find.text('等待你的回答'), findsOneWidget);
    expect(find.text('Color'), findsOneWidget);
    expect(find.text('Pick a color'), findsOneWidget);
    expect(find.text('Cool shade'), findsOneWidget);

    await tester.tap(find.byKey(const Key('perm_opt_repaseo:q:0:1')));
    await tester.pump();
    expect(selectedId, equals('repaseo:q:0:1'));

    await tester.tap(find.byKey(const Key('perm_opt_repaseo:q:0:decline')));
    await tester.pump();
    expect(selectedId, equals('repaseo:q:0:decline'));
  });

  testWidgets('Multi-question + multi-select + custom Other Question Card steps and submits structured answers', (tester) async {
    Map<String, Object?>? submittedAnswers;
    final perm = PendingPermission.fromJson({
      'requestId': 'perm_multi_q',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'Setup Questions',
      'interactionType': 'question',
      'questions': [
        {
          'header': 'Features',
          'question': 'Which features should be enabled?',
          'multiSelect': true,
          'allowOther': true,
          'options': [
            {'label': 'Relay', 'description': 'Blind E2EE relay'},
            {'label': 'Cache', 'description': 'Offline timeline cache'},
          ],
        },
        {
          'header': 'Note',
          'question': 'Any custom environment name?',
          'multiSelect': false,
          'allowOther': true,
          'options': [
            {'label': 'Staging'},
            {'label': 'Production'},
          ],
        },
      ],
      'options': const [],
      'createdAt': 100,
    });

    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: perm,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (_) {},
          onSubmitAnswers: (ans, {optionId}) => submittedAnswers = ans,
          onCancel: () {},
        ),
      ),
    );

    expect(find.text('1 of 2'), findsOneWidget);
    expect(find.text('Select all that apply'), findsOneWidget);

    // Select both multi-select options
    await tester.tap(find.byKey(const Key('question_opt_0_0')));
    await tester.tap(find.byKey(const Key('question_opt_0_1')));
    await tester.pump();

    // Advance to step 2
    await tester.tap(find.byKey(const Key('question_next_btn')));
    await tester.pump();
    expect(find.text('2 of 2'), findsOneWidget);

    // Choose Other and type custom text
    await tester.tap(find.byKey(const Key('question_other_opt_1')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('question_other_input_1')), 'canary-west');
    await tester.pump();

    // Submit
    await tester.tap(find.byKey(const Key('question_submit_btn')));
    await tester.pump();

    expect(
      submittedAnswers,
      equals({
        'Which features should be enabled?': ['Relay', 'Cache'],
        'Any custom environment name?': 'canary-west',
      }),
    );
  });

  testWidgets('Plan approval card renders Markdown preview and opens full plan modal sheet', (tester) async {
    final perm = PendingPermission.fromJson({
      'requestId': 'perm_plan_ui',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'Migrate relay layer',
      'interactionType': 'plan',
      'description': '## Migration Plan\n\n1. Update wire types\n2. Roll out mobile cards\n3. Verify E2E tests\n\nExtra details line.',
      'options': [
        {'optionId': 'allow', 'name': 'Approve Plan', 'kind': 'allow_once'},
        {'optionId': 'deny', 'name': 'Request Changes', 'kind': 'reject_once'},
      ],
      'createdAt': 100,
    });

    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: perm,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (_) {},
          onSubmitAnswers: (_, {optionId}) {},
          onCancel: () {},
        ),
      ),
    );

    expect(find.textContaining('Plan Approval'), findsOneWidget);
    expect(find.byKey(const Key('open_full_plan_btn_perm_plan_ui')), findsOneWidget);

    await tester.tap(find.byKey(const Key('open_full_plan_btn_perm_plan_ui')));
    await tester.pumpAndSettle();
    expect(find.text('Migrate relay layer'), findsOneWidget);
  });

  testWidgets('TimelineQuestionBanner submits formatted prompt and supports dismiss + tight viewport 1.4x zero overflow', (tester) async {
    String? sentPrompt;
    var dismissed = false;
    const card = UnansweredTimelineQuestion(
      dismissKey: 'tc_ask:5',
      title: 'Pick a color',
      questions: [
        InteractionQuestion(
          header: 'Color',
          question: 'Pick a color for the banner accent?',
          options: [
            InteractionQuestionOption(label: 'Red', description: 'High visibility warm tone'),
            InteractionQuestionOption(label: 'Blue', description: 'Calm accent matching system theme'),
          ],
        ),
      ],
    );

    await tester.pumpWidget(
      _wrapCard(
        TimelineQuestionBanner(
          questionCard: card,
          strings: const KiteonStrings(true),
          busy: false,
          onSubmitPrompt: (text) => sentPrompt = text,
          onDismiss: () => dismissed = true,
        ),
        size: const Size(360, 320),
        textScale: 1.4,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.byKey(const Key('question_opt_0_1')));
    await tester.tap(find.byKey(const Key('question_opt_0_1')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('question_submit_btn')));
    await tester.tap(find.byKey(const Key('question_submit_btn')));
    await tester.pump();
    expect(sentPrompt, equals('Blue'));

    await tester.ensureVisible(find.byKey(const Key('timeline_question_dismiss_btn')));
    await tester.tap(find.byKey(const Key('timeline_question_dismiss_btn')));
    await tester.pump();
    expect(dismissed, isTrue);
  });

  testWidgets('Audit regressions: duplicate keys, duplicate question text, duplicate option labels, cancelled/error turns, and didUpdateWidget reset', (tester) async {
    // P2-9: cancelled/errored turns stop backward scan; MCP-prefixed ask_question matches
    final erroredTurn = [
      const TimelineEntry(
        id: 'tc_ask_err',
        seq: 1,
        kind: TimelineEntryKind.toolCall,
        toolName: 'mcp__host__ask_question',
        status: 'completed',
        rawInput: {
          'questions': [
            {'question': 'Proceed?', 'options': ['Yes', 'No']},
          ],
        },
      ),
      const TimelineEntry(id: 'err_2', seq: 2, kind: TimelineEntryKind.error, text: 'Interrupted'),
    ];
    expect(extractUnansweredTimelineQuestion(erroredTurn), isNull);
    expect(extractUnansweredTimelineQuestion([erroredTurn.first]), isNotNull);

    final cancelledTurn = [
      erroredTurn.first,
      const TimelineEntry(
        id: 'a_cancel',
        seq: 2,
        kind: TimelineEntryKind.assistantTurn,
        text: 'Stopped',
        stopReason: 'cancelled',
      ),
    ];
    expect(extractUnansweredTimelineQuestion(cancelledTurn), isNull);

    // P1-3: duplicate question text disambiguation
    const dupQuestions = [
      InteractionQuestion(header: 'Primary', question: 'Select region', options: []),
      InteractionQuestion(header: 'Backup', question: 'Select region', options: []),
    ];
    expect(resolveQuestionAnswerKey(dupQuestions, 0), equals('Select region (Primary)'));
    expect(resolveQuestionAnswerKey(dupQuestions, 1), equals('Select region (Backup)'));

    // P3-13: duplicate optionIds in PendingPermission.options do not trigger duplicate-Key crash
    final dupOptPerm = PendingPermission.fromJson({
      'requestId': 'perm_dup_opts',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'Confirm action',
      'options': [
        {'optionId': 'allow', 'name': 'Allow A', 'kind': 'allow_once'},
        {'optionId': 'allow', 'name': 'Allow B', 'kind': 'allow_once'},
      ],
      'createdAt': 1,
    });
    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: dupOptPerm,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (_) {},
          onSubmitAnswers: (_, {optionId}) {},
          onCancel: () {},
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('perm_opt_allow')), findsOneWidget);
    expect(find.byKey(const Key('perm_opt_allow#1')), findsOneWidget);

    // P2-8 & P3-14: duplicate option labels select independently & didUpdateWidget resets state
    Map<String, Object?>? submitted;
    String? submittedOptId;
    final permV1 = PendingPermission.fromJson({
      'requestId': 'perm_dyn',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'Choose option',
      'interactionType': 'question',
      'questions': [
        {
          'question': 'Pick variant',
          'options': [
            {'label': 'Standard', 'description': 'Fast', 'optionId': 'q:0:0'},
            {'label': 'Standard', 'description': 'Accurate', 'optionId': 'q:0:1'},
          ],
        },
      ],
      'options': [
        {'optionId': 'q:0:0', 'name': 'Standard', 'kind': 'allow_once'},
        {'optionId': 'q:0:1', 'name': 'Standard', 'kind': 'allow_once'},
      ],
      'createdAt': 1,
    });
    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: permV1,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (_) {},
          onSubmitAnswers: (ans, {optionId}) {
            submitted = ans;
            submittedOptId = optionId;
          },
          onCancel: () {},
        ),
      ),
    );
    // Tap second "Standard" option (index 1 -> q:0:1)
    await tester.tap(find.byKey(const Key('question_opt_0_1')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('question_submit_btn')));
    await tester.pump();
    expect(submitted, equals({'Pick variant': 'Standard'}));
    expect(submittedOptId, equals('q:0:1'));

    // Replace questions dynamically -> form resets (submit disabled until new answer selected)
    final permV2 = PendingPermission.fromJson({
      'requestId': 'perm_dyn',
      'threadId': 't1',
      'segmentId': 's1',
      'title': 'Updated question',
      'interactionType': 'question',
      'questions': [
        {
          'question': 'Brand new question?',
          'options': [
            {'label': 'Alpha'},
          ],
        },
      ],
      'options': const [],
      'createdAt': 2,
    });
    await tester.pumpWidget(
      _wrapCard(
        InteractionBanner(
          permission: permV2,
          strings: const KiteonStrings(false),
          busy: false,
          codeHighlightEnabled: true,
          maxDiffHeight: 160,
          onOpenFullDiff: (_) {},
          onSelect: (_) {},
          onSubmitAnswers: (ans, {optionId}) => submitted = ans,
          onCancel: () {},
        ),
      ),
    );
    await tester.pump();
    final submitBtn = tester.widget<FilledButton>(find.byKey(const Key('question_submit_btn')));
    expect(submitBtn.onPressed, isNull);
  });
}
