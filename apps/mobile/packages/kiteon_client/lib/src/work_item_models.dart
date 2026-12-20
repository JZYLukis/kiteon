part of 'work_item_types.dart';

@immutable
class WorkItemSummary {
  const WorkItemSummary({
    required this.itemId,
    required this.number,
    required this.ownerId,
    required this.title,
    required this.status,
    required this.needsAttention,
    required this.version,
    required this.lastActivityAt,
    required this.createdAt,
    required this.updatedAt,
    this.ownerName,
    this.workspaceId,
    this.originThreadId,
    this.waitReason,
    this.attentionPreview,
    this.quickPrompt,
    this.snoozedUntil,
    this.lastEventId,
    this.closedAt,
  });

  final String itemId;
  final int number;
  final String ownerId;
  final String? ownerName;
  final String? workspaceId;
  final String? originThreadId;
  final String title;
  final WorkItemStatus status;
  final String? waitReason;
  final bool needsAttention;
  final String? attentionPreview;
  final WorkItemDecisionPrompt? quickPrompt;
  final int? snoozedUntil;
  final int version;
  final String? lastEventId;
  final int lastActivityAt;
  final int createdAt;
  final int updatedAt;
  final int? closedAt;

  Map<String, Object?> toJson() => {
        'itemId': itemId,
        'number': number,
        'ownerId': ownerId,
        if (ownerName != null) 'ownerName': ownerName,
        if (workspaceId != null) 'workspaceId': workspaceId,
        if (originThreadId != null) 'originThreadId': originThreadId,
        'title': title,
        'status': status.wireValue,
        if (waitReason != null) 'waitReason': waitReason,
        'needsAttention': needsAttention,
        if (attentionPreview != null) 'attentionPreview': attentionPreview,
        if (quickPrompt != null) 'quickPrompt': quickPrompt!.toJson(),
        if (snoozedUntil != null) 'snoozedUntil': snoozedUntil,
        'version': version,
        if (lastEventId != null) 'lastEventId': lastEventId,
        'lastActivityAt': lastActivityAt,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        if (closedAt != null) 'closedAt': closedAt,
      };

  static WorkItemSummary? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final itemId = _optString(json?['itemId']);
    final ownerId = _optString(json?['ownerId']);
    final title = _optString(json?['title']);
    if (json == null || itemId == null || ownerId == null || title == null) {
      return null;
    }
    final status = WorkItemStatus.fromWire(json['status']);
    return WorkItemSummary(
      itemId: itemId,
      number: _reqInt(json['number']),
      ownerId: ownerId,
      ownerName: _optString(json['ownerName']),
      workspaceId: _optString(json['workspaceId']),
      originThreadId: _optString(json['originThreadId']),
      title: title,
      status: status,
      waitReason: _optString(json['waitReason']),
      needsAttention: json['needsAttention'] == true ||
          status == WorkItemStatus.needsAttention,
      attentionPreview: _optString(json['attentionPreview']),
      quickPrompt: WorkItemDecisionPrompt.tryFromJson(json['quickPrompt']),
      snoozedUntil: _optInt(json['snoozedUntil']),
      version: _reqInt(json['version'], fallback: 1),
      lastEventId: _optString(json['lastEventId']),
      lastActivityAt: _reqInt(json['lastActivityAt']),
      createdAt: _reqInt(json['createdAt']),
      updatedAt: _reqInt(json['updatedAt']),
      closedAt: _optInt(json['closedAt']),
    );
  }
}

@immutable
class WorkItemEvent {
  const WorkItemEvent({
    required this.eventId,
    required this.kind,
    required this.actor,
    required this.at,
    this.text,
    this.summary,
    this.fromStatus,
    this.toStatus,
    this.ask,
    this.answeredPromptId,
    this.attachments = const [],
  });

  final String eventId;
  final String kind;
  final WorkItemActor actor;
  final int at;
  final String? text;
  final String? summary;
  final WorkItemStatus? fromStatus;
  final WorkItemStatus? toStatus;
  final WorkItemDecisionPrompt? ask;
  final String? answeredPromptId;
  final List<WorkItemAttachmentRef> attachments;

  static WorkItemEvent? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final eventId = _optString(json?['eventId']);
    final kind = _optString(json?['kind']);
    if (json == null || eventId == null || kind == null) return null;
    final actorMap = _asStringMap(json['actor']) ?? const {};
    final rawAttachments = json['attachments'];
    final attachments = <WorkItemAttachmentRef>[];
    if (rawAttachments is List<Object?>) {
      for (final a in rawAttachments) {
        final parsed = WorkItemAttachmentRef.tryFromJson(a);
        if (parsed != null) attachments.add(parsed);
      }
    }
    return WorkItemEvent(
      eventId: eventId,
      kind: kind,
      actor: WorkItemActor.fromJson(actorMap),
      at: _reqInt(json['at']),
      text: _optString(json['text']),
      summary: _optString(json['summary']),
      fromStatus: json['fromStatus'] is String
          ? WorkItemStatus.fromWire(json['fromStatus'])
          : null,
      toStatus: json['toStatus'] is String
          ? WorkItemStatus.fromWire(json['toStatus'])
          : null,
      ask: WorkItemDecisionPrompt.tryFromJson(json['ask']),
      answeredPromptId: _optString(json['answeredPromptId']),
      attachments: attachments,
    );
  }
}

@immutable
class WorkItemDetail {
  const WorkItemDetail({
    required this.summary,
    required this.links,
    required this.events,
    required this.capabilities,
    this.description,
    this.doneMeans,
    this.closeNote,
    this.activePrompt,
    this.earlierCursor,
  });

  final WorkItemSummary summary;
  final String? description;
  final String? doneMeans;
  final String? closeNote;
  final List<WorkItemLink> links;
  final WorkItemDecisionPrompt? activePrompt;
  final List<WorkItemEvent> events;
  final String? earlierCursor;
  final WorkItemCapabilities capabilities;

  factory WorkItemDetail.fromJson(Map<String, Object?> json) {
    final summary = WorkItemSummary.tryFromJson(json['summary']);
    if (summary == null) {
      throw const FormatException('WorkItemDetail missing valid summary');
    }
    final links = <WorkItemLink>[];
    final rawLinks = json['links'];
    if (rawLinks is List<Object?>) {
      for (final l in rawLinks) {
        final parsed = WorkItemLink.tryFromJson(l);
        if (parsed != null) links.add(parsed);
      }
    }
    final events = <WorkItemEvent>[];
    final rawEvents = json['events'];
    if (rawEvents is List<Object?>) {
      for (final e in rawEvents) {
        final parsed = WorkItemEvent.tryFromJson(e);
        if (parsed != null) events.add(parsed);
      }
    }
    return WorkItemDetail(
      summary: summary,
      description: _optString(json['description']),
      doneMeans: _optString(json['doneMeans']),
      closeNote: _optString(json['closeNote']),
      links: links,
      activePrompt: WorkItemDecisionPrompt.tryFromJson(json['activePrompt']),
      events: events,
      earlierCursor: _optString(json['earlierCursor']),
      capabilities: WorkItemCapabilities.fromJson(
        _asStringMap(json['capabilities']) ?? const {},
      ),
    );
  }
}

@immutable
class WorkItemsAttentionSnapshot {
  const WorkItemsAttentionSnapshot({
    this.byWorkspace = const {},
    this.byOwner = const {},
    this.totalNeedsAttention = 0,
    this.updatedAt = 0,
  });

  final Map<String, int> byWorkspace;
  final Map<String, int> byOwner;
  final int totalNeedsAttention;
  final int updatedAt;

  static Map<String, int> _intMap(Object? raw) {
    final m = _asStringMap(raw);
    if (m == null) return const {};
    final out = <String, int>{};
    for (final entry in m.entries) {
      final n = _optInt(entry.value);
      if (n != null && n >= 0) out[entry.key] = n;
    }
    return out;
  }

  factory WorkItemsAttentionSnapshot.fromJson(Map<String, Object?> json) =>
      WorkItemsAttentionSnapshot(
        byWorkspace: _intMap(json['byWorkspace']),
        byOwner: _intMap(json['byOwner']),
        totalNeedsAttention: _reqInt(json['totalNeedsAttention']),
        updatedAt: _reqInt(json['updatedAt']),
      );
}

@immutable
class WorkItemsUpdatedEvent {
  const WorkItemsUpdatedEvent({
    required this.attention,
    this.changedWorkspaceIds = const [],
    this.changedItemIds = const [],
  });

  final WorkItemsAttentionSnapshot attention;
  final List<String> changedWorkspaceIds;
  final List<String> changedItemIds;

  factory WorkItemsUpdatedEvent.fromJson(Map<String, Object?> json) =>
      WorkItemsUpdatedEvent(
        attention: WorkItemsAttentionSnapshot.fromJson(
          _asStringMap(json['attention']) ?? const {},
        ),
        changedWorkspaceIds: _stringList(json['changedWorkspaceIds']),
        changedItemIds: _stringList(json['changedItemIds']),
      );
}

@immutable
class WorkItemsListResult {
  const WorkItemsListResult({
    required this.supported,
    this.items = const [],
    this.counts = const {},
    this.seenEventId,
    this.nextClosedCursor,
    this.capabilities,
  });

  final bool supported;
  final List<WorkItemSummary> items;
  final Map<WorkItemStatus, int> counts;
  final String? seenEventId;
  final String? nextClosedCursor;
  final WorkItemCapabilities? capabilities;

  factory WorkItemsListResult.fromJson(Map<String, Object?> json) {
    final items = <WorkItemSummary>[];
    final rawItems = json['items'];
    if (rawItems is List<Object?>) {
      for (final rawItem in rawItems) {
        final parsed = WorkItemSummary.tryFromJson(rawItem);
        if (parsed != null) items.add(parsed);
      }
    }
    final counts = <WorkItemStatus, int>{};
    final rawCounts = _asStringMap(json['counts']);
    if (rawCounts != null) {
      for (final entry in rawCounts.entries) {
        final n = _optInt(entry.value);
        if (n != null && n >= 0) {
          counts[WorkItemStatus.fromWire(entry.key)] = n;
        }
      }
    }
    final rawCaps = _asStringMap(json['capabilities']);
    return WorkItemsListResult(
      supported: json['supported'] == true,
      items: items,
      counts: counts,
      seenEventId: _optString(json['seenEventId']),
      nextClosedCursor: _optString(json['nextClosedCursor']),
      capabilities: rawCaps != null ? WorkItemCapabilities.fromJson(rawCaps) : null,
    );
  }
}

@immutable
class WorkItemReplyResult {
  const WorkItemReplyResult({
    required this.itemId,
    this.eventId,
    this.detail,
  });

  final String itemId;
  final String? eventId;
  final WorkItemDetail? detail;

  factory WorkItemReplyResult.fromJson(Map<String, Object?> json) {
    final rawDetail = _asStringMap(json['detail']);
    return WorkItemReplyResult(
      itemId: _optString(json['itemId']) ?? '',
      eventId: _optString(json['eventId']),
      detail: rawDetail != null ? WorkItemDetail.fromJson(rawDetail) : null,
    );
  }
}

@immutable
class WorkItemAttachmentContent {
  const WorkItemAttachmentContent({
    required this.ref,
    required this.kind,
    required this.mimeType,
    this.text,
    this.base64,
    this.offset,
    this.nextOffset,
    this.hasMore,
    this.totalBytes,
    this.truncated,
  });

  final String ref;
  final String kind;
  final String mimeType;
  final String? text;
  final String? base64;
  final int? offset;
  final int? nextOffset;
  final bool? hasMore;
  final int? totalBytes;
  final bool? truncated;

  factory WorkItemAttachmentContent.fromJson(Map<String, Object?> json) =>
      WorkItemAttachmentContent(
        ref: _optString(json['ref']) ?? '',
        kind: json['kind'] == 'image' ? 'image' : 'text',
        mimeType: _optString(json['mimeType']) ?? 'text/plain',
        text: json['text'] is String ? json['text'] as String : null,
        base64: json['base64'] is String ? json['base64'] as String : null,
        offset: _optInt(json['offset']),
        nextOffset: _optInt(json['nextOffset']),
        hasMore: json['hasMore'] is bool ? json['hasMore'] as bool : null,
        totalBytes: _optInt(json['totalBytes']),
        truncated: json['truncated'] is bool ? json['truncated'] as bool : null,
      );
}
