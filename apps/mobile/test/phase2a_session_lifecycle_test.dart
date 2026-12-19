import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/workspace_diff_controller.dart';
import 'package:kiteon_mobile/ui/workspace_diff_inspector_body.dart';

BackendCapabilitiesMap _allNativeMap() => const BackendCapabilitiesMap(
      compliantAccess: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      sessionCrud: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      turnStreaming: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      losslessSync: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      liveDesktopContinuity:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      processTransparency:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      structuredDiff: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      permissionApproval:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      runtimeControls: CapabilityItemStatus(level: CapabilitySupportLevel.native),
      imageAttachments:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      historyPagination:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      commandsAndContext:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      workspaceHierarchy:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      crossEngineHandoff:
          CapabilityItemStatus(level: CapabilitySupportLevel.native),
      providerUsage: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    );

BackendCapabilitiesSnapshot _singleSnapshot({
  bool workspaceDiff = true,
}) {
  return BackendCapabilitiesSnapshot(
    schemaVersion: 1,
    backendId: 'orca',
    displayName: 'Orca Bridge',
    continuityMode: BackendContinuityMode.liveDesktop,
    protocolSummary: 'Official WS RPC',
    deleteSemantics: ThreadDeleteSemantics.archive,
    capabilities: _allNativeMap(),
    extensions: BackendCapabilityExtensions(workspaceDiff: workspaceDiff),
  );
}

BackendCapabilitiesSnapshot _multiSnapshot() {
  return BackendCapabilitiesSnapshot(
    schemaVersion: 1,
    backendId: 'aggregate',
    displayName: 'Multi Connector',
    continuityMode: BackendContinuityMode.liveDesktop,
    protocolSummary: 'Aggregate Hub',
    deleteSemantics: ThreadDeleteSemantics.archive,
    capabilities: _allNativeMap(),
    extensions: const BackendCapabilityExtensions(workspaceDiff: true),
    connectors: [
      ConnectorCapabilitySummary(
        connectorId: 'orca',
        displayName: 'Orca',
        status: ConnectorHealthStatus.online,
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Official WS',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: _allNativeMap(),
        extensions: const BackendCapabilityExtensions(workspaceDiff: true),
      ),
      ConnectorCapabilitySummary(
        connectorId: 'acp',
        displayName: 'ACP Agent',
        status: ConnectorHealthStatus.online,
        continuityMode: BackendContinuityMode.headlessLocal,
        protocolSummary: 'Stdio ACP',
        deleteSemantics: ThreadDeleteSemantics.delete,
        capabilities: _allNativeMap(),
        extensions: const BackendCapabilityExtensions(workspaceDiff: false),
      ),
    ],
  );
}

class _LifecycleFakeClient extends KiteonClient {
  _LifecycleFakeClient(
    super.options, {
    required this.snapshotFn,
    required this.changesFn,
    required this.diffFn,
  });

  final Future<BackendCapabilitiesSnapshot?> Function() snapshotFn;
  final Future<WorkspaceChangesSnapshot> Function({
    String? workspaceId,
    String? threadId,
  }) changesFn;
  final Future<WorkspaceFileDiffResult> Function({
    required String path,
    String? workspaceId,
    String? threadId,
    String? area,
    bool? staged,
    String? oldPath,
  }) diffFn;

  bool _connected = false;
  final _ev = StreamController<EventRecord>.broadcast();
  final _sync = StreamController<SyncBatch>.broadcast();
  final _upd = StreamController<ThreadSummary>.broadcast();
  final _del = StreamController<String>.broadcast();
  final _eng = StreamController<EngineCatalog>.broadcast();
  final _st = StreamController<KiteonConnectionState>.broadcast();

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

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_p2a_1',
      daemonName: 'Desktop Host',
      paired: true,
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => const [];

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        defaultEngineId: 'codex',
        engines: [EngineDescriptor(id: 'codex', name: 'Codex', isDefault: true)],
      );

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(
        supported: true,
        projects: [],
        workspaces: [],
      );

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() => snapshotFn();

  @override
  Future<WorkspaceChangesSnapshot> getWorkspaceChanges({
    String? workspaceId,
    String? threadId,
    bool? includeBranchCompare,
    String? baseRef,
  }) =>
      changesFn(workspaceId: workspaceId, threadId: threadId);

  @override
  Future<WorkspaceFileDiffResult> getWorkspaceFileDiff({
    required String path,
    String? workspaceId,
    String? threadId,
    String? area,
    bool? staged,
    String? oldPath,
    String? baseRef,
  }) =>
      diffFn(
        path: path,
        workspaceId: workspaceId,
        threadId: threadId,
        area: area,
        staged: staged,
        oldPath: oldPath,
      );

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    throw UnimplementedError('Unused in lifecycle test');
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
  }
}

HostProfile _host() => const HostProfile(
      daemonId: 'd_p2a_1',
      daemonName: 'Desktop Host',
      url: 'ws://127.0.0.1:8787/ws',
      daemonIdentityPub: 'pub_p2a_1',
      addedAt: 1763000000000,
    );

void main() {
  group('Phase 2A Mobile P1-1 lifecycle & multi-connector guards', () {
    test('non-demo disconnect clears workspaceDiffController cache completely',
        () async {
      final store = HostStore(InMemoryKeyValueStore());
      final host = _host();
      await store.saveHost(host);
      final ctrl = SessionController(
        hostStore: store,
        clientFactory: (opts) => _LifecycleFakeClient(
          opts,
          snapshotFn: () async => _singleSnapshot(),
          changesFn: ({workspaceId, threadId}) async =>
              const WorkspaceChangesSnapshot(
            supported: true,
            workspaceId: 'wt_1',
            entries: [
              WorkspaceChangeEntry(
                path: 'lib/main.dart',
                status: 'modified',
                area: 'unstaged',
              ),
            ],
          ),
          diffFn: ({
            required path,
            workspaceId,
            threadId,
            area,
            staged,
            oldPath,
          }) async =>
              WorkspaceFileDiffResult.text(
            diff: DiffContent(path: path, oldText: 'v1', newText: 'v2'),
          ),
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      expect(await ctrl.connectSavedHost(host), isTrue);

      final tKey = WorkspaceDiffController.targetKey(
        hostKey: ctrl.activeHostKey,
        workspaceId: 'wt_1',
      );
      final fKey = WorkspaceDiffController.fileCacheKey(
        targetKey: tKey,
        path: 'lib/main.dart',
        area: 'unstaged',
      );
      await ctrl.workspaceDiffController.loadChanges(
        key: tKey,
        workspaceId: 'wt_1',
      );
      const entry = WorkspaceChangeEntry(
        path: 'lib/main.dart',
        status: 'modified',
        area: 'unstaged',
      );
      ctrl.workspaceDiffController.setSelectedEntry(
        tKey,
        const WorkspaceSelectedEntry(path: 'lib/main.dart', area: 'unstaged'),
      );
      await ctrl.workspaceDiffController.loadFileDiff(
        key: tKey,
        entry: entry,
        workspaceId: 'wt_1',
      );
      expect(ctrl.workspaceDiffController.snapshotFor(tKey), isNotNull);
      expect(ctrl.workspaceDiffController.fileDiffFor(fKey), isNotNull);
      expect(ctrl.workspaceDiffController.selectedEntryFor(tKey), isNotNull);

      await ctrl.disconnect();
      expect(ctrl.workspaceDiffController.snapshotFor(tKey), isNull);
      expect(ctrl.workspaceDiffController.fileDiffFor(fKey), isNull);
      expect(ctrl.workspaceDiffController.selectedEntryFor(tKey), isNull);
    });

    test(
        'same-host successful reconnect clears stale diff cache without dropping post-reconnect load',
        () async {
      final store = HostStore(InMemoryKeyValueStore());
      final host = _host();
      await store.saveHost(host);
      var connectRound = 0;
      Completer<BackendCapabilitiesSnapshot?>? secondCapCompleter;

      final ctrl = SessionController(
        hostStore: store,
        clientFactory: (opts) {
          connectRound += 1;
          final round = connectRound;
          return _LifecycleFakeClient(
            opts,
            snapshotFn: () {
              final c = secondCapCompleter;
              if (round == 2 && c != null) {
                return c.future;
              }
              return Future.value(_singleSnapshot());
            },
            changesFn: ({workspaceId, threadId}) async =>
                WorkspaceChangesSnapshot(
              supported: true,
              workspaceId: 'wt_1',
              entries: [
                WorkspaceChangeEntry(
                  path: round == 1 ? 'stale.dart' : 'fresh.dart',
                  status: 'modified',
                  area: 'unstaged',
                ),
              ],
            ),
            diffFn: ({
              required path,
              workspaceId,
              threadId,
              area,
              staged,
              oldPath,
            }) async =>
                WorkspaceFileDiffResult.text(
              diff: DiffContent(
                path: path,
                oldText: 'old',
                newText: round == 1 ? 'STALE' : 'FRESH',
              ),
            ),
          );
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      expect(await ctrl.connectSavedHost(host), isTrue);

      final tKey = WorkspaceDiffController.targetKey(
        hostKey: ctrl.activeHostKey,
        workspaceId: 'wt_1',
      );
      await ctrl.workspaceDiffController.loadChanges(
        key: tKey,
        workspaceId: 'wt_1',
      );
      expect(
        ctrl.workspaceDiffController.snapshotFor(tKey)?.entries.single.path,
        'stale.dart',
      );

      // Reconnect to the SAME host with a delayed getCapabilities response.
      secondCapCompleter = Completer<BackendCapabilitiesSnapshot?>();
      final reconnectFuture = ctrl.connectSavedHost(host);
      // Let handshake & synchronous reconnect clear execute before cap resolves.
      await Future<void>.delayed(Duration.zero);
      expect(ctrl.workspaceDiffController.snapshotFor(tKey), isNull);

      // A fresh load started during the reconnect window must survive cap completion.
      await ctrl.workspaceDiffController.loadChanges(
        key: tKey,
        workspaceId: 'wt_1',
      );
      secondCapCompleter.complete(_singleSnapshot());
      expect(await reconnectFuture, isTrue);
      await Future<void>.delayed(Duration.zero);

      expect(
        ctrl.workspaceDiffController.snapshotFor(tKey)?.entries.single.path,
        'fresh.dart',
      );
    });

    testWidgets(
        'mounted WorkspaceDiffInspectorBody drops stale diff and reloads after same-host reconnect',
        (tester) async {
      final store = HostStore(InMemoryKeyValueStore());
      final host = _host();
      await store.saveHost(host);
      var connectRound = 0;

      final ctrl = SessionController(
        hostStore: store,
        clientFactory: (opts) {
          connectRound += 1;
          final round = connectRound;
          return _LifecycleFakeClient(
            opts,
            snapshotFn: () async => _singleSnapshot(),
            changesFn: ({workspaceId, threadId}) async =>
                WorkspaceChangesSnapshot(
              supported: true,
              workspaceId: 'wt_1',
              entries: [
                WorkspaceChangeEntry(
                  path: round == 1 ? 'pre_disconnect.dart' : 'post_reconnect.dart',
                  status: 'modified',
                  area: 'unstaged',
                ),
              ],
            ),
            diffFn: ({
              required path,
              workspaceId,
              threadId,
              area,
              staged,
              oldPath,
            }) async =>
                WorkspaceFileDiffResult.text(
              diff: DiffContent(path: path, oldText: 'a', newText: 'b'),
            ),
          );
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      expect(await ctrl.connectSavedHost(host), isTrue);

      final tKey = WorkspaceDiffController.targetKey(
        hostKey: ctrl.activeHostKey,
        workspaceId: 'wt_1',
      );
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData.light().copyWith(extensions: const [AppThemeSpec.light]),
        home: Scaffold(
          body: SizedBox(
            width: 420,
            height: 600,
            child: WorkspaceDiffInspectorBody(
              controller: ctrl.workspaceDiffController,
              targetKey: tKey,
              workspaceDiffSupported: true,
              sessionDiffs: const [],
              strings: const KiteonStrings(false),
              workspaceId: 'wt_1',
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('pre_disconnect.dart'), findsOneWidget);

      expect(await ctrl.connectSavedHost(host), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('pre_disconnect.dart'), findsNothing);
      expect(find.text('post_reconnect.dart'), findsOneWidget);
      expect(find.text(const KiteonStrings(false).workspaceDiffUnsupported),
          findsNothing);
    });

    test(
        'supportsWorkspaceDiffFor and supportsWorkspaceDiffForWorkspace fail-closed on missing connectorId and block assistant items',
        () async {
      final store = HostStore(InMemoryKeyValueStore());
      final host = _host();
      await store.saveHost(host);
      final ctrl = SessionController(
        hostStore: store,
        clientFactory: (opts) => _LifecycleFakeClient(
          opts,
          snapshotFn: () async => _multiSnapshot(),
          changesFn: ({workspaceId, threadId}) async =>
              const WorkspaceChangesSnapshot(supported: true, entries: []),
          diffFn: ({
            required path,
            workspaceId,
            threadId,
            area,
            staged,
            oldPath,
          }) async =>
              throw UnimplementedError(),
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      expect(await ctrl.connectSavedHost(host), isTrue);
      await Future<void>.delayed(Duration.zero);

      ThreadSummary mkThread({
        required String id,
        String? connectorId,
        String? workspaceCategory,
      }) =>
          ThreadSummary(
            threadId: id,
            title: id,
            cwd: '/repo',
            activeSegmentId: 'seg_1',
            activeEngineId: 'codex',
            status: 'idle',
            latestSeq: 1,
            createdAt: 1,
            updatedAt: 1,
            connectorId: connectorId,
            workspaceCategory: workspaceCategory,
          );

      // Null guards
      expect(ctrl.supportsWorkspaceDiffFor(null), isFalse);
      expect(ctrl.supportsWorkspaceDiffForWorkspace(null), isFalse);

      // Multi-connector fail-closed when connectorId is absent or unknown
      expect(ctrl.supportsWorkspaceDiffFor(mkThread(id: 'missing')), isFalse);
      expect(
        ctrl.supportsWorkspaceDiffFor(mkThread(id: 'unknown', connectorId: 'nope')),
        isFalse,
      );
      expect(
        ctrl.supportsWorkspaceDiffForWorkspace(const WorkspaceDescriptor(
          workspaceId: 'w_missing',
          title: 'Missing',
          cwd: '/repo',
          kind: 'worktree',
        )),
        isFalse,
      );
      expect(
        ctrl.supportsWorkspaceDiffForWorkspace(const WorkspaceDescriptor(
          workspaceId: 'w_unknown',
          title: 'Unknown',
          cwd: '/repo',
          kind: 'worktree',
          connectorId: 'nope',
        )),
        isFalse,
      );

      // Matching connector honors its own extension flag
      expect(
        ctrl.supportsWorkspaceDiffFor(mkThread(id: 'orca_t', connectorId: 'orca')),
        isTrue,
      );
      expect(
        ctrl.supportsWorkspaceDiffFor(mkThread(id: 'acp_t', connectorId: 'acp')),
        isFalse,
      );
      expect(
        ctrl.supportsWorkspaceDiffForWorkspace(const WorkspaceDescriptor(
          workspaceId: 'w_orca',
          title: 'Orca WT',
          cwd: '/repo',
          kind: 'worktree',
          connectorId: 'orca',
        )),
        isTrue,
      );
      expect(
        ctrl.supportsWorkspaceDiffForWorkspace(const WorkspaceDescriptor(
          workspaceId: 'w_acp',
          title: 'ACP WT',
          cwd: '/repo',
          kind: 'worktree',
          connectorId: 'acp',
        )),
        isFalse,
      );

      // Assistant workspace and thread are always blocked even on Orca
      expect(
        ctrl.supportsWorkspaceDiffFor(mkThread(
          id: 'bot_t',
          connectorId: 'orca',
          workspaceCategory: 'assistant',
        )),
        isFalse,
      );
      expect(
        ctrl.supportsWorkspaceDiffForWorkspace(const WorkspaceDescriptor(
          workspaceId: 'w_bot',
          title: 'Helper Bot',
          cwd: '/bot',
          kind: 'directory',
          category: 'assistant',
          connectorId: 'orca',
        )),
        isFalse,
      );
    });
  });
}
