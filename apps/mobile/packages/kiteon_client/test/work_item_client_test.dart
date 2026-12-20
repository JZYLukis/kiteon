import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

Future<
    ({
      HttpServer server,
      KiteonClient client,
      Future<void> Function(Map<String, Object?>) push,
    })> _startLoopbackClient({
  required Future<Map<String, Object?>> Function(Map<String, Object?> msg)
      onRequest,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final clientId = await generateIdentityKeyPair();
  final daemonId = await generateIdentityKeyPair();
  final daemonEph = await generateEphemeralKeyPair();
  final daemonNonce = randomBytes(kiteonNonceBytes);
  final encCompleter = Completer<EncryptedChannel>();
  final wsCompleter = Completer<WebSocket>();
  Future<void> sendQueue = Future<void>.value();

  Future<void> sendEncrypted(Map<String, Object?> payload) {
    final c = Completer<void>();
    sendQueue = sendQueue.then((_) async {
      try {
        final ws = await wsCompleter.future;
        final enc = await encCompleter.future;
        final env = await enc.encryptJson(payload);
        ws.add(jsonEncode(env.toJson()));
        c.complete();
      } catch (err, st) {
        c.completeError(err, st);
      }
    });
    return c.future;
  }

  unawaited(() async {
    await for (final req in server) {
      final ws = await WebSocketTransformer.upgrade(req);
      if (!wsCompleter.isCompleted) wsCompleter.complete(ws);
      Future<void> recvQueue = Future<void>.value();
      ws.listen((raw) {
        recvQueue = recvQueue.then((_) async {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = msg['type'];
          if (type == 'client_hello') {
            final clientEphPub = fromBase64Url(
              msg['clientEphPub'] as String,
              expectedBytes: kiteonKeyBytes,
            );
            final clientNonce = fromBase64Url(
              msg['clientNonce'] as String,
              expectedBytes: kiteonNonceBytes,
            );
            final transcriptHash = await computeHandshakeTranscript(
              clientIdentityPub: clientId.publicKey,
              daemonIdentityPub: daemonId.publicKey,
              clientEphPub: clientEphPub,
              daemonEphPub: daemonEph.publicKey,
              clientNonce: clientNonce,
              daemonNonce: daemonNonce,
              clientId: 'cli_wi',
              clientLabel: 'WI Test',
            );
            final shared =
                await computeSharedSecret(daemonEph.privateKey, clientEphPub);
            final keys = await deriveTransportKeys(shared, transcriptHash);
            if (!encCompleter.isCompleted) {
              encCompleter.complete(EncryptedChannel(isClient: false, keys: keys));
            }
            final serverSig = await signHandshake(
              'server',
              transcriptHash,
              daemonId.privateKey,
            );
            ws.add(jsonEncode({
              'type': 'server_hello',
              'v': 1,
              'daemonIdentityPub': toBase64Url(daemonId.publicKey),
              'daemonEphPub': toBase64Url(daemonEph.publicKey),
              'daemonNonce': toBase64Url(daemonNonce),
              'serverSig': toBase64Url(serverSig),
            }));
            return;
          }
          if (type == 'client_auth') {
            ws.add(jsonEncode({
              'type': 'server_ready',
              'v': 1,
              'daemonId': 'd_wi',
              'daemonName': 'WI Daemon',
              'paired': true,
            }));
            return;
          }
          if (type == 'enc') {
            final enc = await encCompleter.future;
            final env = EncryptedEnvelope.fromJson(
              msg.map((k, v) => MapEntry(k.toString(), v)),
            );
            final decrypted = await enc.decryptJson(env);
            final resp = await onRequest(decrypted);
            await sendEncrypted(resp);
          }
        });
      });
    }
  }());

  final client = KiteonClient(
    KiteonClientOptions(
      url: 'ws://127.0.0.1:${server.port}/ws',
      clientId: 'cli_wi',
      clientLabel: 'WI Test',
      clientIdentity: clientId,
      pinnedDaemonIdentityPub: toBase64Url(daemonId.publicKey),
    ),
  );
  await client.connect();
  return (server: server, client: client, push: sendEncrypted);
}

void main() {
  test('BackendCapabilityExtensions includes workItems and workItemAttachments', () {
    final ext = BackendCapabilityExtensions.tryFromJson({
      'workspaceDiff': true,
      'workItems': true,
      'workItemAttachments': true,
    });
    expect(ext, isNotNull);
    expect(ext!.workItems, isTrue);
    expect(ext.workItemAttachments, isTrue);
    expect(ext.toJson(), {
      'workspaceDiff': true,
      'workItems': true,
      'workItemAttachments': true,
    });
    expect(
      ext,
      equals(const BackendCapabilityExtensions(
        workspaceDiff: true,
        workItems: true,
        workItemAttachments: true,
      )),
    );
  });

  test('tolerant WorkItemsListResult.fromJson skips malformed rows and coerces floats', () {
    final result = WorkItemsListResult.fromJson({
      'supported': true,
      'items': [
        {'bad': 'row'},
        {
          'itemId': 'itm_28',
          'number': 28.0,
          'ownerId': 'bot_1',
          'title': 'Approve Phase 3',
          'status': 'future_status_v9',
          'version': 2.0,
          'lastActivityAt': 1766000001.5,
          'createdAt': 1766000000.2,
          'updatedAt': 1766000001.9,
        },
      ],
      'counts': {'needs_you': 0, 'needs_attention': 1},
    });
    expect(result.supported, isTrue);
    expect(result.items.length, 1);
    expect(result.items.first.status, WorkItemStatus.inProgress);
    expect(result.items.first.createdAt, 1766000000);
    expect(result.items.first.number, 28);
  });

  test('all 5 work-item RPCs, live stream, and WORK_ITEM_CHANGED error round-trip', () async {
    var shouldFailChanged = false;
    var shouldFailUnsupported = false;
    final sampleDetail = <String, Object?>{
      'summary': {
        'itemId': 'itm_28',
        'number': 28,
        'ownerId': 'bot_1',
        'workspaceId': 'ws_1',
        'title': 'Approve Wave 1',
        'status': 'needs_attention',
        'needsAttention': true,
        'version': 2,
        'lastActivityAt': 1001,
        'createdAt': 1000,
        'updatedAt': 1001,
      },
      'links': [
        {'kind': 'worker', 'ref': 'w1', 'threadId': 'th_1', 'status': 'working'},
      ],
      'activePrompt': {
        'promptId': 'e413',
        'questions': [
          {
            'prompt': 'Proceed?',
            'options': [
              {'label': 'Yes', 'recommended': true},
              {'label': 'No'},
            ],
          },
        ],
        'createdAt': 1001,
      },
      'events': [
        {
          'eventId': 'e413',
          'kind': 'commented',
          'actor': {'kind': 'agent', 'id': 'bot_1'},
          'at': 1001,
          'text': 'Please confirm',
        },
      ],
      'capabilities': {
        'canReplyToPrompt': true,
        'supportsRequestId': true,
        'supportsPlainComment': true,
        'supportsSkippedQuestions': true,
        'supportsWaitingStatus': true,
        'supportsReadAttachments': true,
      },
    };

    final h = await _startLoopbackClient(
      onRequest: (msg) async {
        final reqId = msg['reqId'] as String;
        final type = msg['type'] as String;
        if (type == 'list_work_items') {
          if (shouldFailUnsupported) {
            return {
              'type': 'response',
              'reqId': reqId,
              'ok': false,
              'error': {'code': 'UNSUPPORTED_BY_BACKEND', 'message': 'no'},
            };
          }
          return {
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'supported': true,
              'items': [sampleDetail['summary']],
              'counts': {'needs_attention': 1},
            },
          };
        }
        if (type == 'get_work_item') {
          expect(msg['itemRef'], '28');
          return {
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'detail': sampleDetail},
          };
        }
        if (type == 'reply_work_item') {
          if (shouldFailChanged) {
            return {
              'type': 'response',
              'reqId': reqId,
              'ok': false,
              'error': {'code': 'WORK_ITEM_CHANGED', 'message': 'stale prompt'},
            };
          }
          expect(msg['promptId'], 'e413');
          expect(msg['clientRequestId'], 'uuid-1');
          return {
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'itemId': 'itm_28',
              'eventId': 'e414',
              'detail': sampleDetail,
            },
          };
        }
        if (type == 'read_work_item_attachment') {
          return {
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'content': {
                'ref': msg['attachmentRef'],
                'kind': 'text',
                'mimeType': 'text/markdown',
                'text': '# Audit',
                'hasMore': false,
                'totalBytes': 7,
              },
            },
          };
        }
        if (type == 'mark_work_items_opened') {
          return {
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'seenEventId': 'e414'},
          };
        }
        throw StateError('Unexpected $type');
      },
    );

    try {
      final list = await h.client.listWorkItems(workspaceId: 'ws_1');
      expect(list.supported, isTrue);
      expect(list.items.single.itemId, 'itm_28');

      final detail = await h.client.getWorkItem(itemRef: '28', workspaceId: 'ws_1');
      expect(detail.activePrompt?.promptId, 'e413');
      expect(detail.activePrompt?.questions.single.options.first.recommended, isTrue);
      expect(detail.links.single.threadId, 'th_1');

      final reply = await h.client.replyWorkItem(
        itemId: 'itm_28',
        text: 'Yes',
        promptId: 'e413',
        clientRequestId: 'uuid-1',
      );
      expect(reply.eventId, 'e414');
      expect(reply.detail?.summary.itemId, 'itm_28');

      final att = await h.client.readWorkItemAttachment(
        itemId: 'itm_28',
        attachmentRef: '/store/audit.md',
        kind: 'text',
      );
      expect(att.text, '# Audit');
      expect(att.hasMore, isFalse);

      final seen = await h.client.markWorkItemsOpened(
        workspaceId: 'ws_1',
        seenEventId: 'e414',
      );
      expect(seen, 'e414');

      shouldFailChanged = true;
      await expectLater(
        () => h.client.replyWorkItem(itemId: 'itm_28', text: 'Yes', promptId: 'old'),
        throwsA(
          isA<KiteonClientException>()
              .having((e) => e.code, 'code', kWorkItemChangedErrorCode),
        ),
      );

      shouldFailUnsupported = true;
      final unsupportedList = await h.client.listWorkItems(workspaceId: 'ws_1');
      expect(unsupportedList.supported, isFalse);

      final updateFuture = h.client.workItemsUpdates.first;
      await h.push({
        'type': 'work_items_updated',
        'attention': {
          'byWorkspace': {'ws_1': 3},
          'byOwner': {'bot_1': 3},
          'totalNeedsAttention': 3,
          'updatedAt': 1002,
        },
        'changedWorkspaceIds': ['ws_1'],
        'changedItemIds': ['itm_28'],
      });
      final update = await updateFuture;
      expect(update.attention.totalNeedsAttention, 3);
      expect(update.attention.byWorkspace['ws_1'], 3);
      expect(update.changedWorkspaceIds, ['ws_1']);
      expect(update.changedItemIds, ['itm_28']);
    } finally {
      await h.client.dispose();
      await h.server.close(force: true);
    }
  });
}
