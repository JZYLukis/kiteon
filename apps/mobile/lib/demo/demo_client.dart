import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

/// Fully offline simulated [KiteonClient] for Demo Mode and deterministic UI
/// testing. Makes zero network calls and never writes to secure storage.
class DemoKiteonClient extends KiteonClient {
  DemoKiteonClient(super.options,
      {BackendCapabilitiesSnapshot? demoCapabilities})
      : _demoCapabilities = demoCapabilities {
    _seedDemoData();
  }

  final BackendCapabilitiesSnapshot? _demoCapabilities;

  bool _connected = false;
  bool _disposed = false;
  int _threadCounter = 4;
  int _segmentCounter = 10;

  static const List<ConfigOptionValue> _agyDemoModels = [
    ConfigOptionValue(value: 'gemini-2.5-pro', name: 'Gemini 2.5 Pro'),
    ConfigOptionValue(value: 'gemini-2.5-flash', name: 'Gemini 2.5 Flash'),
  ];

  static const List<ConfigOptionValue> _zcodeDemoModels = [
    ConfigOptionValue(value: 'bigmodel/glm-5.4', name: 'GLM-5.4 (Zhipu)'),
    ConfigOptionValue(value: 'moonshot-kimi/kimi-k3', name: 'Kimi K3 (1M)'),
  ];

  final Map<String, String> _lastModelByEngine = {};
  final StreamController<EventRecord> _eventsCtrl = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _syncCtrl = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _threadUpdatedCtrl = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _threadDeletedCtrl = StreamController<String>.broadcast();
  final StreamController<EngineCatalog> _enginesUpdatedCtrl = StreamController<EngineCatalog>.broadcast();
  final StreamController<WorkspaceDirectorySnapshot> _workspacesUpdatedCtrl =
      StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final StreamController<KiteonConnectionState> _stateCtrl = StreamController<KiteonConnectionState>.broadcast();

  final Map<String, ThreadSummary> _threads = {};
  final Map<String, List<EventRecord>> _journals = {};
  final Map<String, List<PendingPermission>> _pendingPermissions = {};
  final Map<String, SessionConfigSnapshot> _configs = {};
  final Map<String, String> _pendingHandoffNotes = {};

  @override
  Stream<EventRecord> get events => _eventsCtrl.stream;
  @override
  Stream<SyncBatch> get syncBatches => _syncCtrl.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _threadUpdatedCtrl.stream;
  @override
  Stream<String> get threadDeletes => _threadDeletedCtrl.stream;
  @override
  Stream<EngineCatalog> get engineUpdates => _enginesUpdatedCtrl.stream;
  @override
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _workspacesUpdatedCtrl.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _stateCtrl.stream;
  @override
  KiteonConnectionState get connectionState =>
      _connected ? KiteonConnectionState.connected : KiteonConnectionState.disconnected;
  @override
  bool get isConnected => _connected && !_disposed;

  void _seedDemoData() {
    final now = DateTime.now().millisecondsSinceEpoch;

    // Thread 1: Waiting for permission approval in workspace A
    const t1Id = 'demo_thr_auth';
    _threads[t1Id] = ThreadSummary(
      threadId: t1Id,
      title: 'Fix OAuth PKCE redirect validation',
      cwd: '/workspace/api-gateway',
      activeSegmentId: 'seg_demo_1',
      activeEngineId: 'agy',
      status: 'waiting_permission',
      latestSeq: 5,
      createdAt: now - 180000,
      updatedAt: now - 15000,
    );
    _configs[t1Id] = _defaultConfigForEngine('agy', modeId: 'code', contextUsed: 9200);
    const pkceOld = 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  return uri.startsWith(allowed);\n}';
    const pkceNew = 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  const a = new URL(uri);\n  const b = new URL(allowed);\n  return a.origin === b.origin && a.pathname === b.pathname;\n}';
    const demoPerm = PendingPermission(
      requestId: 'demo_perm_1',
      threadId: t1Id,
      segmentId: 'seg_demo_1',
      title: 'Edit src/auth/pkce.ts',
      kind: 'edit',
      locations: ['/workspace/api-gateway/src/auth/pkce.ts'],
      diffs: [
        DiffContent(path: 'src/auth/pkce.ts', oldText: pkceOld, newText: pkceNew),
      ],
      options: [
        PermissionOption(optionId: 'allow_once', name: 'Allow Once', kind: 'allow_once'),
        PermissionOption(optionId: 'reject_once', name: 'Reject', kind: 'reject_once'),
      ],
      createdAt: 1,
    );
    _pendingPermissions[t1Id] = [demoPerm];
    _journals[t1Id] = [
      EventRecord(
        seq: 1,
        ts: now - 180000,
        threadId: t1Id,
        segmentId: 'seg_demo_1',
        kind: 'segment_started',
        payload: const {'engineId': 'agy'},
      ),
      EventRecord(
        seq: 2,
        ts: now - 170000,
        threadId: t1Id,
        segmentId: 'seg_demo_1',
        kind: 'user_message',
        payload: const {'text': 'Tighten PKCE redirect URI origin validation and add a regression test.'},
      ),
      EventRecord(
        seq: 3,
        ts: now - 160000,
        threadId: t1Id,
        segmentId: 'seg_demo_1',
        kind: 'thought_chunk',
        payload: const {'text': 'Inspecting src/auth/pkce.ts to verify prefix matching bypass edge cases.'},
      ),
      EventRecord(
        seq: 4,
        ts: now - 150000,
        threadId: t1Id,
        segmentId: 'seg_demo_1',
        kind: 'tool_call',
        payload: const {
          'toolCallId': 'tc_demo_read',
          'title': 'Read src/auth/pkce.ts',
          'status': 'completed',
          'locations': ['src/auth/pkce.ts'],
        },
      ),
      EventRecord(
        seq: 5,
        ts: now - 15000,
        threadId: t1Id,
        segmentId: 'seg_demo_1',
        kind: 'permission_request',
        payload: const {
          'requestId': 'demo_perm_1',
          'threadId': t1Id,
          'segmentId': 'seg_demo_1',
          'title': 'Edit src/auth/pkce.ts',
          'locations': ['/workspace/api-gateway/src/auth/pkce.ts'],
          'diffs': [
            {
              'path': 'src/auth/pkce.ts',
              'oldText': 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  return uri.startsWith(allowed);\n}',
              'newText': 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  const a = new URL(uri);\n  const b = new URL(allowed);\n  return a.origin === b.origin && a.pathname === b.pathname;\n}',
            },
          ],
          'options': [
            {'optionId': 'allow_once', 'name': 'Allow Once', 'kind': 'allow_once'},
            {'optionId': 'reject_once', 'name': 'Reject', 'kind': 'reject_once'},
          ],
          'createdAt': 1,
        },
      ),
    ];

    // Thread 2: Completed conversation with diff in workspace B
    const t2Id = 'demo_thr_ui';
    _threads[t2Id] = ThreadSummary(
      threadId: t2Id,
      title: 'Add monochrome theme contrast guard',
      cwd: '/workspace/kiteon-mobile',
      activeSegmentId: 'seg_demo_2',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 6,
      createdAt: now - 600000,
      updatedAt: now - 120000,
    );
    _configs[t2Id] = _defaultConfigForEngine('agy', modeId: 'architect', contextUsed: 18400);
    _pendingPermissions[t2Id] = [];
    _journals[t2Id] = [
      EventRecord(
        seq: 1,
        ts: now - 600000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'segment_started',
        payload: const {'engineId': 'agy'},
      ),
      EventRecord(
        seq: 2,
        ts: now - 590000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'user_message',
        payload: const {'text': 'Audit contrast tokens for light and dark surfaces.'},
      ),
      EventRecord(
        seq: 3,
        ts: now - 580000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'thought_chunk',
        payload: const {'text': 'Checking foreground/background WCAG AA ratios across both palettes.'},
      ),
      EventRecord(
        seq: 4,
        ts: now - 560000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'tool_call',
        payload: const {
          'toolCallId': 'tc_demo_theme',
          'title': 'Update lib/core/theme.dart',
          'status': 'completed',
          'locations': ['lib/core/theme.dart'],
          'diffs': [
            {
              'path': 'lib/core/theme.dart',
              'oldText': 'destructive: Color(0xFFE03131),',
              'newText': 'destructive: Color(0xFFC62828),',
            }
          ],
        },
      ),
      EventRecord(
        seq: 5,
        ts: now - 540000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'message_chunk',
        payload: const {
          'text': 'Updated destructive contrast tokens and verified WCAG AA compliance:\n\n'
              '| Token | Light | Dark |\n'
              '| --- | --- | --- |\n'
              '| `destructive` | `#C62828` | `#FF5C5C` |\n'
              '| `foregroundSubtlest` | `67%` | `65%` |\n\n'
              '```dart\nfinal ratio = contrastRatio(colors.destructive, colors.card);\nexpect(ratio, greaterThanOrEqualTo(4.5));\n```'
        },
      ),
      EventRecord(
        seq: 6,
        ts: now - 530000,
        threadId: t2Id,
        segmentId: 'seg_demo_2',
        kind: 'turn_completed',
        payload: const {'stopReason': 'end_turn'},
      ),
    ];

    // Thread 3: Second thread in workspace B (demonstrates workspace grouping)
    const t3Id = 'demo_thr_docs';
    _threads[t3Id] = ThreadSummary(
      threadId: t3Id,
      title: 'Review E2EE handshake test vectors',
      cwd: '/workspace/kiteon-mobile',
      activeSegmentId: 'seg_demo_3',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 2,
      createdAt: now - 900000,
      updatedAt: now - 400000,
    );
    _configs[t3Id] = _defaultConfigForEngine('agy', modeId: 'code', contextUsed: 4100);
    _pendingPermissions[t3Id] = [];
    _journals[t3Id] = [
      EventRecord(
        seq: 1,
        ts: now - 900000,
        threadId: t3Id,
        segmentId: 'seg_demo_3',
        kind: 'segment_started',
        payload: const {'engineId': 'agy'},
      ),
      EventRecord(
        seq: 2,
        ts: now - 890000,
        threadId: t3Id,
        segmentId: 'seg_demo_3',
        kind: 'message_chunk',
        payload: const {'text': 'All cross-language HKDF and AES-256-GCM test vectors verified byte-for-byte.'},
      ),
    ];

    // Thread 4: Subagent audit + Plan approval card (populates 2x2 grid & Plan/Subagent inspector tabs)
    const t4Id = 'demo_thr_plan';
    const demoPlanMarkdown = '## Multi-Pane Cockpit Rollout\n\n'
        '1. **Adaptive Foundation** — 600dp/1080dp width tiers & edge gesture exclusion.\n'
        '2. **Companion Inspector** — Docked Diff / Subagent / Plan workbench.\n'
        '3. **Concurrent Grid** — 1 / 2 / 3 / 4 panes with focus-aware reply dock.\n\n'
        '- Preserves narrow single-pane ergonomics\n'
        '- Aligns split dividers with vertical display folds';
    _threads[t4Id] = ThreadSummary(
      threadId: t4Id,
      title: 'Plan multi-pane cockpit rollout',
      cwd: '/workspace/kiteon-mobile',
      activeSegmentId: 'seg_demo_4',
      activeEngineId: 'zcode',
      status: 'waiting_permission',
      latestSeq: 4,
      createdAt: now - 1100000,
      updatedAt: now - 520000,
    );
    _configs[t4Id] = _defaultConfigForEngine('zcode', modeId: 'plan', contextUsed: 12600);
    const demoPlanPerm = PendingPermission(
      requestId: 'demo_perm_plan',
      threadId: t4Id,
      segmentId: 'seg_demo_4',
      title: 'Implementation Plan: Multi-Pane Cockpit',
      kind: 'plan',
      interactionType: 'plan',
      description: demoPlanMarkdown,
      options: [
        PermissionOption(optionId: 'allow_plan', name: 'Approve Plan', kind: 'allow_once'),
        PermissionOption(optionId: 'reject_plan', name: 'Request Changes', kind: 'reject_once'),
      ],
      createdAt: 2,
    );
    _pendingPermissions[t4Id] = [demoPlanPerm];
    _journals[t4Id] = [
      EventRecord(
        seq: 1,
        ts: now - 1100000,
        threadId: t4Id,
        segmentId: 'seg_demo_4',
        kind: 'segment_started',
        payload: const {'engineId': 'zcode'},
      ),
      EventRecord(
        seq: 2,
        ts: now - 1090000,
        threadId: t4Id,
        segmentId: 'seg_demo_4',
        kind: 'user_message',
        payload: const {'text': 'Audit wide-screen breakpoints and draft an incremental rollout plan.'},
      ),
      EventRecord(
        seq: 3,
        ts: now - 1060000,
        threadId: t4Id,
        segmentId: 'seg_demo_4',
        kind: 'tool_call',
        payload: {
          'toolCallId': 'tc_demo_subagent_audit',
          'title': 'Subagent: Layout Breakpoint Audit',
          'kind': 'subagent',
          'status': 'completed',
          'subagent': {
            'id': 'sub_layout_audit',
            'agentType': 'research',
            'title': 'Layout Breakpoint Audit',
            'description': 'Verify 600dp / 760dp / 1080dp tiers and 2.0x textScale safety',
            'prompt': 'Scan TaskHomeShell and ConversationPane for width breakpoints and modal sheet constraints.',
            'status': 'completed',
            'stepCount': 2,
            'steps': [
              {
                'id': 'step_1',
                'kind': 'tool',
                'title': 'Inspect wide_layout_widgets.dart breakpoints',
                'toolKind': 'read',
                'status': 'completed',
                'ts': now - 1080000,
              },
              {
                'id': 'step_2',
                'kind': 'message',
                'title': 'Summarized modal width tiers and hinge alignment rules',
                'status': 'completed',
                'text': 'Confirmed 600dp wide threshold, 1080dp desktop threshold, and hinge snap margins.',
                'ts': now - 1065000,
              },
            ],
            'result': 'Verified 600dp/760dp/1080dp tiers, two-column sheet layout, and vertical hinge snapping.',
            'startedAt': now - 1085000,
            'updatedAt': now - 1060000,
          },
        },
      ),
      EventRecord(
        seq: 4,
        ts: now - 520000,
        threadId: t4Id,
        segmentId: 'seg_demo_4',
        kind: 'permission_request',
        payload: const {
          'requestId': 'demo_perm_plan',
          'threadId': t4Id,
          'segmentId': 'seg_demo_4',
          'title': 'Implementation Plan: Multi-Pane Cockpit',
          'kind': 'plan',
          'interactionType': 'plan',
          'description': demoPlanMarkdown,
          'options': [
            {'optionId': 'allow_plan', 'name': 'Approve Plan', 'kind': 'allow_once'},
            {'optionId': 'reject_plan', 'name': 'Request Changes', 'kind': 'reject_once'},
          ],
          'createdAt': 2,
        },
      ),
    ];
  }

  @override
  Future<ServerReadyInfo> connect() async {
    if (_disposed) {
      throw KiteonClientException('Demo client disposed', code: 'DISCONNECTED');
    }
    _connected = true;
    if (!_stateCtrl.isClosed) {
      _stateCtrl.add(KiteonConnectionState.connected);
    }
    return const ServerReadyInfo(
      daemonId: 'demo_daemon_local',
      daemonName: 'Offline Demo Host',
      paired: true,
    );
  }

  void _requireConnected() {
    if (_disposed) {
      throw KiteonClientException('Demo client disposed', code: 'DISCONNECTED');
    }
    if (!_connected) {
      throw KiteonClientException('Demo client is not connected', code: 'NOT_CONNECTED');
    }
  }

  EngineCatalog _buildDemoCatalog() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return EngineCatalog(
      defaultEngineId: 'agy',
      engines: [
        EngineDescriptor(
          id: 'agy',
          name: 'Antigravity (agy)',
          isDefault: true,
          models: _agyDemoModels,
          defaultModelId: 'gemini-2.5-pro',
          lastModelId: _lastModelByEngine['agy'],
          modelsUpdatedAt: now,
        ),
        EngineDescriptor(
          id: 'zcode',
          name: 'ZCode (zcode-acp)',
          models: _zcodeDemoModels,
          defaultModelId: 'bigmodel/glm-5.4',
          lastModelId: _lastModelByEngine['zcode'],
          modelsUpdatedAt: now,
        ),
      ],
    );
  }

  void _emitEngineCatalog() {
    if (!_enginesUpdatedCtrl.isClosed) {
      _enginesUpdatedCtrl.add(_buildDemoCatalog());
    }
  }

  @override
  Future<EngineCatalog> listEngines() async {
    _requireConnected();
    return _buildDemoCatalog();
  }

  @override
  Future<EngineCatalog> probeEngineModels({String? engineId, bool force = false}) async {
    _requireConnected();
    if (engineId != null && engineId != 'agy' && engineId != 'zcode') {
      throw KiteonClientException('Unknown demo engine: $engineId', code: 'UNKNOWN_ENGINE');
    }
    final catalog = _buildDemoCatalog();
    _emitEngineCatalog();
    return catalog;
  }

  SessionConfigSnapshot _defaultConfigForEngine(
    String engineId, {
    String? modeId,
    String? modelId,
    int? contextUsed,
  }) {
    if (engineId == 'zcode') {
      final mode = modeId ?? 'guarded';
      final validModel = (modelId != null && _zcodeDemoModels.any((m) => m.value == modelId))
          ? modelId
          : 'bigmodel/glm-5.4';
      return SessionConfigSnapshot(
        currentModeId: mode,
        currentModelId: validModel,
        contextUsed: contextUsed ?? 3200,
        contextSize: 200000,
        availableCommands: const [
          SlashCommandInfo(name: 'plan', description: 'Switch to plan mode before editing'),
          SlashCommandInfo(name: 'compact', description: 'Summarize context window'),
          SlashCommandInfo(name: 'review', description: 'Review current workspace diff'),
        ],
        configOptions: [
          ConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: mode,
            options: const [
              ConfigOptionValue(value: 'guarded', name: 'Guarded'),
              ConfigOptionValue(value: 'auto', name: 'Auto'),
              ConfigOptionValue(value: 'plan', name: 'Plan'),
            ],
          ),
          ConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: validModel,
            options: _zcodeDemoModels,
          ),
          const ConfigOption(
            id: 'thought_level',
            name: 'Reasoning',
            category: 'thought_level',
            currentValue: 'high',
            options: [
              ConfigOptionValue(value: 'low', name: 'Low'),
              ConfigOptionValue(value: 'high', name: 'High'),
            ],
          ),
        ],
      );
    }
    final mode = modeId ?? 'code';
    final validModel = (modelId != null && _agyDemoModels.any((m) => m.value == modelId))
        ? modelId
        : 'gemini-2.5-pro';
    return SessionConfigSnapshot(
      currentModeId: mode,
      currentModelId: validModel,
      contextUsed: contextUsed ?? 2400,
      contextSize: 200000,
      availableCommands: const [
        SlashCommandInfo(name: 'plan', description: 'Draft an implementation plan'),
        SlashCommandInfo(name: 'review', description: 'Audit diff and test coverage'),
        SlashCommandInfo(name: 'fix', description: 'Diagnose and fix failing checks'),
      ],
      configOptions: [
        ConfigOption(
          id: 'mode',
          name: 'Mode',
          category: 'mode',
          currentValue: mode,
          options: const [
            ConfigOptionValue(value: 'code', name: 'Code'),
            ConfigOptionValue(value: 'architect', name: 'Architect'),
            ConfigOptionValue(value: 'ask', name: 'Ask'),
          ],
        ),
        ConfigOption(
          id: 'model',
          name: 'Model',
          category: 'model',
          currentValue: validModel,
          options: _agyDemoModels,
        ),
        const ConfigOption(
          id: 'thought_level',
          name: 'Reasoning',
          category: 'thought_level',
          currentValue: 'medium',
          options: [
            ConfigOptionValue(value: 'low', name: 'Low'),
            ConfigOptionValue(value: 'medium', name: 'Medium'),
            ConfigOptionValue(value: 'high', name: 'High'),
          ],
        ),
      ],
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    _requireConnected();
    final list = _threads.values.toList()..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List.unmodifiable(list);
  }

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async {
    _requireConnected();
    return const WorkspaceDirectorySnapshot(supported: false);
  }

  @override
  Future<WorkspaceDescriptor> createWorkspace({
    required String kind,
    String? path,
    String? projectId,
    String? title,
    String? mode,
    String? branchName,
    String? baseBranch,
  }) async {
    _requireConnected();
    throw KiteonClientException(
      'Workspace actions are not supported in demo mode',
      code: 'UNSUPPORTED_BY_BACKEND',
    );
  }

  @override
  Future<WorkspaceDescriptor> renameWorkspace({
    required String workspaceId,
    required String title,
  }) async {
    _requireConnected();
    throw KiteonClientException(
      'Workspace actions are not supported in demo mode',
      code: 'UNSUPPORTED_BY_BACKEND',
    );
  }

  @override
  Future<void> archiveWorkspace(String workspaceId) async {
    _requireConnected();
    throw KiteonClientException(
      'Workspace actions are not supported in demo mode',
      code: 'UNSUPPORTED_BY_BACKEND',
    );
  }

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    _requireConnected();
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = 'demo_thr_${++_threadCounter}';
    final chosenEngine = (engineId == 'agy' || engineId == 'zcode') ? engineId! : 'agy';
    final initialConfig = _defaultConfigForEngine(chosenEngine, modelId: modelId);
    if (modelId != null && initialConfig.currentModelId != null) {
      _lastModelByEngine[chosenEngine] = initialConfig.currentModelId!;
      _emitEngineCatalog();
    }
    final summary = ThreadSummary(
      threadId: id,
      title: (title != null && title.trim().isNotEmpty) ? title.trim() : '',
      cwd: cwd.trim().isNotEmpty ? cwd.trim() : '/workspace/demo',
      activeSegmentId: 'seg_$id',
      activeEngineId: chosenEngine,
      status: 'idle',
      latestSeq: 1,
      createdAt: now,
      updatedAt: now,
    );
    _threads[id] = summary;
    _configs[id] = initialConfig;
    _pendingPermissions[id] = [];
    _journals[id] = [
      EventRecord(
        seq: 1,
        ts: now,
        threadId: id,
        segmentId: 'seg_$id',
        kind: 'segment_started',
        payload: {
          'engineId': summary.activeEngineId,
          if (initialConfig.currentModelId != null) 'modelId': initialConfig.currentModelId,
        },
      ),
    ];
    if (!_threadUpdatedCtrl.isClosed) _threadUpdatedCtrl.add(summary);
    return summary;
  }

  @override
  Future<EngineSwitchResult> switchEngine({
    required String threadId,
    required String engineId,
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) async {
    _requireConnected();
    final thread = _threads[threadId];
    if (thread == null) {
      throw KiteonClientException('Demo thread not found', code: 'THREAD_NOT_FOUND');
    }
    if (engineId != 'agy' && engineId != 'zcode') {
      throw KiteonClientException('Unknown demo engine: $engineId', code: 'UNKNOWN_ENGINE');
    }
    if (thread.activeEngineId == engineId) {
      throw KiteonClientException('Thread is already using engine: $engineId', code: 'SAME_ENGINE');
    }
    if (thread.status == 'running' || thread.status == 'waiting_permission') {
      throw KiteonClientException('Cannot switch engine while a turn is in progress', code: 'TURN_IN_PROGRESS');
    }

    final prevEngine = thread.activeEngineId;
    final newSegId = 'seg_demo_handoff_${++_segmentCounter}';
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextConfig = _defaultConfigForEngine(engineId, modelId: modelId);
    if (modelId != null && nextConfig.currentModelId != null) {
      _lastModelByEngine[engineId] = nextConfig.currentModelId!;
      _emitEngineCatalog();
    }
    final trimmedNote = handoffNote?.trim() ?? '';
    final preview = includeHandoffContext
        ? 'Handoff $prevEngine -> $engineId${trimmedNote.isNotEmpty ? ' · $trimmedNote' : ''}'
        : null;

    _configs[threadId] = nextConfig;
    if (includeHandoffContext) {
      _pendingHandoffNotes[threadId] =
          'Continued from `$prevEngine`${trimmedNote.isNotEmpty ? ' (note: $trimmedNote)' : ''}';
    } else {
      _pendingHandoffNotes.remove(threadId);
    }

    _threads[threadId] = ThreadSummary(
      threadId: thread.threadId,
      title: thread.title,
      cwd: thread.cwd,
      activeSegmentId: newSegId,
      activeEngineId: engineId,
      status: 'idle',
      latestSeq: thread.latestSeq,
      createdAt: thread.createdAt,
      updatedAt: now,
      projectId: thread.projectId,
      projectName: thread.projectName,
      workspaceId: thread.workspaceId,
      workspaceTitle: thread.workspaceTitle,
      workspaceKind: thread.workspaceKind,
      branch: thread.branch,
    );

    _append(
      threadId,
      'segment_started',
      {
        'engineId': engineId,
        'previousEngineId': prevEngine,
        'handoff': true,
        'handoffContextIncluded': includeHandoffContext,
        if (preview != null) 'handoffPreview': preview,
      },
      status: 'idle',
    );
    _append(
      threadId,
      'config_update',
      nextConfig.toJson(),
      status: 'idle',
    );

    final updated = _threads[threadId]!;
    final segment = EngineSegment(
      segmentId: newSegId,
      engineId: engineId,
      engineSessionId: 'sess_$newSegId',
      cwd: updated.cwd,
      startedAt: now,
      modelId: nextConfig.currentModelId,
      modeId: nextConfig.currentModeId,
      handoffFromEngineId: prevEngine,
    );
    return EngineSwitchResult(thread: updated, segment: segment, config: nextConfig);
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    _requireConnected();
    final thread = _threads[threadId];
    if (thread == null) {
      throw KiteonClientException('Demo thread not found', code: 'THREAD_NOT_FOUND');
    }
    final all = _journals[threadId] ?? const [];
    final needsReset = syncEpoch != null && syncEpoch.isNotEmpty && syncEpoch != 'demo' && afterSeq > 0;
    final effectiveAfter = needsReset ? 0 : afterSeq;
    final missed = all.where((e) => e.seq > effectiveAfter).toList(growable: false);
    final batch = SyncBatch(
      threadId: threadId,
      thread: thread,
      segments: const [],
      events: missed,
      latestSeq: all.isEmpty ? 0 : all.last.seq,
      pendingPermissions: List.unmodifiable(_pendingPermissions[threadId] ?? const []),
      config: _configs[threadId] ?? const SessionConfigSnapshot(),
      syncEpoch: 'demo',
      fullReset: needsReset,
    );
    if (!_syncCtrl.isClosed) _syncCtrl.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    _requireConnected();
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    _requireConnected();
    final thread = _threads[threadId];
    if (thread == null) throw KiteonClientException('Thread not found', code: 'THREAD_NOT_FOUND');

    final summaries = attachments
        .map(
          (a) => {
            'mimeType': a.mimeType,
            'sizeBytes': a.estimatedSizeBytes,
            if (a.fileName != null && a.fileName!.isNotEmpty) 'fileName': a.fileName,
          },
        )
        .toList(growable: false);
    _append(
      threadId,
      'user_message',
      {
        'text': text,
        if (summaries.isNotEmpty) 'attachments': summaries,
      },
      status: 'running',
    );
    _append(threadId, 'thought_chunk', {'text': 'Analyzing request in ${thread.cwd} with ${thread.activeEngineId}…'}, status: 'running');
    final handoffContext = _pendingHandoffNotes.remove(threadId);
    final handoffPrefix = handoffContext != null ? '[$handoffContext]\n\n' : '';
    final attNote = attachments.isEmpty
        ? ''
        : '\n\nReceived **${attachments.length}** image attachment(s): ${attachments.map((a) => '`${a.fileName ?? a.mimeType}`').join(', ')}.';
    final reply = text.trim().isEmpty
        ? '$handoffPrefix[${thread.activeEngineId}] Demo reply: received your annotated image.$attNote'
        : '$handoffPrefix[${thread.activeEngineId}] Demo reply for: "$text"$attNote\n\nEverything stays local in Demo mode.';
    _append(
      threadId,
      'message_chunk',
      {'text': reply},
      status: 'running',
    );
    final prevCfg = _configs[threadId];
    if (prevCfg != null && prevCfg.contextSize != null) {
      final nextUsed = (prevCfg.contextUsed ?? 0) + 1200 + (text.length * 2);
      _configs[threadId] = SessionConfigSnapshot(
        currentModeId: prevCfg.currentModeId,
        currentModelId: prevCfg.currentModelId,
        configOptions: prevCfg.configOptions,
        availableCommands: prevCfg.availableCommands,
        contextUsed: nextUsed,
        contextSize: prevCfg.contextSize,
      );
      _append(threadId, 'usage_update', {'used': nextUsed, 'size': prevCfg.contextSize}, status: 'running');
    }
    _pendingPermissions[threadId]?.clear();
    _append(threadId, 'turn_completed', {'stopReason': 'end_turn'}, status: 'idle');
  }

  @override
  Future<void> replyPermission({
    required String threadId,
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
  }) async {
    _requireConnected();
    final perms = _pendingPermissions[threadId];
    PendingPermission? matchedPerm;
    if (perms != null) {
      for (final p in perms) {
        if (p.requestId == requestId) {
          matchedPerm = p;
          break;
        }
      }
      perms.removeWhere((p) => p.requestId == requestId);
    }
    _append(
      threadId,
      'permission_resolved',
      {'requestId': requestId, 'outcome': outcome, if (optionId != null) 'optionId': optionId},
      status: 'running',
    );
    final approved = outcome == 'selected' && (optionId?.startsWith('allow') ?? true);
    if (matchedPerm?.isPlan == true) {
      _append(
        threadId,
        'message_chunk',
        {
          'text': approved
              ? 'Plan approved. Ready to proceed with the multi-pane rollout phases.'
              : 'Noted — waiting for your requested plan revisions before implementing.',
        },
        status: 'running',
      );
      _pendingPermissions[threadId]?.clear();
      _append(threadId, 'turn_completed', {'stopReason': 'end_turn'}, status: 'idle');
      return;
    }
    if (approved) {
      _append(
        threadId,
        'tool_call',
        const {
          'toolCallId': 'tc_demo_pkce_edit',
          'title': 'Edit src/auth/pkce.ts',
          'status': 'completed',
          'locations': ['/workspace/api-gateway/src/auth/pkce.ts'],
          'diffs': [
            {
              'path': 'src/auth/pkce.ts',
              'oldText': 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  return uri.startsWith(allowed);\n}',
              'newText': 'export function isAllowedRedirect(uri: string, allowed: string): boolean {\n  const a = new URL(uri);\n  const b = new URL(allowed);\n  return a.origin === b.origin && a.pathname === b.pathname;\n}',
            },
          ],
        },
        status: 'running',
      );
    }
    _append(
      threadId,
      'message_chunk',
      {
        'text': approved
            ? 'Applied `src/auth/pkce.ts` origin validation fix and verified regression tests pass.'
            : 'Skipped editing `src/auth/pkce.ts` per your decision.',
      },
      status: 'running',
    );
    _pendingPermissions[threadId]?.clear();
    _append(threadId, 'turn_completed', {'stopReason': 'end_turn'}, status: 'idle');
  }

  @override
  Future<bool> cancelTurn(String threadId) async {
    _requireConnected();
    _pendingPermissions[threadId]?.clear();
    _append(threadId, 'turn_completed', {'stopReason': 'cancelled'}, status: 'idle');
    return true;
  }

  @override
  Future<SessionConfigSnapshot> setMode(String threadId, String modeId) async {
    _requireConnected();
    final prev = _configs[threadId] ?? const SessionConfigSnapshot();
    final updatedOptions = prev.configOptions
        .map(
          (o) => (o.category == 'mode' || o.id == 'mode')
              ? ConfigOption(
                  id: o.id,
                  name: o.name,
                  category: o.category,
                  currentValue: modeId,
                  options: o.options,
                )
              : o,
        )
        .toList(growable: false);
    final next = SessionConfigSnapshot(
      currentModeId: modeId,
      currentModelId: prev.currentModelId,
      configOptions: updatedOptions,
      availableCommands: prev.availableCommands,
      contextUsed: prev.contextUsed,
      contextSize: prev.contextSize,
    );
    _configs[threadId] = next;
    _append(threadId, 'config_update', next.toJson());
    return next;
  }

  @override
  Future<SessionConfigSnapshot> setConfigOption(String threadId, String configId, String value) async {
    _requireConnected();
    final prev = _configs[threadId] ?? const SessionConfigSnapshot();
    final updatedOptions = prev.configOptions
        .map(
          (o) => o.id == configId
              ? ConfigOption(
                  id: o.id,
                  name: o.name,
                  category: o.category,
                  currentValue: value,
                  options: o.options,
                )
              : o,
        )
        .toList(growable: false);
    final matched = updatedOptions.where((o) => o.id == configId).firstOrNull;
    final isModel = configId == 'model' || matched?.category == 'model';
    final isMode = configId == 'mode' || matched?.category == 'mode';
    final next = SessionConfigSnapshot(
      currentModeId: isMode ? value : prev.currentModeId,
      currentModelId: isModel ? value : prev.currentModelId,
      configOptions: updatedOptions,
      availableCommands: prev.availableCommands,
      contextUsed: prev.contextUsed,
      contextSize: prev.contextSize,
    );
    _configs[threadId] = next;
    if (isModel) {
      final engId = _threads[threadId]?.activeEngineId;
      if (engId != null) {
        _lastModelByEngine[engId] = value;
        _emitEngineCatalog();
      }
    }
    _append(threadId, 'config_update', next.toJson());
    return next;
  }

  @override
  Future<ThreadSummary> renameThread({
    required String threadId,
    required String title,
  }) async {
    _requireConnected();
    final existing = _threads[threadId];
    if (existing == null) {
      throw KiteonClientException('Thread not found: $threadId', code: 'THREAD_NOT_FOUND');
    }
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed.length > 160 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
      throw KiteonClientException('Invalid thread title', code: 'INVALID_TITLE');
    }
    final renamed = existing.copyWith(
      title: trimmed,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _threads[threadId] = renamed;
    _append(threadId, 'session_info', {'title': trimmed});
    return _threads[threadId]!;
  }

  @override
  Future<void> deleteThread(String threadId) async {
    _requireConnected();
    if (_threads.remove(threadId) == null) {
      throw KiteonClientException('Thread not found: $threadId', code: 'THREAD_NOT_FOUND');
    }
    _journals.remove(threadId);
    _pendingPermissions.remove(threadId);
    _configs.remove(threadId);
    _pendingHandoffNotes.remove(threadId);
    if (!_threadDeletedCtrl.isClosed) {
      _threadDeletedCtrl.add(threadId);
    }
  }

  void _append(
    String threadId,
    String kind,
    Map<String, Object?> payload, {
    String? status,
  }) {
    final thread = _threads[threadId];
    if (thread == null) return;
    final list = _journals.putIfAbsent(threadId, () => <EventRecord>[]);
    final seq = list.isEmpty ? 1 : list.last.seq + 1;
    final now = DateTime.now().millisecondsSinceEpoch;
    final ev = EventRecord(
      seq: seq,
      ts: now,
      threadId: threadId,
      segmentId: thread.activeSegmentId,
      kind: kind,
      payload: payload,
    );
    list.add(ev);
    final updated = thread.copyWith(
      status: status ?? thread.status,
      latestSeq: seq,
      updatedAt: now,
    );
    _threads[threadId] = updated;
    if (!_eventsCtrl.isClosed) _eventsCtrl.add(ev);
    if (!_threadUpdatedCtrl.isClosed) _threadUpdatedCtrl.add(updated);
  }

  @override
  Future<UsageReportSnapshot> getUsage({bool forceRefresh = false}) async {
    _requireConnected();
    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final activeCount = _threads.values
        .where((t) => t.status == 'running' || t.status == 'waiting_permission')
        .length;
    final byEngine = <String, int>{};
    for (final t in _threads.values) {
      byEngine[t.activeEngineId] = (byEngine[t.activeEngineId] ?? 0) + 1;
    }
    return UsageReportSnapshot(
      fetchedAt: nowMs,
      source: 'demo',
      providers: [
        UsageProviderReport(
          id: 'demo_claude',
          providerId: 'claude',
          displayName: 'Claude Code (Demo)',
          planLabel: 'Pro',
          status: 'available',
          fetchedAt: nowMs,
          windows: [
            UsageWindowMetric(
              id: '5h',
              label: '5h Window',
              usedPercent: 32.0,
              remainingPercent: 68.0,
              durationSeconds: 5 * 3600,
              resetsAt: now.add(const Duration(hours: 2, minutes: 15)).toUtc().toIso8601String(),
              tone: 'ok',
            ),
            UsageWindowMetric(
              id: '7d',
              label: 'Weekly',
              usedPercent: 48.5,
              remainingPercent: 51.5,
              durationSeconds: 7 * 86400,
              resetsAt: now.add(const Duration(days: 3, hours: 6)).toUtc().toIso8601String(),
              tone: 'default',
            ),
          ],
        ),
        UsageProviderReport(
          id: 'demo_codex',
          providerId: 'openai',
          displayName: 'Codex (Demo)',
          planLabel: 'Plus',
          status: 'available',
          fetchedAt: nowMs,
          windows: [
            UsageWindowMetric(
              id: '5h',
              label: '5h Window',
              usedPercent: 18.0,
              remainingPercent: 82.0,
              durationSeconds: 5 * 3600,
              resetsAt: now.add(const Duration(hours: 4)).toUtc().toIso8601String(),
              tone: 'ok',
            ),
            UsageWindowMetric(
              id: '7d',
              label: 'Weekly',
              usedPercent: 76.0,
              remainingPercent: 24.0,
              durationSeconds: 7 * 86400,
              resetsAt: now.add(const Duration(days: 1, hours: 10)).toUtc().toIso8601String(),
              tone: 'warning',
            ),
          ],
        ),
      ],
      localSummary: UsageLocalSummary(
        activeThreads: activeCount,
        totalThreads: _threads.length,
        byEngine: byEngine,
      ),
    );
  }

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() async {
    _requireConnected();
    return _demoCapabilities ??
        const BackendCapabilitiesSnapshot(
          schemaVersion: 1,
          backendId: 'demo',
          displayName: 'Kiteon Offline Demo',
          continuityMode: BackendContinuityMode.headlessLocal,
          protocolSummary: 'Offline synthetic fixture (ACP + Workspaces)',
          deleteSemantics: ThreadDeleteSemantics.delete,
          capabilities: BackendCapabilitiesMap(
            compliantAccess: CapabilityItemStatus(
                level: CapabilitySupportLevel.emulated,
                reason:
                    'Runs locally inside the app with synthetic sample data.'),
            sessionCrud:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            turnStreaming:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            losslessSync:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            liveDesktopContinuity: CapabilityItemStatus(
                level: CapabilitySupportLevel.unsupported,
                reason: 'Offline demo has no connected desktop host.'),
            processTransparency:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            structuredDiff:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            permissionApproval:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
            runtimeControls:
                CapabilityItemStatus(level: CapabilitySupportLevel.native),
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
            providerUsage: CapabilityItemStatus(
                level: CapabilitySupportLevel.emulated,
                reason: 'Displays synthetic demo quota windows.'),
          ),
        );
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    if (!_stateCtrl.isClosed) {
      _stateCtrl.add(KiteonConnectionState.disconnected);
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _connected = false;
    await _eventsCtrl.close();
    await _syncCtrl.close();
    await _threadUpdatedCtrl.close();
    await _threadDeletedCtrl.close();
    await _enginesUpdatedCtrl.close();
    await _workspacesUpdatedCtrl.close();
    await _stateCtrl.close();
    await super.dispose();
  }
}
