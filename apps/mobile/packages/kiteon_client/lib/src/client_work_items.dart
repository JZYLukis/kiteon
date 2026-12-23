part of 'client.dart';

mixin KiteonClientWorkItems {
  Future<DaemonResponse> _sendWorkItemRequest(Map<String, Object?> body);

  Future<WorkItemsListResult> listWorkItems({
    String? workspaceId,
    String? threadId,
    String? ownerId,
    bool needsAttentionOnly = false,
    String? closedCursor,
    bool closedOnly = false,
  }) async {
    try {
      final resp = await _sendWorkItemRequest({
        'type': 'list_work_items',
        if (workspaceId != null && workspaceId.isNotEmpty)
          'workspaceId': workspaceId,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
        if (ownerId != null && ownerId.isNotEmpty) 'ownerId': ownerId,
        if (needsAttentionOnly) 'needsAttentionOnly': true,
        if (closedCursor != null && closedCursor.isNotEmpty)
          'closedCursor': closedCursor,
        if (closedOnly) 'closedOnly': true,
      });
      final raw = resp.result;
      if (raw != null) {
        return WorkItemsListResult.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
      return const WorkItemsListResult(supported: false);
    } on KiteonClientException catch (e) {
      if (e.code == 'UNSUPPORTED_BY_BACKEND' ||
          e.code == 'UNSUPPORTED_IN_BRIDGE') {
        return const WorkItemsListResult(supported: false);
      }
      rethrow;
    }
  }

  Future<WorkItemDetail> getWorkItem({
    required String itemRef,
    String? workspaceId,
    String? threadId,
    String? ownerId,
    String? beforeCursor,
  }) async {
    final resp = await _sendWorkItemRequest({
      'type': 'get_work_item',
      'itemRef': itemRef,
      if (workspaceId != null && workspaceId.isNotEmpty)
        'workspaceId': workspaceId,
      if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      if (ownerId != null && ownerId.isNotEmpty) 'ownerId': ownerId,
      if (beforeCursor != null && beforeCursor.isNotEmpty)
        'beforeCursor': beforeCursor,
    });
    final raw = resp.result?['detail'];
    if (raw is Map<Object?, Object?>) {
      return WorkItemDetail.fromJson(
        raw.map((k, v) => MapEntry(k.toString(), v)),
      );
    }
    throw const FormatException('Empty get_work_item response');
  }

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
    final resp = await _sendWorkItemRequest({
      'type': 'reply_work_item',
      'itemId': itemId,
      if (workspaceId != null && workspaceId.isNotEmpty)
        'workspaceId': workspaceId,
      if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      'text': text,
      if (promptId != null && promptId.isNotEmpty) 'promptId': promptId,
      if (skippedIndices != null && skippedIndices.isNotEmpty)
        'skippedIndices': skippedIndices,
      if (plainComment) 'plainComment': true,
      if (clientRequestId != null && clientRequestId.isNotEmpty)
        'clientRequestId': clientRequestId,
    });
    final raw = resp.result;
    if (raw != null) {
      return WorkItemReplyResult.fromJson(
        raw.map((k, v) => MapEntry(k.toString(), v)),
      );
    }
    return WorkItemReplyResult(itemId: itemId);
  }

  Future<WorkItemAttachmentContent> readWorkItemAttachment({
    required String itemId,
    required String attachmentRef,
    required String kind,
    String? workspaceId,
    String? threadId,
    int? offset,
    int? length,
  }) async {
    final resp = await _sendWorkItemRequest({
      'type': 'read_work_item_attachment',
      'itemId': itemId,
      if (workspaceId != null && workspaceId.isNotEmpty)
        'workspaceId': workspaceId,
      if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      'attachmentRef': attachmentRef,
      'kind': kind,
      if (offset != null) 'offset': offset,
      if (length != null) 'length': length,
    });
    final raw = resp.result?['content'];
    if (raw is Map<Object?, Object?>) {
      return WorkItemAttachmentContent.fromJson(
        raw.map((k, v) => MapEntry(k.toString(), v)),
      );
    }
    throw const FormatException('Empty read_work_item_attachment response');
  }

  Future<String?> markWorkItemsOpened({
    String? workspaceId,
    String? ownerId,
    String? seenEventId,
  }) async {
    final resp = await _sendWorkItemRequest({
      'type': 'mark_work_items_opened',
      if (workspaceId != null && workspaceId.isNotEmpty)
        'workspaceId': workspaceId,
      if (ownerId != null && ownerId.isNotEmpty) 'ownerId': ownerId,
      if (seenEventId != null && seenEventId.isNotEmpty)
        'seenEventId': seenEventId,
    });
    final raw = resp.result?['seenEventId'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }
}
