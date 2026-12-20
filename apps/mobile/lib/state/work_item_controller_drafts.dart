part of 'work_item_controller.dart';

/// Per-prompt draft state persisted across `Not now` collapses and re-opens.
class WorkItemPromptDraft {
  WorkItemPromptDraft({
    Map<int, Set<int>>? selectedOptionsByQuestion,
    Map<int, bool>? otherSelectedByQuestion,
    Map<int, String>? otherTextByQuestion,
    this.currentQuestionIndex = 0,
    this.collapsedForLater = false,
    this.plainCommentDraft = '',
    this.freeTextAnswer = '',
    this.pendingRequestId,
    this.lastSubmittedFingerprint,
    Set<int>? skippedQuestions,
  })  : selectedOptionsByQuestion = selectedOptionsByQuestion ?? {},
        otherSelectedByQuestion = otherSelectedByQuestion ?? {},
        otherTextByQuestion = otherTextByQuestion ?? {},
        skippedQuestions = skippedQuestions ?? {};

  final Map<int, Set<int>> selectedOptionsByQuestion;
  final Map<int, bool> otherSelectedByQuestion;
  final Map<int, String> otherTextByQuestion;
  final Set<int> skippedQuestions;
  int currentQuestionIndex;
  bool collapsedForLater;
  String plainCommentDraft;
  String freeTextAnswer;
  String? pendingRequestId;
  String? lastSubmittedFingerprint;
}

typedef ListWorkItemsFn = Future<WorkItemsListResult> Function({
  String? workspaceId,
  String? threadId,
  String? ownerId,
  bool needsAttentionOnly,
  String? closedCursor,
  bool closedOnly,
});

typedef GetWorkItemFn = Future<WorkItemDetail> Function({
  required String itemRef,
  String? workspaceId,
  String? threadId,
  String? ownerId,
  String? beforeCursor,
});

typedef ReplyWorkItemFn = Future<WorkItemReplyResult> Function({
  required String itemId,
  required String text,
  String? workspaceId,
  String? threadId,
  String? promptId,
  List<int>? skippedIndices,
  bool plainComment,
  String? clientRequestId,
});

typedef ReadWorkItemAttachmentFn = Future<WorkItemAttachmentContent> Function({
  required String itemId,
  required String attachmentRef,
  required String kind,
  String? workspaceId,
  String? threadId,
  int? offset,
  int? length,
});

typedef MarkWorkItemsOpenedFn = Future<String?> Function({
  String? workspaceId,
  String? ownerId,
  String? seenEventId,
});

/// Optional override hook allowing in-app delegates/fakes to handle work-item
/// RPCs directly while `KiteonClientWorkItems` remains a static extension.
abstract interface class WorkItemClientDelegate {
  Future<WorkItemsListResult> listWorkItems({
    String? workspaceId,
    String? threadId,
    String? ownerId,
    bool needsAttentionOnly = false,
    String? closedCursor,
    bool closedOnly = false,
  });

  Future<WorkItemDetail> getWorkItem({
    required String itemRef,
    String? workspaceId,
    String? threadId,
    String? ownerId,
    String? beforeCursor,
  });

  Future<WorkItemReplyResult> replyWorkItem({
    required String itemId,
    required String text,
    String? workspaceId,
    String? threadId,
    String? promptId,
    List<int>? skippedIndices,
    bool plainComment = false,
    String? clientRequestId,
  });

  Future<WorkItemAttachmentContent> readWorkItemAttachment({
    required String itemId,
    required String attachmentRef,
    required String kind,
    String? workspaceId,
    String? threadId,
    int? offset,
    int? length,
  });

  Future<String?> markWorkItemsOpened({
    String? workspaceId,
    String? ownerId,
    String? seenEventId,
  });
}

extension WorkItemControllerActions on WorkItemController {
  String _nextRequestId() {
    String hex(int count) => List.generate(
          count,
          (_) => WorkItemController._rng.nextInt(16).toRadixString(16),
        ).join();
    final v = (8 + WorkItemController._rng.nextInt(4)).toRadixString(16);
    return '${hex(8)}-${hex(4)}-4${hex(3)}-$v${hex(3)}-${hex(12)}';
  }

  Future<bool> submitPromptAnswer({
    required String itemId,
    required WorkItemDecisionPrompt prompt,
    String? workspaceId,
    String? threadId,
    required String conflictFallbackText,
  }) async {
    if (_submitting) return false;
    final draft = draftFor(itemId, prompt.promptId);
    final formatted = WorkItemController.formatPromptAnswer(prompt, draft);
    if (formatted.text.isEmpty) return false;
    final fingerprint =
        '${prompt.promptId}|${formatted.text}|${formatted.skippedIndices.join(',')}';
    final reqId = (draft.lastSubmittedFingerprint == fingerprint &&
            draft.pendingRequestId != null)
        ? draft.pendingRequestId!
        : _nextRequestId();
    draft.lastSubmittedFingerprint = fingerprint;
    draft.pendingRequestId = reqId;

    final gen = _globalGeneration;
    final detailEpoch = _detailEpoch;
    bool isStillActive() =>
        gen == _globalGeneration &&
        detailEpoch == _detailEpoch &&
        (_activeItemRef == itemId || _activeDetail?.summary.itemId == itemId);

    _submitting = true;
    _submitError = null;
    _conflictNotice = null;
    _notify();
    try {
      final res = await replyWorkItemFn(
        itemId: itemId,
        text: formatted.text,
        workspaceId: workspaceId ?? _activeWorkspaceId,
        threadId: threadId ?? _activeThreadId,
        promptId: prompt.promptId,
        skippedIndices: formatted.skippedIndices.isNotEmpty
            ? formatted.skippedIndices
            : null,
        plainComment: false,
        clientRequestId: reqId,
      );
      if (gen != _globalGeneration) return false;
      _drafts.remove(WorkItemController.draftKey(itemId, prompt.promptId));
      final wsId = workspaceId ?? _activeWorkspaceId;
      if (wsId != null && wsId.isNotEmpty) {
        unawaited(loadList(workspaceId: wsId, force: true, silent: true));
      }
      if (isStillActive()) {
        if (res.detail != null) {
          _activeDetail = res.detail;
        } else {
          await openItem(
            itemRef: itemId,
            workspaceId: workspaceId ?? _activeWorkspaceId,
            threadId: threadId ?? _activeThreadId,
            force: true,
            silent: true,
          );
        }
      }
      return true;
    } on KiteonClientException catch (e) {
      if (!isStillActive()) return false;
      if (e.code == kWorkItemChangedErrorCode) {
        _conflictNotice = conflictFallbackText;
        await openItem(
          itemRef: itemId,
          workspaceId: workspaceId ?? _activeWorkspaceId,
          threadId: threadId ?? _activeThreadId,
          force: true,
          silent: true,
        );
      } else {
        _submitError = e.message;
      }
      return false;
    } catch (err) {
      if (!isStillActive()) return false;
      _submitError = err.toString();
      return false;
    } finally {
      if (gen == _globalGeneration) {
        _submitting = false;
        _notify();
      }
    }
  }

  Future<bool> submitPlainComment({
    required String itemId,
    required String text,
    String? workspaceId,
    String? threadId,
    String? activePromptId,
  }) async {
    final trimmed = text.trim();
    if (_submitting || trimmed.isEmpty) return false;
    final gen = _globalGeneration;
    final detailEpoch = _detailEpoch;
    bool isStillActive() =>
        gen == _globalGeneration &&
        detailEpoch == _detailEpoch &&
        (_activeItemRef == itemId || _activeDetail?.summary.itemId == itemId);

    _submitting = true;
    _submitError = null;
    _notify();
    try {
      final res = await replyWorkItemFn(
        itemId: itemId,
        text: trimmed,
        workspaceId: workspaceId ?? _activeWorkspaceId,
        threadId: threadId ?? _activeThreadId,
        plainComment: true,
        clientRequestId: _nextRequestId(),
      );
      if (gen != _globalGeneration) return false;
      if (activePromptId != null && activePromptId.isNotEmpty) {
        draftFor(itemId, activePromptId).plainCommentDraft = '';
      } else {
        _itemPlainDrafts.remove(itemId);
      }
      if (isStillActive()) {
        if (res.detail != null) {
          _activeDetail = res.detail;
        } else {
          await openItem(
            itemRef: itemId,
            workspaceId: workspaceId ?? _activeWorkspaceId,
            threadId: threadId ?? _activeThreadId,
            force: true,
            silent: true,
          );
        }
      }
      return true;
    } catch (err) {
      if (!isStillActive()) return false;
      _submitError = err.toString();
      return false;
    } finally {
      if (gen == _globalGeneration) {
        _submitting = false;
        _notify();
      }
    }
  }

  Future<WorkItemAttachmentContent> readAttachment({
    required String itemId,
    required String attachmentRef,
    required String kind,
    String? workspaceId,
    String? threadId,
    int? offset,
    int? length,
  }) =>
      readAttachmentFn(
        itemId: itemId,
        attachmentRef: attachmentRef,
        kind: kind,
        workspaceId: workspaceId ?? _activeWorkspaceId,
        threadId: threadId ?? _activeThreadId,
        offset: offset,
        length: length,
      );

  Future<void> markOpened({
    required String workspaceId,
    String? ownerId,
    String? seenEventId,
  }) async {
    try {
      await markOpenedFn(
        workspaceId: workspaceId,
        ownerId: ownerId,
        seenEventId: seenEventId,
      );
    } catch (_) {
      // Best-effort read-cursor update; never surface noise to the user.
    }
  }
}
