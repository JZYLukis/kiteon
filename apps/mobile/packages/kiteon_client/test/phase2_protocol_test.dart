import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

BackendCapabilitiesMap _allNativeCaps() => const BackendCapabilitiesMap(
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
          CapabilityItemStatus(level: CapabilitySupportLevel.unsupported),
      providerUsage: CapabilityItemStatus(level: CapabilitySupportLevel.partial),
    );

void main() {
  group('Phase 2A kiteon_client protocol parity', () {
    test('BackendCapabilityExtensions round-trips and ignores unknown keys', () {
      final parsed = BackendCapabilityExtensions.tryFromJson({
        'workspaceDiff': true,
        'resolvedByDevice': true,
        'futureFlag': true,
      });
      expect(parsed, isNotNull);
      expect(parsed!.workspaceDiff, isTrue);
      expect(parsed.resolvedByDevice, isTrue);
      expect(parsed.serverQueue, isFalse);
      expect(parsed.toJson(), {'workspaceDiff': true, 'resolvedByDevice': true});

      expect(
        BackendCapabilityExtensions.tryFromJson({'futureOnly': true}),
        isNull,
      );

      final snap = BackendCapabilitiesSnapshot(
        schemaVersion: 1,
        backendId: 'orca',
        displayName: 'Orca',
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Orca protocol',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: _allNativeCaps(),
        extensions: parsed,
      );
      final roundTrip = BackendCapabilitiesSnapshot.fromJson(snap.toJson());
      expect(roundTrip.extensions, equals(parsed));
    });

    test('WorkspaceDescriptor & ThreadSummary optional Phase 2A fields + URL guard',
        () {
      final ws = WorkspaceDescriptor.fromJson({
        'workspaceId': 'wt_child',
        'title': 'Feature Branch',
        'cwd': '/repo',
        'kind': 'worktree',
        'category': 'project',
        'parentWorkspaceId': 'wt_root',
        'dirtyCount': 4,
        'unread': true,
        'reviewBadge': {
          'kind': 'pr',
          'number': 99,
          'state': 'open',
          'checks': 'passing',
          'url': 'https://github.com/org/repo/pull/99',
        },
      });
      expect(ws.parentWorkspaceId, 'wt_root');
      expect(ws.dirtyCount, 4);
      expect(ws.unread, isTrue);
      expect(ws.reviewBadge?.number, 99);
      expect(ws.reviewBadge?.url, 'https://github.com/org/repo/pull/99');

      final unsafeBadge = WorkspaceReviewBadge.tryFromJson({
        'kind': 'pr',
        'number': 1,
        'state': 'open',
        'url': 'javascript:alert(1)',
      });
      expect(unsafeBadge?.url, isNull);

      final botWs = WorkspaceDescriptor.fromJson({
        'workspaceId': 'bot_1',
        'title': 'Helper Bot',
        'cwd': '/bot',
        'kind': 'directory',
        'category': 'assistant',
      });
      expect(botWs.isAssistant, isTrue);
      expect(botWs.toJson()['category'], 'assistant');

      final thread = ThreadSummary.fromJson({
        'threadId': 's_home',
        'title': 'Home Chat',
        'cwd': '/bot',
        'activeSegmentId': 'seg_1',
        'activeEngineId': 'codex',
        'status': 'idle',
        'latestSeq': 0,
        'createdAt': 1,
        'updatedAt': 2,
        'isHomeThread': true,
        'workspaceCategory': 'assistant',
      });
      expect(thread.isHomeThread, isTrue);
      expect(thread.isAssistantThread, isTrue);
      expect(thread.toJson()['isHomeThread'], isTrue);
      expect(thread.toJson()['workspaceCategory'], 'assistant');
    });

    test('WorkspaceChangesSnapshot & WorkspaceFileDiffResult 3 branches', () {
      final snap = WorkspaceChangesSnapshot.fromJson({
        'supported': true,
        'workspaceId': 'wt_1',
        'branch': 'main',
        'truncated': true,
        'totalCount': 600,
        'entries': [
          {
            'path': 'src/a.ts',
            'status': 'modified',
            'area': 'staged',
            'additions': 5,
            'deletions': 2,
          },
        ],
      });
      expect(snap.supported, isTrue);
      expect(snap.truncated, isTrue);
      expect(snap.entries.single.area, 'staged');
      expect(snap.toJson()['totalCount'], 600);

      final textRes = WorkspaceFileDiffResult.fromJson({
        'kind': 'text',
        'truncated': true,
        'byteLength': 1234,
        'diff': {'path': 'src/a.ts', 'oldText': 'a', 'newText': 'b'},
      });
      expect(textRes.isText, isTrue);
      expect(textRes.truncated, isTrue);
      expect(textRes.diff?.newText, 'b');

      final binRes = WorkspaceFileDiffResult.fromJson({
        'kind': 'binary',
        'path': 'logo.png',
        'mimeType': 'image/png',
        'isImage': true,
        'deleted': false,
      });
      expect(binRes.isBinary, isTrue);
      expect(binRes.isImage, isTrue);

      final largeRes = WorkspaceFileDiffResult.fromJson({
        'kind': 'too_large',
        'path': 'dump.txt',
        'byteLength': 12000000,
        'maxBytes': 10485760,
      });
      expect(largeRes.isTooLarge, isTrue);
      expect(largeRes.maxBytes, 10485760);
    });

    test('ThreadTimelineState appends interactionReceipt only with metadata', () {
      final state = ThreadTimelineState(threadId: 'thr_1');
      // Legacy backend without receipt metadata: silently removes pending perm.
      state.applyEvent(const EventRecord(
        seq: 1,
        ts: 100,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_request',
        payload: {
          'requestId': 'req_legacy',
          'threadId': 'thr_1',
          'segmentId': 'seg_1',
          'title': 'Run cmd',
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          ],
          'createdAt': 100,
        },
      ));
      state.applyEvent(const EventRecord(
        seq: 2,
        ts: 110,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_resolved',
        payload: {'requestId': 'req_legacy', 'outcome': 'selected'},
      ));
      expect(state.pendingPermissions, isEmpty);
      expect(
        state.entries.where((e) => e.kind == TimelineEntryKind.interactionReceipt),
        isEmpty,
      );

      // Rich receipt metadata: appends interactionReceipt entry.
      state.applyEvent(const EventRecord(
        seq: 3,
        ts: 120,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_request',
        payload: {
          'requestId': 'req_plan',
          'threadId': 'thr_1',
          'segmentId': 'seg_1',
          'title': 'Architecture plan',
          'interactionType': 'plan',
          'options': [
            {'optionId': 'approve', 'name': 'Approve', 'kind': 'allow_once'},
          ],
          'createdAt': 120,
        },
      ));
      state.applyEvent(const EventRecord(
        seq: 4,
        ts: 130,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_resolved',
        payload: {
          'requestId': 'req_plan',
          'outcome': 'selected',
          'resolutionState': 'resolved',
          'resolvedByDevice': {'kind': 'desktop', 'name': 'Workstation'},
          'summaryLabel': 'Approved plan',
          'interactionType': 'plan',
        },
      ));
      final receipts = state.entries
          .where((e) => e.kind == TimelineEntryKind.interactionReceipt)
          .toList();
      expect(receipts, hasLength(1));
      expect(receipts.single.receiptDevice?.kind, 'desktop');
      expect(receipts.single.receiptDevice?.name, 'Workstation');
      expect(receipts.single.receiptInteractionType, 'plan');
      expect(receipts.single.text, 'Approved plan');
      expect(receipts.single.title, 'Architecture plan');

      final jsonRoundTrip = TimelineEntry.tryFromJson(receipts.single.toJson());
      expect(jsonRoundTrip?.kind, TimelineEntryKind.interactionReceipt);
      expect(jsonRoundTrip?.receiptDevice?.name, 'Workstation');
    });

    test('P2-1 & P2-12: enum normalization, equality/hashCode, strict URL & malformed diff handling', () {
      final normalized = WorkspaceChangeEntry.tryFromJson({
        'path': 'src/a.dart',
        'status': 'weird_status',
        'area': 'weird_area',
        'additions': 2,
      });
      expect(normalized?.status, 'modified');
      expect(normalized?.area, 'unstaged');
      expect(
        normalized,
        equals(const WorkspaceChangeEntry(
          path: 'src/a.dart',
          status: 'modified',
          area: 'unstaged',
          additions: 2,
        )),
      );
      expect(
        normalized.hashCode,
        equals(const WorkspaceChangeEntry(
          path: 'src/a.dart',
          status: 'modified',
          area: 'unstaged',
          additions: 2,
        ).hashCode),
      );

      final s1 = WorkspaceChangesSnapshot.fromJson({'supported': true, 'entries': [normalized!.toJson()]});
      final s2 = WorkspaceChangesSnapshot.fromJson({'supported': true, 'entries': [normalized.toJson()]});
      expect(s1, equals(s2));
      expect(s1.hashCode, equals(s2.hashCode));

      final d1 = WorkspaceFileDiffResult.fromJson({'kind': 'binary', 'path': 'a.bin', 'isImage': false});
      final d2 = WorkspaceFileDiffResult.fromJson({'kind': 'binary', 'path': 'a.bin', 'isImage': false});
      expect(d1, equals(d2));
      expect(d1.hashCode, equals(d2.hashCode));

      expect(sanitizeWorkspaceReviewUrl('https:github.com/org/repo/pull/1'), isNull);
      expect(sanitizeWorkspaceReviewUrl('https://github.com/\x00bad'), isNull);
      expect(sanitizeWorkspaceReviewUrl('https://example.com/${'a' * 2100}'), isNull);
      expect(BackendCapabilityExtensions.tryFromJson({'workspaceDiff': 'yes', 'future': 123}), isNull);
      expect(() => WorkspaceFileDiffResult.fromJson({'kind': 'unknown'}), throwsFormatException);
      expect(() => WorkspaceFileDiffResult.fromJson({'kind': 'text'}), throwsFormatException);

      final conn = ConnectorCapabilitySummary(
        connectorId: 'orca',
        displayName: 'Orca',
        status: ConnectorHealthStatus.online,
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Orca',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: _allNativeCaps(),
        extensions: const BackendCapabilityExtensions(workspaceDiff: true),
      );
      final connRt = ConnectorCapabilitySummary.fromJson(conn.toJson());
      expect(connRt.extensions?.workspaceDiff, isTrue);
    });

    test('LIVE-P0-01 defensive: skips malformed SlashCommandInfo and ConfigOptionValue entries inside SessionConfigSnapshot', () {
      final snap = SessionConfigSnapshot.fromJson({
        'currentModeId': 'default',
        'configOptions': [
          {
            'id': 'model',
            'name': 'Model',
            'currentValue': 'm1',
            'options': [
              <String, Object?>{},
              {'value': 'm1', 'name': 'Model 1'},
              {'value': 123, 'name': 'Bad Value'},
            ],
          },
          <String, Object?>{},
        ],
        'availableCommands': [
          <String, Object?>{},
          {'name': 'clear'},
          {'description': 'missing name'},
          {'name': 'compact', 'description': 'Compact thread'},
        ],
      });
      expect(snap.configOptions.length, 1);
      expect(snap.configOptions.single.options.map((o) => o.value).toList(), ['m1']);
      expect(snap.availableCommands.map((c) => c.name).toList(), ['clear', 'compact']);
      expect(snap.availableCommands.last.description, 'Compact thread');
    });
  });
}
