import 'package:meta/meta.dart';

part 'work_item_models.dart';

const String kWorkItemChangedErrorCode = 'WORK_ITEM_CHANGED';

int _reqInt(Object? raw, {int fallback = 0}) {
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return fallback;
}

int? _optInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return null;
}

String? _optString(Object? raw) => raw is String && raw.isNotEmpty ? raw : null;

Map<String, Object?>? _asStringMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  return raw.map((k, v) => MapEntry(k.toString(), v));
}

List<String> _stringList(Object? raw) {
  if (raw is! List<Object?>) return const [];
  return [
    for (final entry in raw)
      if (entry is String && entry.isNotEmpty) entry,
  ];
}

enum WorkItemStatus {
  needsAttention('needs_attention'),
  inProgress('in_progress'),
  waiting('waiting'),
  planned('planned'),
  done('done'),
  canceled('canceled');

  const WorkItemStatus(this.wireValue);
  final String wireValue;

  static WorkItemStatus fromWire(Object? raw) {
    for (final s in WorkItemStatus.values) {
      if (s.wireValue == raw) return s;
    }
    return WorkItemStatus.inProgress;
  }
}

@immutable
class WorkItemCapabilities {
  const WorkItemCapabilities({
    this.canReplyToPrompt = false,
    this.supportsRequestId = false,
    this.supportsPlainComment = false,
    this.supportsSkippedQuestions = false,
    this.supportsWaitingStatus = false,
    this.supportsReadAttachments = false,
  });

  final bool canReplyToPrompt;
  final bool supportsRequestId;
  final bool supportsPlainComment;
  final bool supportsSkippedQuestions;
  final bool supportsWaitingStatus;
  final bool supportsReadAttachments;

  factory WorkItemCapabilities.fromJson(Map<String, Object?> json) =>
      WorkItemCapabilities(
        canReplyToPrompt: json['canReplyToPrompt'] == true,
        supportsRequestId: json['supportsRequestId'] == true,
        supportsPlainComment: json['supportsPlainComment'] == true,
        supportsSkippedQuestions: json['supportsSkippedQuestions'] == true,
        supportsWaitingStatus: json['supportsWaitingStatus'] == true,
        supportsReadAttachments: json['supportsReadAttachments'] == true,
      );

  Map<String, Object?> toJson() => {
        'canReplyToPrompt': canReplyToPrompt,
        'supportsRequestId': supportsRequestId,
        'supportsPlainComment': supportsPlainComment,
        'supportsSkippedQuestions': supportsSkippedQuestions,
        'supportsWaitingStatus': supportsWaitingStatus,
        'supportsReadAttachments': supportsReadAttachments,
      };
}

@immutable
class WorkItemActor {
  const WorkItemActor({required this.kind, this.id, this.name});

  final String kind; // agent | owner | system
  final String? id;
  final String? name;

  factory WorkItemActor.fromJson(Map<String, Object?> json) {
    final rawKind = json['kind'];
    final kind = (rawKind == 'agent' || rawKind == 'owner' || rawKind == 'system')
        ? rawKind as String
        : 'system';
    return WorkItemActor(
      kind: kind,
      id: _optString(json['id']),
      name: _optString(json['name']),
    );
  }
}

@immutable
class WorkItemDecisionOption {
  const WorkItemDecisionOption({
    required this.label,
    this.detail,
    this.recommended = false,
  });

  final String label;
  final String? detail;
  final bool recommended;

  static WorkItemDecisionOption? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final label = _optString(json?['label']);
    if (json == null || label == null) return null;
    return WorkItemDecisionOption(
      label: label,
      detail: _optString(json['detail']),
      recommended: json['recommended'] == true,
    );
  }

  Map<String, Object?> toJson() => {
        'label': label,
        if (detail != null) 'detail': detail,
        if (recommended) 'recommended': true,
      };
}

@immutable
class WorkItemDecisionQuestion {
  const WorkItemDecisionQuestion({
    required this.prompt,
    required this.options,
    this.multi = false,
  });

  final String prompt;
  final List<WorkItemDecisionOption> options;
  final bool multi;

  static WorkItemDecisionQuestion? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final prompt = _optString(json?['prompt']);
    if (json == null || prompt == null) return null;
    final rawOptions = json['options'];
    final options = <WorkItemDecisionOption>[];
    if (rawOptions is List<Object?>) {
      for (final o in rawOptions) {
        final parsed = WorkItemDecisionOption.tryFromJson(o);
        if (parsed != null) options.add(parsed);
      }
    }
    return WorkItemDecisionQuestion(
      prompt: prompt,
      options: options,
      multi: json['multi'] == true,
    );
  }

  Map<String, Object?> toJson() => {
        'prompt': prompt,
        'options': options.map((o) => o.toJson()).toList(growable: false),
        if (multi) 'multi': true,
      };
}

@immutable
class WorkItemDecisionPrompt {
  const WorkItemDecisionPrompt({
    required this.promptId,
    required this.questions,
    required this.createdAt,
    this.context,
    this.fallbackText,
  });

  final String promptId;
  final String? context;
  final List<WorkItemDecisionQuestion> questions;
  final String? fallbackText;
  final int createdAt;

  static WorkItemDecisionPrompt? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final promptId = _optString(json?['promptId']);
    if (json == null || promptId == null) return null;
    final rawQs = json['questions'];
    final questions = <WorkItemDecisionQuestion>[];
    if (rawQs is List<Object?>) {
      for (final q in rawQs) {
        final parsed = WorkItemDecisionQuestion.tryFromJson(q);
        if (parsed != null) questions.add(parsed);
      }
    }
    return WorkItemDecisionPrompt(
      promptId: promptId,
      context: _optString(json['context']),
      questions: questions,
      fallbackText: _optString(json['fallbackText']),
      createdAt: _reqInt(json['createdAt']),
    );
  }

  Map<String, Object?> toJson() => {
        'promptId': promptId,
        if (context != null) 'context': context,
        'questions': questions.map((q) => q.toJson()).toList(growable: false),
        if (fallbackText != null) 'fallbackText': fallbackText,
        'createdAt': createdAt,
      };
}

@immutable
class WorkItemAttachmentRef {
  const WorkItemAttachmentRef({
    required this.ref,
    required this.name,
    required this.kind,
    this.mimeType,
    this.bytes,
  });

  final String ref;
  final String name;
  final String kind; // text | image
  final String? mimeType;
  final int? bytes;

  static WorkItemAttachmentRef? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final ref = _optString(json?['ref']);
    final name = _optString(json?['name']);
    if (json == null || ref == null || name == null) return null;
    final kind = json['kind'] == 'image' ? 'image' : 'text';
    return WorkItemAttachmentRef(
      ref: ref,
      name: name,
      kind: kind,
      mimeType: _optString(json['mimeType']),
      bytes: _optInt(json['bytes']),
    );
  }
}

@immutable
class WorkItemLink {
  const WorkItemLink({
    required this.kind,
    required this.ref,
    this.title,
    this.status,
    this.subtitle,
    this.url,
    this.threadId,
    this.filePath,
  });

  final String kind; // worker | pr | url | file | automation
  final String ref;
  final String? title;
  final String? status;
  final String? subtitle;
  final String? url;
  final String? threadId;
  final String? filePath;

  static WorkItemLink? tryFromJson(Object? raw) {
    final json = _asStringMap(raw);
    final kind = _optString(json?['kind']);
    final ref = _optString(json?['ref']);
    if (json == null || kind == null || ref == null) return null;
    return WorkItemLink(
      kind: kind,
      ref: ref,
      title: _optString(json['title']),
      status: _optString(json['status']),
      subtitle: _optString(json['subtitle']),
      url: _optString(json['url']),
      threadId: _optString(json['threadId']),
      filePath: _optString(json['filePath']),
    );
  }
}
