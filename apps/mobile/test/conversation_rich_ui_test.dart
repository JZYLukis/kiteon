import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/code_highlight.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_search.dart';
import 'package:kiteon_mobile/ui/diff_viewer_page.dart';
import 'package:kiteon_mobile/ui/inline_diff_preview.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';

void main() {
  test(
      'code_highlight resolves languages, caches syntax spans, enforces size cap, and computes unified diffs',
      () {
    debugClearHighlightCache();

    expect(languageForFilePath('lib/core/theme.dart'), equals('dart'));
    expect(languageForFilePath(r'C:\repo\src\app.tsx'), equals('typescript'));
    expect(languageForFilePath('/app/Dockerfile'), equals('dockerfile'));
    expect(languageForFilePath('README.md'), isNull);
    expect(languageForFilePath('notes.unknown'), isNull);

    final lightSpans =
        highlightCode('final x = 42;', 'dart', brightness: Brightness.light);
    final darkSpans =
        highlightCode('final x = 42;', 'dart', brightness: Brightness.dark);
    expect(lightSpans, isNotNull);
    expect(lightSpans, isNotEmpty);
    expect(darkSpans, isNotNull);

    // Plain text and oversized inputs fall back cleanly to null
    expect(highlightCode('hello', 'txt', brightness: Brightness.light), isNull);
    expect(highlightCode('a' * 125000, 'dart', brightness: Brightness.light),
        isNull);

    // Unified diff + CRLF stripping + syntax highlight
    final unified = computeUnifiedDiff(
        'line1\r\noldLine\r\nline3', 'line1\r\nnewLine\r\nline3');
    expect(unified.additions, equals(1));
    expect(unified.deletions, equals(1));
    final highlighted =
        highlightDiffLines(unified.lines, 'dart', brightness: Brightness.light);
    expect(
        highlighted
            .any((l) => l.kind == DiffLineKind.del && l.text == 'oldLine'),
        isTrue);
    expect(
        highlighted
            .any((l) => l.kind == DiffLineKind.add && l.text == 'newLine'),
        isTrue);
    expect(highlighted.every((l) => !l.text.contains('\r')), isTrue);

    // P1-3 regression: identical files emit zero hunks / zero phantom lines, and highlightCodeLines strips \r
    final identical = computeUnifiedDiff('same1\nsame2', 'same1\nsame2');
    expect(identical.lines, isEmpty);
    expect(identical.additions, equals(0));
    expect(identical.deletions, equals(0));
    final highlightedLines = highlightCodeLines(
        'final a = 1;\r\nfinal b = 2;\r\n', 'dart',
        brightness: Brightness.light);
    expect(highlightedLines, isNotNull);
    expect(
        highlightedLines!.every(
            (spans) => spans.every((s) => !s.toPlainText().contains('\r'))),
        isTrue);
  });

  test(
      'conversation_search blocks ReDoS regexes and matches literal, multi-term AND, and safe regex queries',
      () {
    // ReDoS guard (including P1-2 optional/unbounded/overflow/length bypasses)
    expect(isPotentiallyUnsafeRegex(r'(a+)+'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(.*)+'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a|aa)+$'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a+)\1+'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(?<x>a+)\k<x>*'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a?a)+'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a{0,1}a)+'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'.*.*.*!$'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a|aa){30}!'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(.*){20}!'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(a+){25}!'), isTrue);
    expect(
        isPotentiallyUnsafeRegex(r'.{0,99999}.{0,99999}.{0,99999}!'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'a{99999999999999999999,}'), isTrue);
    expect(isPotentiallyUnsafeRegex('a' * 260), isTrue);
    expect(isPotentiallyUnsafeRegex(r'\b(fix|feat)\b'), isFalse);
    expect(isPotentiallyUnsafeRegex(r'pkce.*origin'), isFalse);
    expect(isPotentiallyUnsafeRegex(r'(?:foo|bar)\d+'), isFalse);

    expect(compileSearchRegex(r'(a+)+').errorCode, equals('UNSAFE_REGEX'));
    expect(compileSearchRegex(r'(a?a)+').errorCode, equals('UNSAFE_REGEX'));
    expect(compileSearchRegex(r'[unclosed').errorCode, equals('INVALID_REGEX'));
    expect(compileSearchRegex(r'pkce.*origin').regex, isNotNull);

    // Multi-term AND and phrase matching
    expect(
        findSearchMatchRanges('Fix PKCE origin validation', 'pkce validation')
            .length,
        equals(2));
    expect(findSearchMatchRanges('Fix PKCE origin validation', 'pkce missing'),
        isEmpty);

    final entries = const [
      TimelineEntry(
          id: 'u1',
          seq: 1,
          kind: TimelineEntryKind.userMessage,
          text: 'Audit WCAG contrast'),
      TimelineEntry(
        id: 'a1',
        seq: 2,
        kind: TimelineEntryKind.assistantTurn,
        thought: 'Checking destructive red token',
        text: 'Updated color token to #C62828',
      ),
      TimelineEntry(
        id: 't1',
        seq: 3,
        kind: TimelineEntryKind.toolCall,
        title: 'Edit theme.dart',
        diffs: [
          DiffContent(path: 'lib/core/theme.dart', newText: 'Color(0xFFC62828)')
        ],
      ),
    ];

    final res = searchTimelineEntries(entries, 'c62828');
    expect(res.matchingEntryIndices, equals([1, 2]));
    expect(res.totalMatches, equals(2));
  });

  testWidgets(
      'InlineDiffPreview collapses diffs over 24 lines and expands on tap; DiffViewerPage groups by directory',
      (tester) async {
    const strings = KiteonStrings(false);
    final longNew =
        List<String>.generate(30, (i) => 'final line$i = $i;').join('\n');
    final diffs = [
      DiffContent(
          path: 'lib/core/long_file.dart', oldText: null, newText: longNew),
      const DiffContent(
          path: 'lib/ui/widget.dart', oldText: 'old()', newText: 'newCall()'),
    ];

    String? openedPath;
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: InlineDiffPreview(
            diffs: [diffs.first],
            strings: strings,
            collapsible: true,
            onOpenFullDiff: (p) => openedPath = p,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('inline_diff_expand_all')), findsOneWidget);
    expect(find.text('Show all 30 lines'), findsOneWidget);

    await tester.tap(find.byKey(const Key('inline_diff_expand_all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('inline_diff_expand_all')), findsNothing);

    await tester
        .tap(find.byKey(const Key('open_full_diff_lib/core/long_file.dart')));
    expect(openedPath, equals('lib/core/long_file.dart'));

    // Full-screen DiffViewerPage: Windows backslash normalization, root file '.' dir, merged sequential hunks
    final richDiffs = [
      ...diffs,
      const DiffContent(
          path: r'src\auth\pkce.ts',
          oldText: 'const a = 1;',
          newText: 'const a = 2;'),
      const DiffContent(
          path: 'src/auth/pkce.ts',
          oldText: 'const b = 1;',
          newText: 'const b = 3;'),
      const DiffContent(
          path: 'README.md', oldText: 'old readme', newText: 'new readme'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: DiffViewerPage(
          diffs: richDiffs,
          strings: strings,
          initialPath: r'src\auth\pkce.ts',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('lib/core'), findsOneWidget);
    expect(find.text('lib/ui'), findsOneWidget);
    expect(find.text('src/auth'), findsOneWidget);
    expect(find.text('.'), findsOneWidget);
    expect(find.byKey(const Key('diff_file_header_src/auth/pkce.ts')),
        findsOneWidget);
    expect(find.text('+2'), findsOneWidget);
    expect(find.text('-2'), findsOneWidget);
    expect(find.textContaining('const a = 2;'), findsOneWidget);
    expect(find.textContaining('const b = 3;'), findsOneWidget);

    // Single-file diff pre-expands automatically even when initialPath is null
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: DiffViewerPage(
          diffs: const [
            DiffContent(path: 'README.md', oldText: 'v1', newText: 'v2')
          ],
          strings: strings,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('v2'), findsOneWidget);
  });

  testWidgets(
      'KiteonMarkdownView AST language extraction handles duplicate code, 4-backticks, tildes, empty fences, and safe link encoding',
      (tester) async {
    const strings = KiteonStrings(false);

    // P1-4 regression: encodeMarkdownLocalLinks handles fences, inline code, Windows forward-slash links, and unpaired surrogates safely
    const linkInput =
        'See [spec](/my dir/spec.md), [win](C:/my dir/app.dart) and ``[raw](/keep me)``\n'
        '````md\n[inside4](/do not encode)\n````\n'
        '~~~sh\n[insidetilde](/do not encode)\n~~~\n'
        'Bad surrogate [broken](/dir/\uD800file.txt)';
    final encoded = encodeMarkdownLocalLinks(linkInput);
    expect(encoded, contains('[spec](/my%20dir/spec.md)'));
    expect(encoded, contains('[win](C:/my%20dir/app.dart)'));
    expect(encoded, contains('``[raw](/keep me)``'));
    expect(encoded, contains('[inside4](/do not encode)'));
    expect(encoded, contains('[insidetilde](/do not encode)'));
    expect(encoded, contains('[broken](/dir/'));

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const Scaffold(
          body: SingleChildScrollView(
            child: KiteonMarkdownView(
              data: 'Same snippet, two languages:\n\n'
                  '```dart\nfinal ok = true;\n```\n\n'
                  '```typescript\nfinal ok = true;\n```\n\n'
                  '````python\nprint("hi")\n````\n\n'
                  '~~~bash\necho ok\n~~~\n\n'
                  '```json\n```',
              strings: strings,
              streaming: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('dart'), findsOneWidget);
    expect(find.text('typescript'), findsOneWidget);
    expect(find.text('python'), findsOneWidget);
    expect(find.text('bash'), findsOneWidget);
    expect(find.text('json'), findsOneWidget);
    expect(find.byKey(const ValueKey('code_block_copy_btn')), findsNWidgets(5));

    // Streaming mode appends cursor and skips highlight scan
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const Scaffold(
          body: KiteonMarkdownView(
            data: 'Streaming text',
            strings: strings,
            streaming: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('▍'), findsOneWidget);
  });

  testWidgets(
      'ConversationPane A2 collapse, permission inline diff, full-screen diff, search ReDoS guard, and mode picker',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final controller = SessionController(hostStore: HostStore(kv));

    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    // Enter Demo Mode
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // 1. Open completed thread (`demo_thr_ui`) with reasoning + diff tool + Markdown table/code
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();

    // ADR 0004: Completed turn collapses intermediate steps behind a quiet turn bar
    // while keeping the final reply and a compact file-edit summary outside the fold.
    expect(find.byKey(const Key('reasoning_toggle_asst_3')), findsNothing);
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
    expect(
        find.byKey(const Key('turn_bar_toggle_turn_u_usr_2')), findsOneWidget);
    expect(find.byKey(const Key('tool_row_tc_demo_theme')), findsOneWidget);
    expect(find.byKey(const Key('open_full_diff_lib/core/theme.dart')),
        findsNothing);
    await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_2')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reasoning_toggle_asst_3')), findsOneWidget);
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
    await tester.tap(find.byKey(const Key('reasoning_toggle_asst_3')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsOneWidget);

    // Successful edit reveals code on demand; Full Diff opens DiffViewerPage.
    await tester.tap(find.byKey(const Key('tool_row_tc_demo_theme')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('open_full_diff_lib/core/theme.dart')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('open_full_diff_lib/core/theme.dart')),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('open_thread_diffs_btn')));
    await tester.pumpAndSettle();
    expect(find.text('File Changes (1)'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // In-session Search Bar + ReDoS protection
    await tester.tap(find.byKey(const Key('toggle_search_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conv_search_field')), 'C62828');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conv_search_counter')), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);

    await tester.tap(find.byKey(const Key('conv_search_regex_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('conv_search_field')), '(a+)+');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conv_search_error')), findsOneWidget);

    await tester.tap(find.byKey(const Key('conv_search_close_btn')));
    await tester.pumpAndSettle();

    // Mode picker updates thread mode and preserves model + options (P2-10)
    final initialModelId = controller.activeTimeline?.config.currentModelId;
    expect(initialModelId, isNotNull);
    await tester.tap(find.byKey(const Key('mode_picker_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('mode_choice_code')));
    await tester.pumpAndSettle();
    expect(controller.activeTimeline?.config.currentModeId, equals('code'));
    expect(controller.activeTimeline?.config.currentModelId,
        equals(initialModelId));
    expect(controller.activeTimeline?.config.configOptions, isNotEmpty);

    // 2. Switch to approval thread (`demo_thr_auth`) -> permission banner renders inline diff preview
    await tester.tap(find.byKey(const Key('back_to_threads_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const Key('permission_banner_demo_perm_1')), findsOneWidget);
    expect(find.byKey(const Key('open_full_diff_src/auth/pkce.ts')),
        findsOneWidget);

    // Approving permission preserves the diff in the timeline tool entry (P2-10)
    await tester.tap(find.byKey(const Key('perm_opt_allow_once')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
        find.byKey(const Key('permission_banner_demo_perm_1')), findsNothing);
    expect(find.byKey(const Key('open_thread_diffs_btn')), findsOneWidget);

    controller.dispose();
  });

  testWidgets(
      'Wide dual-pane thread switch resets search & collapse state; 360dp + 1.4x text scale has zero overflow',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final controller = SessionController(hostStore: HostStore(kv));

    // P1-1 regression: wide dual-pane thread switching with search open & reasoning expanded
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('toggle_search_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('conv_search_field')), 'WCAG');
    await tester.pumpAndSettle();
    // P1-2: In-session search auto-reveals collapsed turn & matched reasoning body!
    expect(find.byKey(const Key('conv_search_field')), findsOneWidget);
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsOneWidget);

    // Manually expand turn & reasoning after closing search, then switch thread -> resets collapsed
    await tester.tap(find.byKey(const Key('conv_search_close_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
    await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reasoning_toggle_asst_3')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsOneWidget);

    // Switch directly in dual-pane to another thread and back -> search closes & turn/reasoning reset collapsed
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conv_search_field')), findsNothing);
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
    expect(find.byKey(const Key('reasoning_toggle_asst_3')), findsNothing);

    // P1-6 & P2-9 regression: 360dp narrow viewport at 1.4x text scale with search open & long mode
    await controller.setMode('very_long_custom_architect_mode_identifier');
    tester.view.physicalSize = const Size(360, 740);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
            size: Size(360, 740), textScaler: TextScaler.linear(1.4)),
        child: KiteonApp(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('toggle_search_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conv_search_field')), 'C62828');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Unexpected transport drop disables the mode picker button while keeping conversation visible
    controller.dispose();
    final dropKv = InMemoryKeyValueStore();
    final dropStore = HostStore(dropKv);
    await dropStore.saveHost(
      const HostProfile(
        daemonId: 'demo_drop_id',
        daemonName: 'Demo Host',
        url: 'ws://127.0.0.1:47821',
        daemonIdentityPub: 'demo_drop_pub',
        addedAt: 1,
      ),
    );
    late DemoKiteonClient injectedClient;
    final dropController = SessionController(
      hostStore: dropStore,
      clientFactory: (options) {
        injectedClient = DemoKiteonClient(options);
        return injectedClient;
      },
    );
    await dropController.initialize(autoConnect: true);
    await dropController.selectThread('demo_thr_ui');
    await tester.pumpWidget(KiteonApp(controller: dropController));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mode_picker_btn')), findsOneWidget);

    await injectedClient.disconnect();
    await tester.pumpAndSettle();
    expect(dropController.isConnected, isFalse);
    expect(find.byKey(const Key('mode_picker_btn')), findsOneWidget);
    await tester.tap(find.byKey(const Key('mode_picker_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mode_choice_code')), findsNothing);

    dropController.dispose();
  });
}
