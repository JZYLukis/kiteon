import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/config_option_l10n.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/activity_card_sheet.dart';
import 'package:kiteon_mobile/ui/composer_dual_control_pills.dart';
import 'package:kiteon_mobile/ui/conversation_composer.dart';
import 'package:kiteon_mobile/ui/session_controls_sheet.dart';

import 'work_item_test_support.dart';

class _DisconnectTestClient extends WorkItemFakeClient {
  _DisconnectTestClient(super.options) : super(workItemsEnabled: true);

  bool failSubscribeWithDisconnect = false;
  int connectCalls = 0;

  @override
  Future<ServerReadyInfo> connect() async {
    connectCalls += 1;
    return super.connect();
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    if (failSubscribeWithDisconnect) {
      throw KiteonClientException('Client is not connected',
          code: 'NOT_CONNECTED');
    }
    final base = await super.subscribeThread(
      threadId,
      afterSeq: afterSeq,
      syncEpoch: syncEpoch,
    );
    return SyncBatch(
      threadId: base.threadId,
      thread: base.thread,
      segments: base.segments,
      events: base.events,
      latestSeq: base.latestSeq,
      pendingPermissions: base.pendingPermissions,
      syncEpoch: base.syncEpoch,
      config: const SessionConfigSnapshot(
        configOptions: [
          ConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: 'full-access',
            options: [
              ConfigOptionValue(value: 'ask', name: 'Ask'),
              ConfigOptionValue(value: 'full-access', name: 'Full access'),
            ],
          ),
        ],
        currentModeId: 'full-access',
      ),
    );
  }
}

void main() {
  const sZh = KiteonStrings(true);
  const sEn = KiteonStrings(false);

  test('normalizes hyphenated permission modes and localizes config options',
      () {
    expect(isDangerousPermissionMode('full-access'), isTrue);
    expect(isDangerousPermissionMode('full_access'), isTrue);
    expect(isDangerousPermissionMode('yolo'), isTrue);
    expect(isDangerousPermissionMode('accept-edits'), isFalse);

    expect(sZh.localizeModeName('full-access'), '完全访问');
    expect(sZh.localizeModeName('accept-edits'), '自动接受编辑');
    expect(sZh.localizeModeName('own'), '自主权限');
    expect(sZh.localizeModeName('default'), '默认');
    expect(sEn.localizeModeName('accept-edits'), 'Accept edits');

    const interactionOpt = ConfigOption(
      id: 'interactionMode',
      name: 'Interaction Mode',
      category: 'plan',
      currentValue: 'plan',
      options: [
        ConfigOptionValue(value: 'default', name: 'Default'),
        ConfigOptionValue(value: 'plan', name: 'Plan'),
      ],
    );
    const permOpt = ConfigOption(
      id: 'permission_mode',
      name: 'Permission (full-access)',
      category: 'permission',
      currentValue: 'full-access',
      options: [
        ConfigOptionValue(value: 'full-access', name: 'Full access'),
      ],
    );
    const fastOpt = ConfigOption(
      id: 'fast_mode',
      name: 'Fast Mode',
      currentValue: 'on',
      options: [
        ConfigOptionValue(value: 'on', name: 'On'),
        ConfigOptionValue(value: 'off', name: 'Off'),
      ],
    );

    expect(localizeConfigOptionName(interactionOpt, sZh), '交互模式');
    expect(localizeConfigOptionName(permOpt, sZh), '权限模式 (完全访问)');
    expect(localizeConfigOptionName(fastOpt, sZh), '快速模式');
    expect(
      localizeConfigOptionValue(interactionOpt, interactionOpt.options.first, sZh),
      '默认',
    );
    expect(
      localizeConfigOptionValue(fastOpt, fastOpt.options.first, sZh),
      '开启',
    );
  });

  testWidgets('dual control pill shows amber warning icon for full-access',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: const Scaffold(
        body: DualPlanPermissionPills(
          planOption: ConfigOption(
            id: 'interactionMode',
            name: 'Interaction Mode',
            category: 'plan',
            currentValue: 'default',
            options: [
              ConfigOptionValue(value: 'default', name: 'Default'),
              ConfigOptionValue(value: 'plan', name: 'Plan'),
            ],
          ),
          permissionOption: ConfigOption(
            id: 'permission_mode',
            name: 'Permission',
            category: 'permission',
            currentValue: 'full-access',
            options: [
              ConfigOptionValue(value: 'full-access', name: 'Full access'),
            ],
          ),
          strings: sZh,
          connected: true,
        ),
      ),
    ));

    expect(find.text('完全访问'), findsOneWidget);
    expect(find.byIcon(Icons.gpp_maybe_outlined), findsOneWidget);
  });

  testWidgets('P1-1: showModePickerSheet highlights full-access as warning',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final client = _DisconnectTestClient(opts);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () => showModePickerSheet(
              context: ctx,
              controller: ctrl,
              thread: WorkItemFakeClient.botThread,
              strings: sZh,
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('mode_choice_full-access')), findsOneWidget);
    final label = tester.widget<Text>(find.descendant(
      of: find.byKey(const Key('mode_choice_full-access')),
      matching: find.text('完全访问'),
    ));
    expect(label.style?.color, const Color(0xFF9A4305));
    final check = tester.widget<Icon>(find.descendant(
      of: find.byKey(const Key('mode_choice_full-access')),
      matching: find.byIcon(Icons.check),
    ));
    expect(check.color, const Color(0xFF9A4305));
  });

  testWidgets('offline composer hides queue icon when input is empty',
      (tester) async {
    final textCtrl = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(textCtrl.dispose);
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: UnifiedComposerBar(
          controller: textCtrl,
          focusNode: focusNode,
          strings: sEn,
          connected: false,
          running: false,
          sending: false,
          hasAttachments: false,
          canQueue: true,
          statusColor: Colors.grey,
          onSend: () {},
          onStop: () {},
          onQueue: () {},
          onAddTap: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('queue_prompt_btn')), findsNothing);
    textCtrl.text = 'Follow up later';
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);
  });

  test('P2-1: LIVE-P2-01 passive disconnect vs active sendPrompt & stability reset',
      () async {
    final store = HostStore(InMemoryKeyValueStore());
    final host = HostProfile(
      daemonId: 'd_disc_1',
      daemonName: 'Test Host',
      url: 'ws://127.0.0.1:9999/ws',
      daemonIdentityPub: 'pub_test_1',
      addedAt: 1766000000000,
    );
    await store.saveHost(host);

    final opts = await makeFakeClientOptions();
    final clients = <_DisconnectTestClient>[];
    final ctrl = SessionController(
      hostStore: store,
      clientFactory: (_) {
        final c = _DisconnectTestClient(opts);
        clients.add(c);
        return c;
      },
      autoReconnectDelays: const [
        Duration(milliseconds: 25),
        Duration(milliseconds: 25),
        Duration(milliseconds: 25),
      ],
      stableConnectionResetDelay: const Duration(milliseconds: 100),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    // Passive disconnect during selectThread must NOT set lastError.
    clients.last.failSubscribeWithDisconnect = true;
    await ctrl.selectThread(WorkItemFakeClient.botThread.threadId);
    expect(ctrl.lastError, isNull);

    // Active offline sendPrompt MUST preserve user-visible error feedback.
    await ctrl.disconnect();
    await ctrl.sendPrompt(
      'Hello offline',
      threadId: WorkItemFakeClient.botThread.threadId,
    );
    expect(ctrl.lastError, 'Not connected to host');

    // Stability timer preserves attempt count on short drop (< 100ms) and resets after >= 100ms.
    expect(await ctrl.connectSavedHost(host), isTrue);
    expect(ctrl.autoReconnectAttempt, 0);

    await clients.last.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(ctrl.autoReconnectAttempt, 1);

    // Wait for reconnect #1 to succeed, then drop before the 100ms stability window.
    await Future<void>.delayed(const Duration(milliseconds: 45));
    expect(ctrl.isConnected, isTrue);
    expect(ctrl.autoReconnectAttempt, 1);

    await clients.last.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(ctrl.autoReconnectAttempt, 2);

    // Wait for reconnect #2 to stay connected past the 100ms stability window.
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(ctrl.isConnected, isTrue);
    expect(ctrl.autoReconnectAttempt, 0);
  });

  testWidgets('P2-2: showActivityDetailSheet routes item:28 links',
      (tester) async {
    String? openedRef;
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () => showActivityDetailSheet(
              ctx,
              title: 'Mail',
              body: 'Check [Item 28](item:28) now.',
              strings: sEn,
              onOpenWorkItem: (ref) => openedRef = ref,
            ),
            child: const Text('Open Mail'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open Mail'));
    await tester.pumpAndSettle();

    expect(tapMarkdownLink(tester, 'Item 28'), isTrue);
    await tester.pumpAndSettle();
    expect(openedRef, '28');
  });
}
