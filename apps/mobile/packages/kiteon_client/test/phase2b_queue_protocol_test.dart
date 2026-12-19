import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

void main() {
  group('Phase 2B queue & async question protocol models', () {
    test('round-trips ServerQueueSnapshot and AsyncQuestionNotice', () {
      const item = ServerQueuedMessageItem(
        messageId: 'm1',
        position: 0,
        text: 'Follow up',
        attachmentCount: 2,
        state: 'returned',
        steers: true,
        paused: true,
        returnedReason: 'Rate limited',
        sendActionHint: 'steer',
        editable: true,
      );
      const snap = ServerQueueSnapshot(
        items: [item],
        pausedReason: 'failed',
        nextMessageId: 'm1',
        steeringMode: 'inject',
      );
      final parsedSnap = ServerQueueSnapshot.tryFromJson(snap.toJson());
      expect(parsedSnap, equals(snap));

      const notice = AsyncQuestionNotice(
        itemId: 'aq_1',
        text: 'Continue with tests?',
        createdAt: 12345,
      );
      final parsedNotice = AsyncQuestionNotice.tryFromJson(notice.toJson());
      expect(parsedNotice, equals(notice));
      expect(parsedNotice?.nonBlocking, isTrue);
    });

    test('caps queue items at 64 and sanitizes unknown pause reasons', () {
      final rawItems = List.generate(
        80,
        (i) => {
          'messageId': 'm$i',
          'position': i,
          'text': 'msg $i',
          'state': 'waiting',
        },
      );
      final snap = ServerQueueSnapshot.tryFromJson({
        'items': rawItems,
        'pausedReason': 'unexpected_reason',
        'nextMessageId': 'm0',
      });
      expect(snap?.items.length, 64);
      expect(snap?.pausedReason, 'other');
    });

    test('ThreadTimelineState hydrates, updates, resets, and isolates asyncQuestion from pendingPermissions', () {
      final state = ThreadTimelineState(threadId: 't1');
      final batch = SyncBatch.fromJson({
        'threadId': 't1',
        'thread': {
          'threadId': 't1',
          'title': 'Demo',
          'cwd': '/repo',
          'activeSegmentId': 'seg_1',
          'activeEngineId': 'codex',
          'status': 'running',
          'latestSeq': 1,
          'createdAt': 10,
          'updatedAt': 20,
        },
        'segments': const [],
        'events': const [],
        'latestSeq': 1,
        'pendingPermissions': const [],
        'config': const <String, Object?>{'configOptions': <Object?>[], 'availableCommands': <Object?>[]},
        'serverQueue': {
          'items': [
            {
              'messageId': 'q1',
              'position': 0,
              'text': 'Queued text',
              'state': 'waiting',
              'sendActionHint': 'steer',
              'editable': true,
            },
          ],
          'pausedReason': null,
          'nextMessageId': 'q1',
          'steeringMode': 'inject',
        },
        'asyncQuestion': {
          'itemId': 'aq1',
          'text': 'Use dark mode?',
          'nonBlocking': true,
        },
      });

      state.applySyncBatch(batch);
      expect(state.pendingPermissions, isEmpty);
      expect(state.status, 'running');
      expect(state.serverQueue?.items.single.messageId, 'q1');
      expect(state.asyncQuestion?.itemId, 'aq1');

      // Incremental events update queue and clear async question without polluting permissions
      state.applyEvent(EventRecord.fromJson({
        'seq': 2,
        'ts': 30,
        'threadId': 't1',
        'segmentId': 'seg_1',
        'kind': 'server_queue_updated',
        'payload': {
          'items': const <Object?>[],
          'pausedReason': 'stopped',
          'nextMessageId': null,
        },
      }));
      expect(state.serverQueue?.items, isEmpty);
      expect(state.serverQueue?.pausedReason, 'stopped');

      state.applyEvent(EventRecord.fromJson({
        'seq': 3,
        'ts': 40,
        'threadId': 't1',
        'segmentId': 'seg_1',
        'kind': 'async_question_updated',
        'payload': {'question': null},
      }));
      expect(state.asyncQuestion, isNull);
      expect(state.pendingPermissions, isEmpty);

      // Full reset clears stale queue and async question state
      state.applyEvent(EventRecord.fromJson({
        'seq': 4,
        'ts': 50,
        'threadId': 't1',
        'segmentId': 'seg_1',
        'kind': 'async_question_updated',
        'payload': {
          'question': {'itemId': 'aq2', 'text': 'Stale?', 'nonBlocking': true},
        },
      }));
      expect(state.asyncQuestion?.itemId, 'aq2');

      state.applySyncBatch(SyncBatch.fromJson({
        'threadId': 't1',
        'thread': {
          'threadId': 't1',
          'title': 'Demo',
          'cwd': '/repo',
          'activeSegmentId': 'seg_1',
          'activeEngineId': 'codex',
          'status': 'idle',
          'latestSeq': 5,
          'createdAt': 10,
          'updatedAt': 60,
        },
        'segments': const [],
        'events': const [],
        'latestSeq': 5,
        'pendingPermissions': const [],
        'config': const <String, Object?>{'configOptions': <Object?>[], 'availableCommands': <Object?>[]},
        'fullReset': true,
      }));
      expect(state.serverQueue, isNull);
      expect(state.asyncQuestion, isNull);
    });
  });
}
