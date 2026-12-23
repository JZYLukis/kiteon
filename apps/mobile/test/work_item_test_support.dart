import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';

Future<KiteonClientOptions> makeFakeClientOptions() async {
  final identity = await generateIdentityKeyPair();
  return KiteonClientOptions(
    url: 'ws://127.0.0.1:9999/ws',
    clientId: 'client_test_1',
    clientIdentity: identity,
    pinnedDaemonIdentityPub: 'pub_test_1',
  );
}

BackendCapabilitiesSnapshot makeWorkItemCaps({
  required bool workItems,
  bool workItemAttachments = true,
}) {
  const native = CapabilityItemStatus(level: CapabilitySupportLevel.native);
  return BackendCapabilitiesSnapshot(
    schemaVersion: 1,
    backendId: workItems ? 'orca' : 'acp',
    displayName: workItems ? 'Orca Bridge' : 'ACP Agent',
    continuityMode: BackendContinuityMode.liveDesktop,
    protocolSummary: 'Test protocol',
    deleteSemantics: ThreadDeleteSemantics.archive,
    capabilities: const BackendCapabilitiesMap(
      compliantAccess: native,
      sessionCrud: native,
      turnStreaming: native,
      losslessSync: native,
      liveDesktopContinuity: native,
      processTransparency: native,
      structuredDiff: native,
      permissionApproval: native,
      runtimeControls: native,
      imageAttachments: native,
      historyPagination: native,
      commandsAndContext: native,
      workspaceHierarchy: native,
      crossEngineHandoff: native,
      providerUsage: native,
    ),
    extensions: BackendCapabilityExtensions(
      workItems: workItems,
      workItemAttachments: workItems && workItemAttachments,
    ),
  );
}

WorkItemDecisionPrompt makeSinglePrompt({
  String promptId = 'e413',
  String question = 'Proceed with Wave 1?',
}) =>
    WorkItemDecisionPrompt(
      promptId: promptId,
      createdAt: 1766000000000,
      questions: [
        WorkItemDecisionQuestion(
          prompt: question,
          options: const [
            WorkItemDecisionOption(
              label: 'Ship Wave 1',
              detail: 'Core items and decision UI',
              recommended: true,
            ),
            WorkItemDecisionOption(label: 'Wait for review'),
          ],
        ),
      ],
    );

WorkItemDecisionPrompt makeMultiPrompt({String promptId = 'e500'}) =>
    WorkItemDecisionPrompt(
      promptId: promptId,
      createdAt: 1766000000000,
      questions: const [
        WorkItemDecisionQuestion(
          prompt: 'Target scope',
          options: [
            WorkItemDecisionOption(label: 'Mobile only'),
            WorkItemDecisionOption(label: 'Full stack'),
          ],
        ),
        WorkItemDecisionQuestion(
          prompt: 'Rollout',
          options: [
            WorkItemDecisionOption(label: 'Canary'),
            WorkItemDecisionOption(label: 'All users'),
          ],
        ),
      ],
    );

WorkItemDetail makeItemDetail({
  String itemId = 'itm_28',
  int number = 28,
  String workspaceId = 'ws_bot',
  String title = 'Phase 3 acceptance check',
  WorkItemStatus status = WorkItemStatus.needsAttention,
  WorkItemDecisionPrompt? activePrompt,
  List<WorkItemEvent>? events,
  List<WorkItemLink> links = const [],
  String? doneMeans = 'All tests pass.',
  String? earlierCursor,
}) {
  const now = 1766000000000;
  return WorkItemDetail(
    summary: WorkItemSummary(
      itemId: itemId,
      number: number,
      ownerId: 'bot_1',
      ownerName: 'Bot',
      workspaceId: workspaceId,
      title: title,
      status: status,
      needsAttention: status == WorkItemStatus.needsAttention,
      attentionPreview: activePrompt != null ? 'Please confirm scope.' : null,
      version: 1,
      lastActivityAt: now,
      createdAt: now - 10000,
      updatedAt: now,
    ),
    description: 'Review the generated audit report and approve next steps.',
    doneMeans: doneMeans,
    links: links,
    activePrompt: activePrompt,
    earlierCursor: earlierCursor,
    events: events ??
        [
          const WorkItemEvent(
            eventId: 'e1',
            kind: 'commented',
            actor: WorkItemActor(kind: 'agent', name: 'Bot'),
            at: now - 5000,
            text: 'Report attached below.',
            attachments: [
              WorkItemAttachmentRef(
                ref: 'att/phase3-audit.md',
                name: 'phase3-audit.md',
                kind: 'text',
                mimeType: 'text/markdown',
                bytes: 120,
              ),
            ],
          ),
        ],
    capabilities: const WorkItemCapabilities(
      canReplyToPrompt: true,
      supportsRequestId: true,
      supportsPlainComment: true,
      supportsSkippedQuestions: true,
      supportsWaitingStatus: true,
      supportsReadAttachments: true,
    ),
  );
}

class WorkItemFakeClient extends DemoKiteonClient
    implements WorkItemClientDelegate {
  WorkItemFakeClient(
    super.options, {
    required this.workItemsEnabled,
    this.botMessageText = 'Please review [Phase 3 验收](item:28) when ready.',
    WorkItemDetail? initialDetail,
  }) : detail = initialDetail ?? makeItemDetail(activePrompt: makeSinglePrompt());

  final bool workItemsEnabled;
  final String botMessageText;
  WorkItemDetail detail;
  bool throwConflictOnNextReply = false;
  WorkItemDetail? conflictReloadDetail;

  final StreamController<WorkItemsUpdatedEvent> workItemsCtrl =
      StreamController<WorkItemsUpdatedEvent>.broadcast();
  final List<String> getWorkItemRefs = [];
  final List<Map<String, Object?>> replies = [];
  final List<String> readAttachmentRefs = [];

  static const WorkspaceDescriptor botWorkspace = WorkspaceDescriptor(
    workspaceId: 'ws_bot',
    title: 'Alpha Bot',
    cwd: '/repo/bot',
    kind: 'directory',
    category: 'assistant',
  );

  static const WorkspaceDescriptor idleBotWorkspace = WorkspaceDescriptor(
    workspaceId: 'ws_idle',
    title: 'Beta Bot',
    cwd: '/repo/beta',
    kind: 'directory',
    category: 'assistant',
  );

  static const ThreadSummary botThread = ThreadSummary(
    threadId: 'th_bot',
    title: 'Home Chat',
    cwd: '/repo/bot',
    activeSegmentId: 'seg_bot_1',
    status: 'idle',
    activeEngineId: 'orca',
    latestSeq: 2,
    createdAt: 1766000000000,
    updatedAt: 1766000000000,
    workspaceId: 'ws_bot',
    workspaceTitle: 'Alpha Bot',
    isHomeThread: true,
    workspaceCategory: 'assistant',
  );

  @override
  Stream<WorkItemsUpdatedEvent> get workItemsUpdates => workItemsCtrl.stream;

  @override
  Future<BackendCapabilitiesSnapshot> getCapabilities() async =>
      makeWorkItemCaps(workItems: workItemsEnabled);

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(
        supported: true,
        projects: [],
        workspaces: [idleBotWorkspace, botWorkspace],
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => const [botThread];

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    return SyncBatch(
      threadId: threadId,
      thread: botThread,
      segments: const [
        EngineSegment(
          segmentId: 'seg_bot_1',
          engineId: 'orca',
          engineSessionId: 'sess_bot_1',
          cwd: '/repo/bot',
          startedAt: 1766000000000,
        ),
      ],
      events: [
        const EventRecord(
          seq: 1,
          ts: 1766000000000,
          threadId: 'th_bot',
          segmentId: 'seg_bot_1',
          kind: 'user_message',
          payload: {'text': 'Status?'},
        ),
        EventRecord(
          seq: 2,
          ts: 1766000001000,
          threadId: 'th_bot',
          segmentId: 'seg_bot_1',
          kind: 'message_chunk',
          payload: {'text': botMessageText},
        ),
      ],
      latestSeq: 2,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
      syncEpoch: syncEpoch,
    );
  }

  @override
  Future<WorkItemsListResult> listWorkItems({
    String? workspaceId,
    String? threadId,
    String? ownerId,
    bool needsAttentionOnly = false,
    String? closedCursor,
    bool closedOnly = false,
  }) async {
    if (!workItemsEnabled) {
      return const WorkItemsListResult(supported: false);
    }
    return WorkItemsListResult(
      supported: true,
      items: [detail.summary],
    );
  }

  @override
  Future<WorkItemDetail> getWorkItem({
    required String itemRef,
    String? workspaceId,
    String? threadId,
    String? ownerId,
    String? beforeCursor,
  }) async {
    getWorkItemRefs.add(itemRef);
    return detail;
  }

  @override
  Future<WorkItemReplyResult> replyWorkItem({
    required String itemId,
    required String text,
    String? workspaceId,
    String? threadId,
    String? promptId,
    List<int>? skippedIndices,
    bool plainComment = false,
    String? clientRequestId,
  }) async {
    replies.add({
      'itemId': itemId,
      'text': text,
      'promptId': promptId,
      'skippedIndices': skippedIndices,
      'plainComment': plainComment,
      'clientRequestId': clientRequestId,
    });
    if (throwConflictOnNextReply) {
      throwConflictOnNextReply = false;
      if (conflictReloadDetail != null) detail = conflictReloadDetail!;
      throw KiteonClientException(
        'Prompt changed by agent',
        code: kWorkItemChangedErrorCode,
      );
    }
    detail = makeItemDetail(
      itemId: detail.summary.itemId,
      number: detail.summary.number,
      title: detail.summary.title,
      status: plainComment ? detail.summary.status : WorkItemStatus.inProgress,
      activePrompt: plainComment ? detail.activePrompt : null,
      events: [
        ...detail.events,
        WorkItemEvent(
          eventId: 'e_reply_${replies.length}',
          kind: 'commented',
          actor: const WorkItemActor(kind: 'owner', name: 'You'),
          at: 1766000010000,
          text: text,
          answeredPromptId: promptId,
        ),
      ],
    );
    return WorkItemReplyResult(
      itemId: itemId,
      eventId: 'e_reply_${replies.length}',
      detail: detail,
    );
  }

  @override
  Future<WorkItemAttachmentContent> readWorkItemAttachment({
    required String itemId,
    required String attachmentRef,
    required String kind,
    String? workspaceId,
    String? threadId,
    int? offset,
    int? length,
  }) async {
    readAttachmentRefs.add(attachmentRef);
    return WorkItemAttachmentContent(
      ref: attachmentRef,
      kind: 'text',
      mimeType: 'text/markdown',
      text: '# Audit Report\n\nAll **checks** passed.',
      offset: 0,
      hasMore: false,
    );
  }

  @override
  Future<String?> markWorkItemsOpened({
    String? workspaceId,
    String? ownerId,
    String? seenEventId,
  }) async =>
      'e1';

  void emitAttention(Map<String, int> byWorkspace) {
    final total = byWorkspace.values.fold<int>(0, (a, b) => a + b);
    workItemsCtrl.add(WorkItemsUpdatedEvent(
      attention: WorkItemsAttentionSnapshot(
        byWorkspace: byWorkspace,
        totalNeedsAttention: total,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
      changedWorkspaceIds: byWorkspace.keys.toList(),
    ));
  }

  @override
  Future<void> dispose() async {
    await workItemsCtrl.close();
    await super.dispose();
  }
}

Future<SessionController> connectFakeController(
  WorkItemFakeClient client, {
  bool selectThread = true,
}) async {
  final store = HostStore(InMemoryKeyValueStore());
  final host = HostProfile(
    daemonId: 'd_wi_1',
    daemonName: 'Test Host',
    url: 'ws://127.0.0.1:9999/ws',
    daemonIdentityPub: 'pub_test_1',
    addedAt: 1766000000000,
  );
  await store.saveHost(host);
  final ctrl = SessionController(
    hostStore: store,
    clientFactory: (_) => client,
  );
  await ctrl.initialize(autoConnect: false);
  await ctrl.connectSavedHost(host);
  if (selectThread) {
    await ctrl.selectThread(WorkItemFakeClient.botThread.threadId);
  }
  return ctrl;
}

bool tapMarkdownLink(WidgetTester tester, String label) {
  bool visit(InlineSpan span) {
    if (span is TextSpan) {
      if ((span.text ?? '').contains(label) &&
          span.recognizer is TapGestureRecognizer) {
        (span.recognizer! as TapGestureRecognizer).onTap?.call();
        return true;
      }
      final children = span.children;
      if (children != null) {
        for (final child in children) {
          if (visit(child)) return true;
        }
      }
    }
    return false;
  }

  for (final w in tester.allWidgets) {
    if (w is RichText && visit(w.text)) return true;
    if (w is SelectableText && w.textSpan != null && visit(w.textSpan!)) {
      return true;
    }
  }
  return false;
}
