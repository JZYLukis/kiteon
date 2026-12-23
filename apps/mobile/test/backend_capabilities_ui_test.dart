import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/backend_capability_card.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

BackendCapabilitiesSnapshot _makeSnapshot({
  String backendId = 'paseo',
  String displayName = 'Paseo Desktop Bridge',
  BackendContinuityMode continuityMode = BackendContinuityMode.liveDesktop,
  String protocolSummary = 'Official @getpaseo/client over loopback WebSocket',
  ThreadDeleteSemantics deleteSemantics = ThreadDeleteSemantics.archive,
  CapabilitySupportLevel imageAttachments = CapabilitySupportLevel.native,
  CapabilitySupportLevel commandsAndContext = CapabilitySupportLevel.native,
  CapabilitySupportLevel crossEngineHandoff = CapabilitySupportLevel.partial,
  CapabilitySupportLevel runtimeControls = CapabilitySupportLevel.native,
  CapabilitySupportLevel historyPagination = CapabilitySupportLevel.native,
  CapabilitySupportLevel workspaceHierarchy = CapabilitySupportLevel.native,
}) {
  return BackendCapabilitiesSnapshot(
    schemaVersion: 1,
    backendId: backendId,
    displayName: displayName,
    continuityMode: continuityMode,
    protocolSummary: protocolSummary,
    deleteSemantics: deleteSemantics,
    capabilities: BackendCapabilitiesMap(
      compliantAccess:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      sessionCrud: CapabilityItemStatus(
        level: deleteSemantics == ThreadDeleteSemantics.archive
            ? CapabilitySupportLevel.emulated
            : CapabilitySupportLevel.native,
        reason: deleteSemantics == ThreadDeleteSemantics.archive
            ? 'Mobile delete maps to reversible archive.'
            : null,
      ),
      turnStreaming:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      losslessSync:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      liveDesktopContinuity: CapabilityItemStatus(
        level: continuityMode == BackendContinuityMode.liveDesktop
            ? CapabilitySupportLevel.native
            : CapabilitySupportLevel.unsupported,
        reason: continuityMode == BackendContinuityMode.liveDesktop
            ? null
            : 'Headless local host.',
      ),
      processTransparency:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      structuredDiff:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      permissionApproval:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
      runtimeControls: CapabilityItemStatus(level: runtimeControls),
      imageAttachments: CapabilityItemStatus(
        level: imageAttachments,
        reason: imageAttachments == CapabilitySupportLevel.unsupported
            ? 'Text-only protocol.'
            : null,
      ),
      historyPagination: CapabilityItemStatus(level: historyPagination),
      commandsAndContext: CapabilityItemStatus(level: commandsAndContext),
      workspaceHierarchy: CapabilityItemStatus(level: workspaceHierarchy),
      crossEngineHandoff: CapabilityItemStatus(
        level: crossEngineHandoff,
        reason: crossEngineHandoff == CapabilitySupportLevel.partial
            ? 'Same-provider model switching only.'
            : null,
      ),
      providerUsage:
          const CapabilityItemStatus(level: CapabilitySupportLevel.native),
    ),
  );
}

class _CapFakeClient extends KiteonClient {
  _CapFakeClient(
    super.options, {
    required this.snapshotProvider,
    this.throwInvalidMessage = false,
  });

  final BackendCapabilitiesSnapshot? Function() snapshotProvider;
  final bool throwInvalidMessage;

  bool _connected = false;
  final List<String> deletedThreadIds = [];
  final List<({String text, List<PromptImageAttachment> attachments})>
      sentPrompts = [];
  bool emptyInitialEvents = false;

  final _ev = StreamController<EventRecord>.broadcast();
  final _sync = StreamController<SyncBatch>.broadcast();
  final _upd = StreamController<ThreadSummary>.broadcast();
  final _del = StreamController<String>.broadcast();
  final _eng = StreamController<EngineCatalog>.broadcast();
  final _st = StreamController<KiteonConnectionState>.broadcast();

  final List<ThreadSummary> _threads = [
    const ThreadSummary(
      threadId: 'thr_1',
      title: 'Fix auth token refresh',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
    ),
  ];

  @override
  bool get isConnected => _connected;
  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<EngineCatalog> get engineUpdates => _eng.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;

  void emitEngineUpdate(EngineCatalog catalog) => _eng.add(catalog);

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_cap_1',
      daemonName: 'Studio Desktop',
      paired: true,
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => List.of(_threads);

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        defaultEngineId: 'claude',
        engines: [
          EngineDescriptor(id: 'claude', name: 'Claude', isDefault: true),
          EngineDescriptor(id: 'codex', name: 'Codex'),
        ],
      );

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(
        supported: true,
        projects: [
          ProjectDescriptor(
            projectId: 'p1',
            name: 'Demo Repo',
            rootPath: '/workspace/demo',
            kind: 'git',
          ),
        ],
        workspaces: [
          WorkspaceDescriptor(
            workspaceId: 'ws_1',
            title: 'main',
            cwd: '/workspace/demo',
            kind: 'directory',
            projectId: 'p1',
            projectName: 'Demo Repo',
          ),
        ],
      );

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() async {
    if (throwInvalidMessage) {
      throw KiteonClientException(
        'Unknown message type',
        code: 'INVALID_MESSAGE',
      );
    }
    return snapshotProvider();
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = _threads.firstWhere((x) => x.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      latestSeq: 2,
      hasOlder: true,
      historyCursor: '1',
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(
        currentModelId: 'claude-sonnet',
        currentModeId: 'code',
        contextUsed: 12000,
        contextSize: 200000,
        availableCommands: [
          SlashCommandInfo(name: 'review', description: 'Review diff'),
        ],
        configOptions: [
          ConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'claude-sonnet',
            options: [
              ConfigOptionValue(value: 'claude-sonnet', name: 'Claude Sonnet'),
            ],
          ),
          ConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: 'code',
            options: [
              ConfigOptionValue(value: 'code', name: 'Code'),
              ConfigOptionValue(value: 'plan', name: 'Plan'),
            ],
          ),
        ],
      ),
      events: emptyInitialEvents
          ? const []
          : [
              EventRecord(
                seq: 1,
                ts: 1763000100000,
                threadId: threadId,
                segmentId: 'seg_1',
                kind: 'user_message',
                payload: const {'text': 'Check auth refresh'},
              ),
              EventRecord(
                seq: 2,
                ts: 1763000150000,
                threadId: threadId,
                segmentId: 'seg_1',
                kind: 'message_chunk',
                payload: const {'text': 'Looks clean.'},
              ),
            ],
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    String? clientMessageId,
    List<PromptImageAttachment> attachments = const [],
    String? delivery,
  }) async {
    sentPrompts.add((text: text, attachments: attachments));
  }

  @override
  Future<void> deleteThread(String threadId) async {
    deletedThreadIds.add(threadId);
    _threads.removeWhere((t) => t.threadId == threadId);
    _del.add(threadId);
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    _st.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _eng.close();
    await _st.close();
    await super.dispose();
  }
}

Future<SessionController> _createConnectedController({
  required BackendCapabilitiesSnapshot? Function() snapshotProvider,
  bool throwInvalidMessage = false,
  HostStore? hostStore,
}) async {
  final store = hostStore ?? HostStore(InMemoryKeyValueStore());
  final host = HostProfile(
    daemonId: 'd_cap_1',
    daemonName: 'Studio Desktop',
    url: 'ws://192.168.1.20:8787/ws',
    daemonIdentityPub: 'pub_cap_host_1',
    addedAt: 1763000000000,
  );
  await store.saveHost(host);

  final ctrl = SessionController(
    hostStore: store,
    clientFactory: (opts) => _CapFakeClient(
      opts,
      snapshotProvider: snapshotProvider,
      throwInvalidMessage: throwInvalidMessage,
    ),
  );
  await ctrl.initialize(autoConnect: false);
  await ctrl.connectSavedHost(host);
  return ctrl;
}

void main() {
  test('SessionController falls back permissively on older daemons without get_capabilities',
      () async {
    final ctrl = await _createConnectedController(
      snapshotProvider: () => null,
      throwInvalidMessage: true,
    );
    addTearDown(ctrl.dispose);

    expect(ctrl.isConnected, isTrue);
    expect(ctrl.backendCapabilities, isNull);
    expect(ctrl.supportsImageAttachments, isTrue);
    expect(ctrl.supportsCrossEngineHandoff, isTrue);
    expect(ctrl.supportsRuntimeControls, isTrue);
    expect(ctrl.supportsCommandsAndContext, isTrue);
    expect(ctrl.supportsHistoryPagination, isTrue);
    expect(ctrl.usesArchiveDeleteSemantics, isFalse);
    expect(ctrl.workspaceHierarchySupported, isTrue);
  });

  testWidgets(
      'One-time onboarding banner dismisses persistently, opens capability card, and resurfaces on backend switch',
      (tester) async {
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    var currentSnap = _makeSnapshot(
      backendId: 'paseo',
      displayName: 'Paseo Desktop Bridge',
      continuityMode: BackendContinuityMode.liveDesktop,
      deleteSemantics: ThreadDeleteSemantics.archive,
    );
    final prefsStore = InMemoryBlobStore();
    final uiPrefs = UiPrefsController(prefsStore);
    await uiPrefs.load();

    final ctrl = await _createConnectedController(
      snapshotProvider: () => currentSnap,
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        uiPrefs: uiPrefs,
        initialLocale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    // Banner appears once on real connected host
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsOneWidget);
    expect(find.textContaining('Paseo Desktop Bridge'), findsOneWidget);
    expect(find.textContaining('Live Desktop Continuity'), findsOneWidget);

    // Tapping "Details" opens full 15-item Backend Capability Card AND dismisses banner
    await tester.tap(find.byKey(const Key('open_capabilities_from_banner_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('backend_capabilities_sheet')), findsOneWidget);
    expect(find.byKey(const Key('backend_capability_card')), findsOneWidget);
    expect(find.byKey(const Key('capability_continuity_verdict')),
        findsOneWidget);
    expect(find.text('L0.1'), findsOneWidget);
    expect(find.text('L1.1'), findsOneWidget);
    expect(find.text('L2.6'), findsOneWidget);
    expect(find.text('Safe archive on delete'), findsOneWidget);

    // Close sheet -> banner stays dismissed
    await tester.tap(find.byKey(const Key('close_capabilities_sheet_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsNothing);
    expect(
      uiPrefs.isBackendCapabilitiesAcknowledged(
        'pub_cap_host_1',
        capabilityBannerSignature(currentSnap),
      ),
      isTrue,
    );

    // Inspecting capabilities is still 1 tap away inside Host Switcher sheet
    await tester.tap(find.text('Studio Desktop'));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const Key('host_sheet_capability_summary')), findsOneWidget);
    await tester.tap(find.byKey(const Key('host_sheet_capability_summary')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('backend_capability_card')), findsOneWidget);
    await tester.tap(find.byKey(const Key('close_capabilities_sheet_btn')));
    await tester.pumpAndSettle();

    // Simulate desktop daemon hot-switching from Paseo -> Native ACP
    currentSnap = _makeSnapshot(
      backendId: 'acp',
      displayName: 'Native ACP Host',
      continuityMode: BackendContinuityMode.headlessLocal,
      deleteSemantics: ThreadDeleteSemantics.delete,
      crossEngineHandoff: CapabilitySupportLevel.native,
      workspaceHierarchy: CapabilitySupportLevel.unsupported,
    );
    await ctrl.reconnectAndSync();
    await tester.pumpAndSettle();

    // Banner resurfaces once for the new backend signature
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsOneWidget);
    expect(find.textContaining('Native ACP Host'), findsOneWidget);
    expect(find.textContaining('Headless Local Host'), findsOneWidget);
    expect(ctrl.workspaceHierarchySupported, isFalse);

    // Dismissing via X hides and persists new signature
    await tester.tap(find.byKey(const Key('dismiss_capabilities_banner_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsNothing);

    // Verify persistence across a fresh UiPrefsController load
    final reloadedPrefs = UiPrefsController(prefsStore);
    await reloadedPrefs.load();
    expect(
      reloadedPrefs.isBackendCapabilitiesAcknowledged(
        'pub_cap_host_1',
        capabilityBannerSignature(currentSnap),
      ),
      isTrue,
    );
  });

  testWidgets(
      '99% silent daily UI hides unsupported image, slash, handoff, runtime controls, pagination & adapts archive semantics',
      (tester) async {
    tester.view.physicalSize = const Size(960, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final restrictedSnap = _makeSnapshot(
      backendId: 'paseo',
      displayName: 'Restricted Bridge',
      continuityMode: BackendContinuityMode.liveDesktop,
      deleteSemantics: ThreadDeleteSemantics.archive,
      imageAttachments: CapabilitySupportLevel.unsupported,
      commandsAndContext: CapabilitySupportLevel.unsupported,
      crossEngineHandoff: CapabilitySupportLevel.partial,
      runtimeControls: CapabilitySupportLevel.unsupported,
      historyPagination: CapabilitySupportLevel.unsupported,
      workspaceHierarchy: CapabilitySupportLevel.unsupported,
    );

    final ctrl = await _createConnectedController(
      snapshotProvider: () => restrictedSnap,
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        initialLocale: const Locale('zh', 'CN'),
      ),
    );
    await tester.pumpAndSettle();

    // Open thread in dual-pane view
    await ctrl.selectThread('thr_1');
    await tester.pumpAndSettle();

    // Unsupported controls stay completely hidden (zero broken buttons)
    expect(find.byKey(const Key('engine_picker_btn')), findsNothing);
    expect(find.byKey(const Key('composer_add_btn')), findsNothing);
    expect(find.byKey(const Key('composer_model_chip')), findsNothing);
    expect(find.byKey(const Key('mode_picker_btn')), findsNothing);
    expect(find.byKey(const Key('context_usage_hairline')), findsNothing);
    expect(find.text('加载更早消息'), findsNothing);

    // Archive semantics adapt conversation more menu + confirm dialog in Chinese
    await tester.tap(find.byKey(const Key('conversation_more_menu')));
    await tester.pumpAndSettle();
    expect(find.text('归档会话'), findsOneWidget);
    expect(find.text('删除会话'), findsNothing);

    await tester.tap(find.text('归档会话'));
    await tester.pumpAndSettle();
    expect(find.text('归档此会话？'), findsOneWidget);
    expect(find.text('归档'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm_delete_thread_btn')));
    await tester.pumpAndSettle();
    expect(ctrl.threads, isEmpty);
  });

  testWidgets(
      'Partial composer capabilities hide only unsupported image tile while keeping slash command tile and native handoff button',
      (tester) async {
    tester.view.physicalSize = const Size(960, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final textOnlyAcpSnap = _makeSnapshot(
      backendId: 'acp',
      displayName: 'Text ACP Host',
      continuityMode: BackendContinuityMode.headlessLocal,
      deleteSemantics: ThreadDeleteSemantics.delete,
      imageAttachments: CapabilitySupportLevel.unsupported,
      commandsAndContext: CapabilitySupportLevel.native,
      crossEngineHandoff: CapabilitySupportLevel.native,
      runtimeControls: CapabilitySupportLevel.native,
      historyPagination: CapabilitySupportLevel.native,
      workspaceHierarchy: CapabilitySupportLevel.unsupported,
    );

    final ctrl = await _createConnectedController(
      snapshotProvider: () => textOnlyAcpSnap,
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        initialLocale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    await ctrl.selectThread('thr_1');
    await tester.pumpAndSettle();

    // Native cross-engine handoff button IS shown when >= 2 engines
    expect(find.byKey(const Key('engine_picker_btn')), findsOneWidget);
    expect(find.byKey(const Key('composer_model_chip')), findsOneWidget);
    expect(find.byKey(const Key('mode_picker_btn')), findsOneWidget);

    // + button opens sheet with Slash command ONLY (photo tile hidden)
    expect(find.byKey(const Key('composer_add_btn')), findsOneWidget);
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('attach_image_btn')), findsNothing);
    expect(find.byKey(const Key('add_slash_command_btn')), findsOneWidget);
  });

  testWidgets(
      'Demo mode stays free of onboarding banner while exposing Capability Card in Host sheet',
      (tester) async {
    final ctrl =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.enterDemoMode();

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        initialLocale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('demo_mode_banner')), findsOneWidget);
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsNothing);
    expect(ctrl.backendCapabilities, isNotNull);
    expect(ctrl.backendCapabilities!.backendId, 'demo');

    // Open Host Switcher sheet and inspect Demo Capability Card
    await tester.tap(find.text('Demo'));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const Key('host_sheet_capability_summary')), findsOneWidget);
    await tester.tap(find.byKey(const Key('host_sheet_capability_summary')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('backend_capability_card')), findsOneWidget);
    expect(find.text('Kiteon Offline Demo'), findsOneWidget);
  });

  test(
      'Batch 5.6-A regressions: refreshThreads/disconnect sync capabilities, image queue preserved when unsupported, value equality & prefs merge',
      () async {
    // 1. Value equality on BackendCapabilitiesSnapshot
    final snapA = _makeSnapshot(backendId: 'paseo');
    final snapACopy = BackendCapabilitiesSnapshot.fromJson(snapA.toJson());
    expect(snapA, equals(snapACopy));
    expect(snapA.hashCode, equals(snapACopy.hashCode));

    // 2. UiPrefsController merges disk host acknowledgements when acknowledging before load()
    final blobStore = InMemoryBlobStore();
    final seededPrefs = UiPrefsController(blobStore);
    await seededPrefs.load();
    await seededPrefs.acknowledgeBackendCapabilities(
        'host_a', 'paseo|live_desktop|archive');
    seededPrefs.dispose();

    final racingPrefs = UiPrefsController(blobStore);
    final loadFut = racingPrefs.load();
    await racingPrefs.acknowledgeBackendCapabilities(
        'host_b', 'acp|headless_local|delete');
    await loadFut;
    expect(
      racingPrefs.isBackendCapabilitiesAcknowledged(
          'host_a', 'paseo|live_desktop|archive'),
      isTrue,
    );
    expect(
      racingPrefs.isBackendCapabilitiesAcknowledged(
          'host_b', 'acp|headless_local|delete'),
      isTrue,
    );
    await racingPrefs.removeAcknowledgedBackendCapabilities('host_a');
    expect(
      racingPrefs.isBackendCapabilitiesAcknowledged(
          'host_a', 'paseo|live_desktop|archive'),
      isFalse,
    );
    racingPrefs.dispose();

    // 3. refreshThreads updates capabilities & clears dangling workspace; disconnect clears capabilities;
    //    unsupported image attachments are rejected and preserved in SendQueueStore instead of dropped.
    var snap = _makeSnapshot(
      backendId: 'paseo',
      workspaceHierarchy: CapabilitySupportLevel.native,
      imageAttachments: CapabilitySupportLevel.native,
    );
    late _CapFakeClient fakeClient;
    final store = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();
    final host = HostProfile(
      daemonId: 'd_cap_1',
      daemonName: 'Studio Desktop',
      url: 'ws://192.168.1.20:8787/ws',
      daemonIdentityPub: 'pub_cap_host_1',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);
    final ctrl = SessionController(
      hostStore: store,
      sendQueueStore: queueStore,
      clientFactory: (opts) {
        fakeClient = _CapFakeClient(opts, snapshotProvider: () => snap);
        return fakeClient;
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);
    await ctrl.selectWorkspace('ws_1');
    expect(ctrl.activeWorkspace?.workspaceId, 'ws_1');

    // Queue an image prompt before backend becomes text-only
    await ctrl.selectThread('thr_1');
    await queueStore.enqueue(
      hostKey: 'pub_cap_host_1',
      threadId: 'thr_1',
      text: 'Check this screenshot',
      attachments: const [
        PromptImageAttachment(
          mimeType: 'image/png',
          data: 'iVBORw0KGgo=',
          fileName: 'shot.png',
        ),
      ],
    );

    // Backend changes to text-only & no workspace hierarchy -> refreshThreads picks it up
    snap = _makeSnapshot(
      backendId: 'text_only',
      workspaceHierarchy: CapabilitySupportLevel.unsupported,
      imageAttachments: CapabilitySupportLevel.unsupported,
      deleteSemantics: ThreadDeleteSemantics.delete,
    );
    await ctrl.refreshThreads();
    expect(ctrl.backendCapabilities?.backendId, 'text_only');
    expect(ctrl.workspaceHierarchySupported, isFalse);
    expect(ctrl.activeWorkspace, isNull);
    expect(ctrl.usesArchiveDeleteSemantics, isFalse);

    // Direct sendPrompt rejects unsupported image attachments
    final directOk = await ctrl.sendPrompt(
      'With image',
      attachments: const [
        PromptImageAttachment(mimeType: 'image/png', data: 'iVBORw0KGgo='),
      ],
    );
    expect(directOk, isFalse);
    expect(fakeClient.sentPrompts, isEmpty);

    // Auto-drain preserves queued image prompt instead of sending or dropping it
    await ctrl.triggerQueueDrain('thr_1');
    expect(fakeClient.sentPrompts, isEmpty);
    expect(queueStore.itemsFor('pub_cap_host_1', 'thr_1').length, 1);

    // Disconnect clears stale backend capabilities
    await ctrl.disconnect();
    expect(ctrl.backendCapabilities, isNull);
  });

  testWidgets(
      'Batch 5.6-A regressions: ComposerContextDetailsCard, EmptyThreadStarter & 360dp @ 2.0x text scale dark/light have zero overflow',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final restricted = _makeSnapshot(
      backendId: 'paseo',
      displayName: 'Paseo Desktop Bridge',
      continuityMode: BackendContinuityMode.liveDesktop,
      deleteSemantics: ThreadDeleteSemantics.archive,
      commandsAndContext: CapabilitySupportLevel.unsupported,
      runtimeControls: CapabilitySupportLevel.unsupported,
      imageAttachments: CapabilitySupportLevel.unsupported,
      crossEngineHandoff: CapabilitySupportLevel.partial,
    );

    final store = HostStore(InMemoryKeyValueStore());
    final host = HostProfile(
      daemonId: 'd_cap_1',
      daemonName: 'Studio Desktop',
      url: 'ws://192.168.1.20:8787/ws',
      daemonIdentityPub: 'pub_cap_host_1',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);
    final ctrl = SessionController(
      hostStore: store,
      clientFactory: (opts) =>
          _CapFakeClient(opts, snapshotProvider: () => restricted)
            ..emptyInitialEvents = true,
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(360, 640),
          textScaler: TextScaler.linear(2.0),
        ),
        child: KiteonApp(
          controller: ctrl,
          initialLocale: const Locale('zh', 'CN'),
          initialThemeMode: ThemeMode.dark,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Banner at 360dp @ 2.0x dark mode renders cleanly without overflow
    expect(find.byKey(const Key('backend_capabilities_onboarding_banner')),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('open_capabilities_from_banner_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('backend_capability_card')), findsOneWidget);
    await tester.tap(find.byKey(const Key('close_capabilities_sheet_btn')));
    await tester.pumpAndSettle();

    // Open empty thread: _EmptyThreadStarter hides slash chips and
    // ComposerContextDetailsCard hides token usage and model name.
    await ctrl.selectThread('thr_1');
    await tester.pumpAndSettle();
    expect(find.text('/review'), findsNothing);

    await tester.tap(find.byKey(const Key('composer_status_ring')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('composer_context_details_card')),
        findsOneWidget);
    expect(find.textContaining('200K'), findsNothing);
    expect(find.textContaining('Claude Sonnet'), findsNothing);

    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Batch 5.6-B multi-connector UI shows mounted connectors card, thread connector tags, and per-thread delete vs archive & handoff scoping',
      (tester) async {
    tester.view.physicalSize = const Size(960, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final paseoCaps = _makeSnapshot(
      backendId: 'paseo',
      displayName: 'Paseo Desktop Bridge',
      continuityMode: BackendContinuityMode.liveDesktop,
      deleteSemantics: ThreadDeleteSemantics.archive,
      crossEngineHandoff: CapabilitySupportLevel.partial,
      workspaceHierarchy: CapabilitySupportLevel.native,
    );
    final acpCaps = _makeSnapshot(
      backendId: 'acp',
      displayName: 'Native ACP Host',
      continuityMode: BackendContinuityMode.headlessLocal,
      deleteSemantics: ThreadDeleteSemantics.delete,
      crossEngineHandoff: CapabilitySupportLevel.native,
      workspaceHierarchy: CapabilitySupportLevel.unsupported,
    );
    final aggSnap = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'aggregate',
      displayName: 'Multi-Backend Hub (2/2 online)',
      continuityMode: BackendContinuityMode.liveDesktop,
      protocolSummary: 'Paseo Desktop Bridge + Native ACP Host',
      deleteSemantics: ThreadDeleteSemantics.delete,
      capabilities: paseoCaps.capabilities,
      connectors: [
        ConnectorCapabilitySummary(
          connectorId: 'paseo',
          displayName: 'Paseo Desktop Bridge',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Official @getpaseo/client',
          deleteSemantics: ThreadDeleteSemantics.archive,
          capabilities: paseoCaps.capabilities,
        ),
        ConnectorCapabilitySummary(
          connectorId: 'acp',
          displayName: 'Native ACP Host',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.headlessLocal,
          protocolSummary: 'Standard ACP over stdio',
          deleteSemantics: ThreadDeleteSemantics.delete,
          capabilities: acpCaps.capabilities,
        ),
      ],
    );

    final store = HostStore(InMemoryKeyValueStore());
    final host = HostProfile(
      daemonId: 'd_agg_1',
      daemonName: 'Unified Workstation',
      url: 'ws://192.168.1.20:8787/ws',
      daemonIdentityPub: 'pub_agg_host_1',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);

    final ctrl = SessionController(
      hostStore: store,
      clientFactory: (opts) => _MultiConnectorFakeClient(opts, aggSnap),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        initialLocale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();

    expect(ctrl.isMultiConnector, isTrue);

    // Inspect Backend Capability Card -> displays Mounted Connectors section
    await tester.tap(find.byKey(const Key('open_capabilities_from_banner_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mounted_connectors_section')), findsOneWidget);
    expect(find.byKey(const Key('mounted_connector_paseo')), findsOneWidget);
    expect(find.byKey(const Key('mounted_connector_acp')), findsOneWidget);
    await tester.tap(find.byKey(const Key('close_capabilities_sheet_btn')));
    await tester.pumpAndSettle();

    // Selecting Paseo thread: uses Archive semantics & hides cross-engine handoff
    await ctrl.selectThread('kconn::paseo::p1');
    await tester.pumpAndSettle();
    expect(ctrl.usesArchiveDeleteSemantics, isTrue);
    expect(find.byKey(const Key('engine_picker_btn')), findsNothing);

    // Selecting ACP thread on the SAME daemon: uses Delete semantics & shows handoff
    await ctrl.selectThread('kconn::acp::a1');
    await tester.pumpAndSettle();
    expect(ctrl.usesArchiveDeleteSemantics, isFalse);
    expect(ctrl.enginesForThread(ctrl.activeThread).length, 2);
    expect(find.byKey(const Key('engine_picker_btn')), findsOneWidget);
    // Wide sidebar compact rows show subtle connector tags in multi-connector mode
    expect(find.byKey(const Key('compact_thread_connector_tag_kconn::paseo::p1')),
        findsOneWidget);
    expect(find.byKey(const Key('compact_thread_connector_tag_kconn::acp::a1')),
        findsOneWidget);
    // Header subtitle strips redundant "acp::" prefix cleanly
    expect(find.textContaining('Unified Workstation · agy'), findsOneWidget);
    expect(find.textContaining('acp::agy'), findsNothing);

    expect(tester.takeException(), isNull);
  });

  test(
      'Batch 5.6-B review regression: _maybeDrainQueue checks target thread connector image capability rather than activeThread',
      () async {
    final multimodalCaps = _makeSnapshot(
      backendId: 'paseo',
      displayName: 'Paseo Desktop Bridge',
      imageAttachments: CapabilitySupportLevel.native,
    );
    final textOnlyCaps = _makeSnapshot(
      backendId: 'acp',
      displayName: 'Text ACP Host',
      imageAttachments: CapabilitySupportLevel.unsupported,
    );
    final aggSnap = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'aggregate',
      displayName: 'Multi-Backend Hub (2/2 online)',
      continuityMode: BackendContinuityMode.liveDesktop,
      protocolSummary: 'Paseo + Text ACP',
      deleteSemantics: ThreadDeleteSemantics.delete,
      capabilities: _makeSnapshot(
        imageAttachments: CapabilitySupportLevel.partial,
      ).capabilities,
      connectors: [
        ConnectorCapabilitySummary(
          connectorId: 'paseo',
          displayName: 'Paseo Desktop Bridge',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Paseo',
          deleteSemantics: ThreadDeleteSemantics.archive,
          capabilities: multimodalCaps.capabilities,
        ),
        ConnectorCapabilitySummary(
          connectorId: 'acp',
          displayName: 'Text ACP Host',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.headlessLocal,
          protocolSummary: 'Text ACP',
          deleteSemantics: ThreadDeleteSemantics.delete,
          capabilities: textOnlyCaps.capabilities,
        ),
      ],
    );

    final store = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();
    final host = HostProfile(
      daemonId: 'd_agg_q',
      daemonName: 'Unified Workstation',
      url: 'ws://192.168.1.20:8787/ws',
      daemonIdentityPub: 'pub_agg_q',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);
    late _MultiConnectorFakeClient fake;
    final ctrl = SessionController(
      hostStore: store,
      sendQueueStore: queueStore,
      clientFactory: (opts) {
        fake = _MultiConnectorFakeClient(opts, aggSnap);
        return fake;
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    // 1. On multimodal Paseo thread, queued image prompt drains cleanly
    await ctrl.selectThread('kconn::paseo::p1');
    await queueStore.enqueue(
      hostKey: 'pub_agg_q',
      threadId: 'kconn::paseo::p1',
      text: 'Inspect image on Paseo',
      attachments: const [
        PromptImageAttachment(mimeType: 'image/png', data: 'iVBORw0KGgo='),
      ],
    );
    await ctrl.triggerQueueDrain('kconn::paseo::p1');
    expect(fake.sentPrompts.length, 1);
    expect(fake.sentPrompts.single.text, 'Inspect image on Paseo');

    // 2. On text-only ACP thread inside the SAME aggregated daemon (even though
    //    aggregate top-level imageAttachments is partial/supported), queued image
    //    prompt is blocked and preserved losslessly in SendQueueStore!
    await ctrl.selectThread('kconn::acp::a1');
    await queueStore.enqueue(
      hostKey: 'pub_agg_q',
      threadId: 'kconn::acp::a1',
      text: 'Blocked image on text-only ACP',
      attachments: const [
        PromptImageAttachment(mimeType: 'image/png', data: 'iVBORw0KGgo='),
      ],
    );
    await ctrl.triggerQueueDrain('kconn::acp::a1');
    expect(fake.sentPrompts.length, 1);
    expect(queueStore.itemsFor('pub_agg_q', 'kconn::acp::a1').length, 1);
    expect(ctrl.supportsImageAttachmentsFor(ctrl.threads.first), isTrue);
    expect(ctrl.supportsImageAttachmentsFor(ctrl.threads.last), isFalse);
  });

  test(
      'Parallel review regressions: banner signature ignores status flaps, connector recovery refreshes capabilities, enginesForThread filters when caps null, and localized bridge errors',
      () async {
    // 1. capabilityBannerSignature is stable across connector offline <-> online flaps
    final acpCaps = _makeSnapshot(backendId: 'acp').capabilities;
    final paseoCaps = _makeSnapshot(backendId: 'paseo').capabilities;
    final snapOffline = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'aggregate',
      displayName: 'Multi-Backend Hub',
      continuityMode: BackendContinuityMode.headlessLocal,
      protocolSummary: 'Multi',
      deleteSemantics: ThreadDeleteSemantics.delete,
      capabilities: acpCaps,
      connectors: [
        ConnectorCapabilitySummary(
          connectorId: 'paseo',
          displayName: 'Paseo Desktop Bridge',
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Paseo',
          deleteSemantics: ThreadDeleteSemantics.archive,
          status: ConnectorHealthStatus.offline,
          capabilities: acpCaps,
        ),
        ConnectorCapabilitySummary(
          connectorId: 'acp',
          displayName: 'Native ACP Host',
          continuityMode: BackendContinuityMode.headlessLocal,
          protocolSummary: 'ACP',
          deleteSemantics: ThreadDeleteSemantics.delete,
          status: ConnectorHealthStatus.online,
          capabilities: acpCaps,
        ),
      ],
    );
    final snapOnline = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'aggregate',
      displayName: 'Multi-Backend Hub',
      continuityMode: BackendContinuityMode.headlessLocal,
      protocolSummary: 'Multi',
      deleteSemantics: ThreadDeleteSemantics.delete,
      capabilities: paseoCaps,
      connectors: [
        ConnectorCapabilitySummary(
          connectorId: 'acp',
          displayName: 'Native ACP Host',
          continuityMode: BackendContinuityMode.headlessLocal,
          protocolSummary: 'ACP',
          deleteSemantics: ThreadDeleteSemantics.delete,
          status: ConnectorHealthStatus.online,
          capabilities: acpCaps,
        ),
        ConnectorCapabilitySummary(
          connectorId: 'paseo',
          displayName: 'Paseo Desktop Bridge',
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Paseo',
          deleteSemantics: ThreadDeleteSemantics.archive,
          status: ConnectorHealthStatus.online,
          capabilities: paseoCaps,
        ),
      ],
    );
    expect(
      capabilityBannerSignature(snapOffline),
      capabilityBannerSignature(snapOnline),
    );

    // 2. Connector recovery via engineUpdates refreshes capabilities automatically
    var currentSnap = snapOffline;
    final store = HostStore(InMemoryKeyValueStore());
    const host = HostProfile(
      daemonId: 'd_rec',
      daemonName: 'Recovery Hub',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_rec',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);
    late _MultiConnectorFakeClient fake;
    final ctrl = SessionController(
      hostStore: store,
      clientFactory: (opts) {
        fake = _MultiConnectorFakeClient(opts, currentSnap,
            dynamicProvider: () => currentSnap);
        return fake;
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);
    expect(ctrl.connectorForThread(ctrl.threads.first)?.isOnline, isFalse);

    currentSnap = snapOnline;
    fake.emitEngineUpdate(await fake.listEngines());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.connectorForThread(ctrl.threads.first)?.isOnline, isTrue);

    // 3. enginesForThread still filters by connectorId even when capabilities are null
    final nullCapCtrl = SessionController(
      hostStore: store,
      clientFactory: (opts) => _MultiConnectorFakeClient(opts, snapOnline,
          dynamicProvider: () => null),
    );
    addTearDown(nullCapCtrl.dispose);
    await nullCapCtrl.initialize(autoConnect: false);
    await nullCapCtrl.connectSavedHost(host);
    expect(nullCapCtrl.backendCapabilities, isNull);
    final paseoThread =
        nullCapCtrl.threads.firstWhere((t) => t.connectorId == 'paseo');
    expect(
      nullCapCtrl.enginesForThread(paseoThread).map((e) => e.id).toList(),
      ['paseo::claude'],
    );

    // 4. Localized formatting for CONNECTOR_OFFLINE and UNSUPPORTED_IN_BRIDGE
    const en = KiteonStrings(false);
    const zh = KiteonStrings(true);
    expect(formatUserFriendlyError('CONNECTOR_OFFLINE: paseo', en),
        en.errConnectorOffline);
    expect(formatUserFriendlyError('CONNECTOR_OFFLINE: paseo', zh),
        zh.errConnectorOffline);
    expect(formatUserFriendlyError('UNSUPPORTED_IN_BRIDGE', en),
        en.errUnsupportedInBridge);
    expect(formatUserFriendlyError('UNSUPPORTED_IN_BRIDGE', zh),
        zh.errUnsupportedInBridge);
  });

  testWidgets(
      'Batch 5.6-F: dynamic engine supportsImages hides image picker and verificationTier renders only in 1% inspection/setup surfaces',
      (tester) async {
    final acpCaps = _makeSnapshot(
      backendId: 'acp',
      displayName: 'Native ACP Host',
      continuityMode: BackendContinuityMode.headlessLocal,
      deleteSemantics: ThreadDeleteSemantics.delete,
    );
    final capsWithTier = BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'acp',
      displayName: 'Native ACP Host',
      continuityMode: BackendContinuityMode.headlessLocal,
      protocolSummary: 'Standard ACP over stdio',
      deleteSemantics: ThreadDeleteSemantics.delete,
      verificationTier: VerificationTier.unverifiedCustom,
      capabilities: acpCaps.capabilities,
      connectors: [
        ConnectorCapabilitySummary(
          connectorId: 'paseo',
          displayName: 'Paseo Desktop Bridge',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Official @getpaseo/client',
          deleteSemantics: ThreadDeleteSemantics.archive,
          verificationTier: VerificationTier.gate0Verified,
          capabilities: acpCaps.capabilities,
        ),
        ConnectorCapabilitySummary(
          connectorId: 'opencode',
          displayName: 'OpenCode Server Bridge',
          status: ConnectorHealthStatus.online,
          continuityMode: BackendContinuityMode.liveDesktop,
          protocolSummary: 'Official OpenCode HTTP/SSE',
          deleteSemantics: ThreadDeleteSemantics.delete,
          verificationTier: VerificationTier.contractVerified,
          capabilities: acpCaps.capabilities,
        ),
      ],
    );

    // 1. Dynamic per-engine supportsImages overrides connector-level native image support
    final store = HostStore(InMemoryKeyValueStore());
    const host = HostProfile(
      daemonId: 'd_dyn_cap',
      daemonName: 'Dynamic Cap Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_dyn_cap',
      addedAt: 1763000000000,
    );
    await store.saveHost(host);

    final ctrl = SessionController(
      hostStore: store,
      clientFactory: (opts) => _DynamicEngineCapFakeClient(opts, capsWithTier),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    final textOnlyThread =
        ctrl.threads.firstWhere((t) => t.activeEngineId == 'kimi-acp');
    final imageCapableThread =
        ctrl.threads.firstWhere((t) => t.activeEngineId == 'agy');

    expect(ctrl.supportsImageAttachmentsFor(textOnlyThread), isFalse);
    expect(ctrl.supportsImageAttachmentsFor(imageCapableThread), isTrue);

    // 2. BackendCapabilityCard renders single-level & per-connector verificationTier pills
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: BackendCapabilityCard(
              snapshot: capsWithTier,
              strings: const KiteonStrings(false),
            ),
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('capability_verification_tier')), findsOneWidget);
    expect(find.text('Custom / Unverified'), findsOneWidget);
    expect(find.byKey(const Key('mounted_connector_tier_paseo')), findsOneWidget);
    expect(find.text('Live-Verified'), findsOneWidget);
    expect(find.byKey(const Key('mounted_connector_tier_opencode')), findsOneWidget);
    expect(find.text('Contract-Tested'), findsOneWidget);

    // 3. Task Home stays 100% uncluttered (zero verificationTier badges on Task Home rows)
    final uiPrefs = UiPrefsController(InMemoryBlobStore());
    await uiPrefs.load();
    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        uiPrefs: uiPrefs,
        initialLocale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capability_verification_tier')), findsNothing);
    expect(find.text('Live-Verified'), findsNothing);
    expect(find.text('Custom / Unverified'), findsNothing);
  });
}

class _DynamicEngineCapFakeClient extends _CapFakeClient {
  _DynamicEngineCapFakeClient(super.options, BackendCapabilitiesSnapshot snap)
      : super(snapshotProvider: () => snap);

  final List<ThreadSummary> _dynThreads = const [
    ThreadSummary(
      threadId: 't_kimi',
      title: 'Kimi Text Thread',
      cwd: '/workspace/app',
      activeSegmentId: 's1',
      activeEngineId: 'kimi-acp',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000300000,
    ),
    ThreadSummary(
      threadId: 't_agy',
      title: 'Agy Multimodal Thread',
      cwd: '/workspace/app',
      activeSegmentId: 's1',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
    ),
  ];

  @override
  Future<List<ThreadSummary>> listThreads() async => List.of(_dynThreads);

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        defaultEngineId: 'agy',
        engines: [
          EngineDescriptor(
            id: 'agy',
            name: 'Antigravity (agy)',
            isDefault: true,
            verificationTier: VerificationTier.gate0Verified,
            capabilities: EngineRuntimeCapabilities(supportsImages: true),
          ),
          EngineDescriptor(
            id: 'kimi-acp',
            name: 'Kimi Code ACP',
            verificationTier: VerificationTier.unverifiedCustom,
            capabilities: EngineRuntimeCapabilities(supportsImages: false),
          ),
        ],
      );
}

class _MultiConnectorFakeClient extends _CapFakeClient {
  _MultiConnectorFakeClient(
    super.options,
    BackendCapabilitiesSnapshot snap, {
    BackendCapabilitiesSnapshot? Function()? dynamicProvider,
  }) : super(snapshotProvider: dynamicProvider ?? (() => snap));

  final List<ThreadSummary> _multiThreads = const [
    ThreadSummary(
      threadId: 'kconn::paseo::p1',
      title: 'Paseo Desktop Session',
      cwd: '/workspace/app',
      activeSegmentId: 's1',
      activeEngineId: 'paseo::claude',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000300000,
      connectorId: 'paseo',
      connectorName: 'Paseo Desktop Bridge',
    ),
    ThreadSummary(
      threadId: 'kconn::acp::a1',
      title: 'Local ACP Task',
      cwd: '/workspace/cli',
      activeSegmentId: 's1',
      activeEngineId: 'acp::agy',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
      connectorId: 'acp',
      connectorName: 'Native ACP Host',
    ),
  ];

  @override
  Future<List<ThreadSummary>> listThreads() async => List.of(_multiThreads);

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        defaultEngineId: 'paseo::claude',
        engines: [
          EngineDescriptor(
            id: 'paseo::claude',
            name: 'Claude',
            isDefault: true,
            connectorId: 'paseo',
            connectorName: 'Paseo Desktop Bridge',
          ),
          EngineDescriptor(
            id: 'acp::agy',
            name: 'Antigravity',
            connectorId: 'acp',
            connectorName: 'Native ACP Host',
          ),
          EngineDescriptor(
            id: 'acp::zcode',
            name: 'ZCode',
            connectorId: 'acp',
            connectorName: 'Native ACP Host',
          ),
        ],
      );

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = _multiThreads.firstWhere((x) => x.threadId == threadId);
    return SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      latestSeq: 2,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
      events: const [],
    );
  }
}
