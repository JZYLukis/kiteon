import 'package:meta/meta.dart';

import 'work_item_types.dart';

int _cardInt(Object? raw, {int fallback = 0}) {
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return fallback;
}

int? _optCardInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return null;
}

String? _optCardStr(Object? raw) => raw is String && raw.isNotEmpty ? raw : null;

Map<String, Object?>? _cardMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  return raw.map((k, v) => MapEntry(k.toString(), v));
}

enum ActivityCardKind {
  workItemNote('work_item_note'),
  workItemPrompt('work_item_prompt'),
  agentMail('agent_mail'),
  agentDispatch('agent_dispatch'),
  automation('automation'),
  waitEnded('wait_ended'),
  toolAdded('tool_added');

  const ActivityCardKind(this.wireValue);
  final String wireValue;

  static ActivityCardKind? tryFromWire(Object? raw) {
    for (final k in ActivityCardKind.values) {
      if (k.wireValue == raw) return k;
    }
    return null;
  }
}

enum ActivityCardTone {
  neutral('neutral'),
  attention('attention'),
  warning('warning'),
  error('error');

  const ActivityCardTone(this.wireValue);
  final String wireValue;

  static ActivityCardTone fromWire(Object? raw) {
    for (final t in ActivityCardTone.values) {
      if (t.wireValue == raw) return t;
    }
    return ActivityCardTone.neutral;
  }
}

@immutable
class ActivityCardWorkItemRef {
  const ActivityCardWorkItemRef({
    required this.itemRef,
    required this.title,
    required this.status,
    this.number,
  });

  final String itemRef;
  final int? number;
  final String title;
  final WorkItemStatus status;

  Map<String, Object?> toJson() => {
        'itemRef': itemRef,
        if (number != null) 'number': number,
        'title': title,
        'status': status.wireValue,
      };

  static ActivityCardWorkItemRef? tryFromJson(Object? raw) {
    final json = _cardMap(raw);
    final itemRef = _optCardStr(json?['itemRef']);
    final title = _optCardStr(json?['title']);
    if (json == null || itemRef == null || title == null) return null;
    return ActivityCardWorkItemRef(
      itemRef: itemRef,
      number: _optCardInt(json['number']),
      title: title,
      status: WorkItemStatus.fromWire(json['status']),
    );
  }
}

@immutable
class ActivityCardMailEntry {
  const ActivityCardMailEntry({
    required this.messageId,
    required this.senderName,
    this.subject,
    this.body,
  });

  final String messageId;
  final String senderName;
  final String? subject;
  final String? body;

  Map<String, Object?> toJson() => {
        'messageId': messageId,
        'senderName': senderName,
        if (subject != null) 'subject': subject,
        if (body != null) 'body': body,
      };

  static ActivityCardMailEntry? tryFromJson(Object? raw) {
    final json = _cardMap(raw);
    final messageId = _optCardStr(json?['messageId']);
    final senderName = _optCardStr(json?['senderName']);
    if (json == null || messageId == null || senderName == null) return null;
    return ActivityCardMailEntry(
      messageId: messageId,
      senderName: senderName,
      subject: _optCardStr(json['subject']),
      body: _optCardStr(json['body']),
    );
  }
}

@immutable
class ActivityCardPayload {
  const ActivityCardPayload({
    required this.cardId,
    required this.cardKind,
    required this.collapsible,
    required this.title,
    required this.timestamp,
    this.subtitle,
    this.body,
    this.tone = ActivityCardTone.neutral,
    this.items = const [],
    this.actionLabel,
    this.targetItemRef,
    this.targetThreadId,
    this.senderName,
    this.imageRef,
    this.mailEntries = const [],
  });

  final String cardId;
  final ActivityCardKind cardKind;
  final bool collapsible;
  final String title;
  final String? subtitle;
  final String? body;
  final int timestamp;
  final ActivityCardTone tone;
  final List<ActivityCardWorkItemRef> items;
  final String? actionLabel;
  final String? targetItemRef;
  final String? targetThreadId;
  final String? senderName;
  final String? imageRef;
  final List<ActivityCardMailEntry> mailEntries;

  Map<String, Object?> toJson() => {
        'cardId': cardId,
        'cardKind': cardKind.wireValue,
        'collapsible': collapsible,
        'title': title,
        if (subtitle != null) 'subtitle': subtitle,
        if (body != null) 'body': body,
        'timestamp': timestamp,
        'tone': tone.wireValue,
        if (items.isNotEmpty)
          'items': items.map((i) => i.toJson()).toList(growable: false),
        if (actionLabel != null) 'actionLabel': actionLabel,
        if (targetItemRef != null) 'targetItemRef': targetItemRef,
        if (targetThreadId != null) 'targetThreadId': targetThreadId,
        if (senderName != null) 'senderName': senderName,
        if (imageRef != null) 'imageRef': imageRef,
        if (mailEntries.isNotEmpty)
          'mailEntries':
              mailEntries.map((m) => m.toJson()).toList(growable: false),
      };

  static ActivityCardPayload? tryFromJson(Object? raw) {
    final json = _cardMap(raw);
    if (json == null) return null;
    final cardId = _optCardStr(json['cardId']);
    final cardKind = ActivityCardKind.tryFromWire(json['cardKind']);
    final title = _optCardStr(json['title']);
    if (cardId == null || cardKind == null || title == null) return null;
    final items = <ActivityCardWorkItemRef>[];
    final rawItems = json['items'];
    if (rawItems is List<Object?>) {
      for (final item in rawItems) {
        final parsed = ActivityCardWorkItemRef.tryFromJson(item);
        if (parsed != null) items.add(parsed);
      }
    }
    final mailEntries = <ActivityCardMailEntry>[];
    final rawMail = json['mailEntries'];
    if (rawMail is List<Object?>) {
      for (final m in rawMail) {
        final parsed = ActivityCardMailEntry.tryFromJson(m);
        if (parsed != null) mailEntries.add(parsed);
      }
    }
    final rawTone = ActivityCardTone.fromWire(json['tone']);
    final rawCollapsible = json['collapsible'] == true;
    final safeCollapsible = cardKind != ActivityCardKind.workItemPrompt &&
        rawTone != ActivityCardTone.error &&
        rawCollapsible;
    return ActivityCardPayload(
      cardId: cardId,
      cardKind: cardKind,
      collapsible: safeCollapsible,
      title: title,
      subtitle: _optCardStr(json['subtitle']),
      body: _optCardStr(json['body']),
      timestamp: _cardInt(json['timestamp']),
      tone: rawTone,
      items: items,
      actionLabel: _optCardStr(json['actionLabel']),
      targetItemRef: _optCardStr(json['targetItemRef']),
      targetThreadId: _optCardStr(json['targetThreadId']),
      senderName: _optCardStr(json['senderName']),
      imageRef: _optCardStr(json['imageRef']),
      mailEntries: mailEntries,
    );
  }
}
