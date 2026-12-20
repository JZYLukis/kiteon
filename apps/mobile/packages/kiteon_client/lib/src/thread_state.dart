import 'dart:convert';

import 'package:meta/meta.dart';

import 'activity_card_types.dart';
import 'protocol_types.dart';
import 'queue_and_async_types.dart';
import 'workspace_diff_types.dart';

enum TimelineEntryKind {
  segmentDivider,
  userMessage,
  assistantTurn,
  toolCall,
  interactionReceipt,
  activityCard,
  error,
}

const int _maxSubagentSteps = 40;
const int _maxToolOutputChars = 16384;
const int _maxAssistantTextChars = 512 * 1024;
const int _maxThoughtChars = 256 * 1024;
const int _maxRawInputFields = 24;
const int _maxRawInputFieldChars = 4096;

String _clipBounded(String value, int maxChars) {
  if (value.length <= maxChars) return value;
  var cut = maxChars;
  if (cut > 0) {
    final code = value.codeUnitAt(cut - 1);
    if (code >= 0xD800 && code <= 0xDBFF) cut -= 1;
  }
  return '${value.substring(0, cut)}\n…';
}

@immutable
class SubagentStepEntry {
  const SubagentStepEntry({
    required this.id,
    required this.kind,
    this.title,
    this.toolKind,
    this.status,
    this.text,
    this.ts,
  });

  final String id;
  final String kind; // 'thought' | 'message' | 'tool' | 'error'
  final String? title;
  final String? toolKind;
  final String? status;
  final String? text;
  final int? ts;

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind,
        if (title != null && title!.isNotEmpty) 'title': title,
        if (toolKind != null && toolKind!.isNotEmpty) 'toolKind': toolKind,
        if (status != null && status!.isNotEmpty) 'status': status,
        if (text != null && text!.isNotEmpty) 'text': text,
        if (ts != null) 'ts': ts,
      };

  static SubagentStepEntry? tryFromJson(Map<Object?, Object?> raw) {
    final id = raw['id'];
    final kind = raw['kind'];
    if (kind is! String || kind.isEmpty) return null;
    final cleanId =
        (id is String && id.isNotEmpty) ? id : 'step_${raw['ts'] ?? 0}';
    final title =
        raw['title'] is String && (raw['title']! as String).trim().isNotEmpty
            ? _clipBounded((raw['title']! as String).trim(), 240)
            : null;
    final toolKind = raw['toolKind'] is String &&
            (raw['toolKind']! as String).trim().isNotEmpty
        ? (raw['toolKind']! as String).trim()
        : null;
    final status =
        raw['status'] is String && (raw['status']! as String).trim().isNotEmpty
            ? (raw['status']! as String).trim()
            : null;
    final text =
        raw['text'] is String && (raw['text']! as String).trim().isNotEmpty
            ? _clipBounded(raw['text']! as String, 2000)
            : null;
    final ts = raw['ts'] is int ? raw['ts']! as int : null;
    return SubagentStepEntry(
      id: cleanId,
      kind: kind,
      title: title,
      toolKind: toolKind,
      status: status,
      text: text,
      ts: ts,
    );
  }
}

@immutable
class SubagentInfo {
  const SubagentInfo({
    this.id,
    this.parentSubagentId,
    this.agentType,
    this.title,
    this.description,
    this.subtitle,
    this.prompt,
    this.status,
    this.currentActivity,
    this.stepCount,
    this.steps = const [],
    this.result,
    this.startedAt,
    this.updatedAt,
    this.truncated = false,
  });

  final String? id;
  final String? parentSubagentId;
  final String? agentType;
  final String? title;
  final String? description;
  final String? subtitle;
  final String? prompt;
  final String? status;
  final String? currentActivity;
  final int? stepCount;
  final List<SubagentStepEntry> steps;
  final String? result;
  final int? startedAt;
  final int? updatedAt;
  final bool truncated;

  int get effectiveStepCount => stepCount ?? steps.length;

  bool get hasExpandableContent =>
      steps.isNotEmpty ||
      (prompt != null && prompt!.trim().isNotEmpty) ||
      (result != null && result!.trim().isNotEmpty) ||
      (subtitle != null && subtitle!.trim().isNotEmpty) ||
      (currentActivity != null && currentActivity!.trim().isNotEmpty);

  static bool _isTerminalStatus(String? value) {
    if (value == null || value.isEmpty) return false;
    return const {
      'completed',
      'done',
      'failed',
      'error',
      'cancelled',
      'canceled',
      'denied',
      'rejected'
    }.contains(value.trim().toLowerCase());
  }

  static List<SubagentStepEntry> _mergeStepLists(
    List<SubagentStepEntry> existing,
    List<SubagentStepEntry> incoming, {
    required bool incomingTruncated,
  }) {
    if (incoming.isEmpty) return existing;
    if (existing.isEmpty) return incoming;
    if (!incomingTruncated && incoming.length >= existing.length) {
      return incoming;
    }
    // Preserve fuller history when a compacted/partial tail snapshot arrives.
    final merged = List<SubagentStepEntry>.of(existing);
    final indexById = <String, int>{};
    for (var i = 0; i < merged.length; i++) {
      indexById[merged[i].id] = i;
    }
    for (final step in incoming) {
      final idx = indexById[step.id];
      if (idx != null) {
        merged[idx] = step;
      } else {
        indexById[step.id] = merged.length;
        merged.add(step);
      }
    }
    if (merged.length > _maxSubagentSteps) {
      return List.unmodifiable(
          merged.sublist(merged.length - _maxSubagentSteps));
    }
    return List.unmodifiable(merged);
  }

  SubagentInfo mergeWith(SubagentInfo incoming) {
    final mergedStepCount = () {
      final a = stepCount;
      final b = incoming.stepCount;
      if (a != null && b != null) return b >= a ? b : a;
      return b ?? a;
    }();
    final mergedSteps = _mergeStepLists(
      steps,
      incoming.steps,
      incomingTruncated: incoming.truncated,
    );
    final mergedStatus = () {
      if (incoming.status == null) return status;
      if (_isTerminalStatus(status) && !_isTerminalStatus(incoming.status)) {
        return status;
      }
      return incoming.status;
    }();
    return SubagentInfo(
      id: incoming.id ?? id,
      parentSubagentId: incoming.parentSubagentId ?? parentSubagentId,
      agentType: incoming.agentType ?? agentType,
      title: incoming.title ?? title,
      description: incoming.description ?? description,
      subtitle: incoming.subtitle ?? subtitle,
      prompt: incoming.prompt ?? prompt,
      status: mergedStatus,
      currentActivity: incoming.currentActivity ?? currentActivity,
      stepCount: mergedStepCount,
      steps: mergedSteps,
      result: incoming.result ?? result,
      startedAt: startedAt ?? incoming.startedAt,
      updatedAt: incoming.updatedAt ?? updatedAt,
      truncated:
          incoming.truncated && mergedSteps.length <= incoming.steps.length,
    );
  }

  Map<String, Object?> toJson() => {
        if (id != null && id!.isNotEmpty) 'id': id,
        if (parentSubagentId != null && parentSubagentId!.isNotEmpty)
          'parentSubagentId': parentSubagentId,
        if (agentType != null && agentType!.isNotEmpty) 'agentType': agentType,
        if (title != null && title!.isNotEmpty) 'title': title,
        if (description != null && description!.isNotEmpty)
          'description': description,
        if (subtitle != null && subtitle!.isNotEmpty) 'subtitle': subtitle,
        if (prompt != null && prompt!.isNotEmpty) 'prompt': prompt,
        if (status != null && status!.isNotEmpty) 'status': status,
        if (currentActivity != null && currentActivity!.isNotEmpty)
          'currentActivity': currentActivity,
        if (stepCount != null) 'stepCount': stepCount,
        if (steps.isNotEmpty)
          'steps': steps.map((s) => s.toJson()).toList(growable: false),
        if (result != null && result!.isNotEmpty) 'result': result,
        if (startedAt != null) 'startedAt': startedAt,
        if (updatedAt != null) 'updatedAt': updatedAt,
        if (truncated) 'truncated': true,
      };

  static SubagentInfo? tryFromJson(Object? rawObj) {
    if (rawObj is! Map<Object?, Object?>) return null;
    String? readStr(String key, int maxLen) {
      final v = rawObj[key];
      if (v is! String) return null;
      final t = v.trim();
      return t.isEmpty ? null : _clipBounded(t, maxLen);
    }

    final rawSteps = rawObj['steps'];
    final parsedSteps = <SubagentStepEntry>[];
    if (rawSteps is List) {
      final start = rawSteps.length > _maxSubagentSteps
          ? rawSteps.length - _maxSubagentSteps
          : 0;
      for (var i = start; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<Object?, Object?>) {
          final step = SubagentStepEntry.tryFromJson(item);
          if (step != null) parsedSteps.add(step);
        }
      }
    }

    final stepCount =
        rawObj['stepCount'] is int ? rawObj['stepCount']! as int : null;
    final info = SubagentInfo(
      id: readStr('id', 120),
      parentSubagentId: readStr('parentSubagentId', 120),
      agentType: readStr('agentType', 80),
      title: readStr('title', 160),
      description: readStr('description', 240),
      subtitle: readStr('subtitle', 200),
      prompt: readStr('prompt', 4000),
      status: readStr('status', 40),
      currentActivity: readStr('currentActivity', 200),
      stepCount: stepCount != null && stepCount >= 0 ? stepCount : null,
      steps: List.unmodifiable(parsedSteps),
      result: readStr('result', 6000),
      startedAt:
          rawObj['startedAt'] is int ? rawObj['startedAt']! as int : null,
      updatedAt:
          rawObj['updatedAt'] is int ? rawObj['updatedAt']! as int : null,
      truncated: rawObj['truncated'] == true,
    );
    if (info.id == null &&
        info.agentType == null &&
        info.title == null &&
        info.description == null &&
        info.subtitle == null &&
        info.prompt == null &&
        info.currentActivity == null &&
        info.steps.isEmpty &&
        info.result == null &&
        info.stepCount == null) {
      return null;
    }
    return info;
  }
}

@immutable
class TimelineEntry {
  const TimelineEntry({
    required this.id,
    required this.seq,
    required this.kind,
    this.text = '',
    this.thought = '',
    this.title,
    this.toolName,
    this.status,
    this.toolKind,
    this.locations = const [],
    this.diffs = const [],
    this.rawInput,
    this.rawOutput,
    this.subagent,
    this.attachments = const [],
    this.engineId,
    this.previousEngineId,
    this.isHandoff = false,
    this.handoffContextIncluded = false,
    this.handoffPreview,
    this.recovered = false,
    this.stopReason,
    this.ts,
    this.thoughtEndedAt,
    this.completedAt,
    this.receiptDevice,
    this.receiptState,
    this.receiptInteractionType,
    this.activityCard,
  });

  final String id;
  final int seq;
  final TimelineEntryKind kind;
  final String text;
  final String thought;
  final String? title;
  final String? toolName;
  final String? status;
  final String? toolKind;
  final List<String> locations;
  final List<DiffContent> diffs;
  final Map<String, Object?>? rawInput;
  final String? rawOutput;
  final SubagentInfo? subagent;
  final List<PromptAttachmentSummary> attachments;
  final String? engineId;
  final String? previousEngineId;
  final bool isHandoff;
  final bool handoffContextIncluded;
  final String? handoffPreview;
  final bool recovered;
  final String? stopReason;
  final int? ts;
  final int? thoughtEndedAt;
  final int? completedAt;
  final PermissionResolvedDevice? receiptDevice;
  final String? receiptState; // resolved | cancelled
  final String? receiptInteractionType; // permission | question | plan | mode
  final ActivityCardPayload? activityCard;

  TimelineEntry copyWith({
    String? id,
    String? text,
    String? thought,
    String? title,
    String? toolName,
    String? status,
    String? toolKind,
    List<String>? locations,
    List<DiffContent>? diffs,
    Map<String, Object?>? rawInput,
    String? rawOutput,
    SubagentInfo? subagent,
    List<PromptAttachmentSummary>? attachments,
    bool? recovered,
    String? stopReason,
    int? ts,
    int? thoughtEndedAt,
    int? completedAt,
    ActivityCardPayload? activityCard,
  }) {
    return TimelineEntry(
      id: id ?? this.id,
      seq: seq,
      kind: kind,
      text: text ?? this.text,
      thought: thought ?? this.thought,
      title: title ?? this.title,
      toolName: toolName ?? this.toolName,
      status: status ?? this.status,
      toolKind: toolKind ?? this.toolKind,
      locations: locations ?? this.locations,
      diffs: diffs ?? this.diffs,
      rawInput: rawInput ?? this.rawInput,
      rawOutput: rawOutput ?? this.rawOutput,
      subagent: subagent ?? this.subagent,
      attachments: attachments ?? this.attachments,
      engineId: engineId,
      previousEngineId: previousEngineId,
      isHandoff: isHandoff,
      handoffContextIncluded: handoffContextIncluded,
      handoffPreview: handoffPreview,
      recovered: recovered ?? this.recovered,
      stopReason: stopReason ?? this.stopReason,
      ts: ts ?? this.ts,
      thoughtEndedAt: thoughtEndedAt ?? this.thoughtEndedAt,
      completedAt: completedAt ?? this.completedAt,
      receiptDevice: receiptDevice,
      receiptState: receiptState,
      receiptInteractionType: receiptInteractionType,
      activityCard: activityCard ?? this.activityCard,
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'seq': seq,
        'kind': kind.name,
        if (text.isNotEmpty) 'text': text,
        if (thought.isNotEmpty) 'thought': thought,
        if (title != null) 'title': title,
        if (toolName != null) 'toolName': toolName,
        if (status != null) 'status': status,
        if (toolKind != null) 'toolKind': toolKind,
        if (locations.isNotEmpty) 'locations': locations,
        if (diffs.isNotEmpty)
          'diffs': diffs.map((d) => d.toJson()).toList(growable: false),
        if (rawInput != null && rawInput!.isNotEmpty) 'rawInput': rawInput,
        if (rawOutput != null && rawOutput!.isNotEmpty) 'rawOutput': rawOutput,
        if (subagent != null) 'subagent': subagent!.toJson(),
        if (attachments.isNotEmpty)
          'attachments':
              attachments.map((a) => a.toJson()).toList(growable: false),
        if (engineId != null) 'engineId': engineId,
        if (previousEngineId != null) 'previousEngineId': previousEngineId,
        if (isHandoff) 'isHandoff': true,
        if (handoffContextIncluded) 'handoffContextIncluded': true,
        if (handoffPreview != null) 'handoffPreview': handoffPreview,
        if (recovered) 'recovered': true,
        if (stopReason != null) 'stopReason': stopReason,
        if (ts != null) 'ts': ts,
        if (thoughtEndedAt != null) 'thoughtEndedAt': thoughtEndedAt,
        if (completedAt != null) 'completedAt': completedAt,
        if (receiptDevice != null) 'receiptDevice': receiptDevice!.toJson(),
        if (receiptState != null) 'receiptState': receiptState,
        if (receiptInteractionType != null)
          'receiptInteractionType': receiptInteractionType,
        if (activityCard != null) 'activityCard': activityCard!.toJson(),
      };

  static TimelineEntry? tryFromJson(Map<String, Object?> json) {
    final id = json['id'];
    final seq = json['seq'];
    final kindName = json['kind'];
    if (id is! String || id.isEmpty || seq is! int || kindName is! String) {
      return null;
    }
    TimelineEntryKind? kind;
    for (final k in TimelineEntryKind.values) {
      if (k.name == kindName) {
        kind = k;
        break;
      }
    }
    if (kind == null) return null;
    final rawLocations = json['locations'];
    final rawDiffs = json['diffs'];
    final rawAttachments = json['attachments'];
    return TimelineEntry(
      id: id,
      seq: seq,
      kind: kind,
      text: json['text'] is String ? json['text']! as String : '',
      thought: json['thought'] is String ? json['thought']! as String : '',
      title: json['title'] is String ? json['title']! as String : null,
      toolName: json['toolName'] is String ? json['toolName']! as String : null,
      status: json['status'] is String ? json['status']! as String : null,
      toolKind: json['toolKind'] is String ? json['toolKind']! as String : null,
      locations: rawLocations is List
          ? rawLocations.whereType<String>().toList(growable: false)
          : const [],
      diffs: rawDiffs is List
          ? rawDiffs
              .whereType<Map<Object?, Object?>>()
              .map((m) {
                try {
                  return DiffContent.fromJson(
                      m.map((k, v) => MapEntry(k.toString(), v)));
                } on FormatException {
                  return null;
                }
              })
              .whereType<DiffContent>()
              .toList(growable: false)
          : const [],
      rawInput: _parseRawInputSafely(json['rawInput']),
      rawOutput: _parseRawOutputSafely(json['rawOutput']),
      subagent: SubagentInfo.tryFromJson(json['subagent']),
      attachments: rawAttachments is List
          ? rawAttachments
              .whereType<Map<Object?, Object?>>()
              .map((m) => PromptAttachmentSummary.fromJson(
                  m.map((k, v) => MapEntry(k.toString(), v))))
              .toList(growable: false)
          : const [],
      engineId: json['engineId'] is String ? json['engineId']! as String : null,
      previousEngineId: json['previousEngineId'] is String
          ? json['previousEngineId']! as String
          : null,
      isHandoff: json['isHandoff'] == true,
      handoffContextIncluded: json['handoffContextIncluded'] == true,
      handoffPreview: json['handoffPreview'] is String
          ? json['handoffPreview']! as String
          : null,
      recovered: json['recovered'] == true,
      stopReason:
          json['stopReason'] is String ? json['stopReason']! as String : null,
      ts: json['ts'] is int ? json['ts']! as int : null,
      thoughtEndedAt:
          json['thoughtEndedAt'] is int ? json['thoughtEndedAt']! as int : null,
      completedAt:
          json['completedAt'] is int ? json['completedAt']! as int : null,
      receiptDevice: PermissionResolvedDevice.tryFromJson(json['receiptDevice']),
      receiptState: json['receiptState'] is String
          ? json['receiptState']! as String
          : null,
      receiptInteractionType: json['receiptInteractionType'] is String
          ? json['receiptInteractionType']! as String
          : null,
      activityCard: ActivityCardPayload.tryFromJson(json['activityCard']),
    );
  }
}

/// Pure-Dart monotonic `seq` reducer that builds a deduplicated timeline,
/// tracks active pending permissions, and preserves `lastSeq` across reconnects.
class ThreadTimelineState {
  ThreadTimelineState({required this.threadId});

  final String threadId;
  int _lastSeq = 0;
  int _earliestLoadedSeq = 0;
  int _revision = 0;
  int _resetGeneration = 0;
  String? _syncEpoch;
  String? _activeSegmentId;
  bool _hasOlderHistory = false;
  String? _olderHistoryCursor;
  String _status = 'idle';
  String _title = '';
  SessionConfigSnapshot _config = const SessionConfigSnapshot();
  ServerQueueSnapshot? _serverQueue;
  AsyncQuestionNotice? _asyncQuestion;
  final List<TimelineEntry> _entries = [];
  final Map<String, PendingPermission> _pendingPermissions = {};
  final Map<String, int> _toolIndexById = {};
  final Map<String, int> _subagentIndexById = {};
  int? _activeAssistantIndex;
  bool _isCachedPreview = false;
  bool _canResumeIncremental = false;
  int _cachedEntriesRev = -1;
  List<TimelineEntry> _cachedEntries = const [];
  int _cachedPermsRev = -1;
  List<PendingPermission> _cachedPerms = const [];

  int get lastSeq => _lastSeq;
  int get earliestLoadedSeq => _earliestLoadedSeq;
  int get revision => _revision;
  int get resetGeneration => _resetGeneration;
  String? get syncEpoch => _syncEpoch;
  String? get activeSegmentId => _activeSegmentId;
  bool get hasOlderHistory => _hasOlderHistory;
  String? get olderHistoryCursor => _olderHistoryCursor;
  String get status => _status;
  String get title => _title;
  SessionConfigSnapshot get config => _config;
  ServerQueueSnapshot? get serverQueue => _serverQueue;
  AsyncQuestionNotice? get asyncQuestion => _asyncQuestion;
  bool get isCachedPreview => _isCachedPreview;
  bool get canResumeIncremental => _canResumeIncremental;
  int get entryCount => _entries.length;
  List<TimelineEntry> get entries {
    if (_cachedEntriesRev != _revision) {
      _cachedEntries = List<TimelineEntry>.unmodifiable(_entries);
      _cachedEntriesRev = _revision;
    }
    return _cachedEntries;
  }

  List<PendingPermission> get pendingPermissions {
    if (_cachedPermsRev != _revision) {
      _cachedPerms =
          List<PendingPermission>.unmodifiable(_pendingPermissions.values);
      _cachedPermsRev = _revision;
    }
    return _cachedPerms;
  }

  /// Updates the cached/live timeline title when a thread summary rename
  /// arrives out-of-band (e.g., via `thread_updated` while unsubscribed).
  void updateTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isNotEmpty) {
      _title = trimmed;
    }
  }

  /// Hydrates a read-only offline SWR preview snapshot.
  ///
  /// When [canResumeIncremental] is `true` with a valid [lastSeq] and
  /// [syncEpoch], live [applySyncBatch] will preserve cached entries and apply
  /// only incremental delta events whenever the host confirms the same
  /// `syncEpoch` with `fullReset == false`.
  void hydrateCachedPreview({
    required String title,
    required SessionConfigSnapshot config,
    required List<TimelineEntry> entries,
    int lastSeq = 0,
    String? syncEpoch,
    String? activeSegmentId,
    bool canResumeIncremental = false,
  }) {
    if (!_isCachedPreview &&
        (_entries.isNotEmpty || _syncEpoch != null || _lastSeq > 0)) {
      return;
    }
    final cleanEpoch = syncEpoch?.trim();
    final cleanSegId = activeSegmentId?.trim();
    final validIncremental = canResumeIncremental &&
        lastSeq > 0 &&
        cleanEpoch != null &&
        cleanEpoch.isNotEmpty;

    _isCachedPreview = true;
    _canResumeIncremental = validIncremental;
    _lastSeq = validIncremental ? lastSeq : 0;
    _earliestLoadedSeq = entries.isNotEmpty ? entries.first.seq : 0;
    _revision += 1;
    _resetGeneration += 1;
    _syncEpoch = validIncremental ? cleanEpoch : null;
    _hasOlderHistory = false;
    _olderHistoryCursor = null;
    _activeSegmentId =
        (cleanSegId != null && cleanSegId.isNotEmpty) ? cleanSegId : null;
    _status = 'idle';
    _title = title;
    _config = config;
    _entries
      ..clear()
      ..addAll(entries);
    _pendingPermissions.clear();
    _serverQueue = null;
    _asyncQuestion = null;
    _toolIndexById.clear();
    _subagentIndexById.clear();
    _activeAssistantIndex = null;

    if (validIncremental && _activeSegmentId != null) {
      var segStartIdx = 0;
      for (var i = _entries.length - 1; i >= 0; i--) {
        if (_entries[i].kind == TimelineEntryKind.segmentDivider) {
          segStartIdx = i + 1;
          break;
        }
      }
      for (var i = segStartIdx; i < _entries.length; i++) {
        final e = _entries[i];
        if (e.kind == TimelineEntryKind.toolCall) {
          _toolIndexById['$_activeSegmentId::${e.id}'] = i;
          final subId = e.subagent?.id;
          if (subId != null && subId.isNotEmpty) {
            _subagentIndexById['$_activeSegmentId::sub::$subId'] = i;
          }
        }
      }
    }
  }

  Map<String, Object?> toCacheJson({int maxEntries = 400}) {
    final slice = _entries.length > maxEntries
        ? _entries.sublist(_entries.length - maxEntries)
        : _entries;
    final persistIncremental = _lastSeq > 0 &&
        _syncEpoch != null &&
        _syncEpoch!.isNotEmpty &&
        (!_isCachedPreview || _canResumeIncremental);
    return {
      'threadId': threadId,
      'title': _title,
      'config': _config.toJson(),
      if (persistIncremental) 'lastSeq': _lastSeq,
      if (persistIncremental) 'syncEpoch': _syncEpoch,
      if (persistIncremental &&
          _activeSegmentId != null &&
          _activeSegmentId!.isNotEmpty)
        'activeSegmentId': _activeSegmentId,
      if (persistIncremental)
        'savedStatus': _isCachedPreview ? 'idle' : _status,
      'historyComplete': !_hasOlderHistory && slice.length == _entries.length,
      'entries': slice.map((e) => e.toJson()).toList(growable: false),
    };
  }

  void applySyncBatch(SyncBatch batch) {
    if (batch.threadId != threadId || batch.historyError != null) return;
    final batchEpoch = batch.syncEpoch?.trim();
    final hasBatchEpoch = batchEpoch != null && batchEpoch.isNotEmpty;
    final epochMatched =
        hasBatchEpoch && _syncEpoch != null && _syncEpoch == batchEpoch;

    final hasSyncedState =
        _entries.isNotEmpty || _lastSeq > 0 || _hasOlderHistory;
    final bool shouldReset;
    if (_isCachedPreview) {
      shouldReset = !_canResumeIncremental ||
          batch.fullReset ||
          !epochMatched ||
          batch.hasOlder;
    } else {
      shouldReset = batch.fullReset ||
          (hasBatchEpoch && _syncEpoch != null && _syncEpoch != batchEpoch) ||
          (hasSyncedState && batch.hasOlder);
    }

    final hadSyncedStateBefore = !shouldReset && hasSyncedState;
    _isCachedPreview = false;
    _canResumeIncremental = false;
    if (shouldReset) {
      _resetGeneration += 1;
      _lastSeq = 0;
      _earliestLoadedSeq = 0;
      _hasOlderHistory = false;
      _olderHistoryCursor = null;
      _entries.clear();
      _toolIndexById.clear();
      _subagentIndexById.clear();
      _activeAssistantIndex = null;
      _serverQueue = null;
      _asyncQuestion = null;
    }
    if (hasBatchEpoch) {
      _syncEpoch = batchEpoch;
    } else if (shouldReset) {
      _syncEpoch = null;
    }
    if (batch.thread.activeSegmentId.isNotEmpty) {
      _activeSegmentId = batch.thread.activeSegmentId;
    }

    for (final event in batch.events) {
      applyEvent(event);
    }
    if (batch.latestSeq > _lastSeq) {
      _lastSeq = batch.latestSeq;
    }
    final cleanBatchCursor = batch.historyCursor?.trim();
    final batchHasLoadableOlder =
        batch.hasOlder && cleanBatchCursor != null && cleanBatchCursor.isNotEmpty;
    if (!hadSyncedStateBefore) {
      _hasOlderHistory = batchHasLoadableOlder;
      _olderHistoryCursor = batchHasLoadableOlder ? cleanBatchCursor : null;
    }

    // Apply authoritative snapshot fields AFTER replaying events so historical
    // permission_request/error events from before a restart never overwrite live daemon state.
    _status = batch.thread.status;
    _title = batch.thread.title;
    _config = batch.config;
    _pendingPermissions
      ..clear()
      ..addEntries(
          batch.pendingPermissions.map((p) => MapEntry(p.requestId, p)));
    if (batch.hasServerQueue || shouldReset) {
      _serverQueue = batch.serverQueue;
    }
    if (batch.hasAsyncQuestion || shouldReset) {
      _asyncQuestion = batch.asyncQuestion;
    }
    _revision += 1;
  }

  /// Prepends a page of older history returned by `get_thread_history` ahead of
  /// the currently loaded tail without disturbing newer live events or indices.
  ///
  /// Returns `true` if the page was accepted (including empty pages that advance
  /// the cursor), or `false` if the thread/epoch did not match.
  bool prependOlderHistoryPage(ThreadHistoryPage page) {
    if (page.threadId != threadId || _isCachedPreview) return false;
    final pageEpoch = page.syncEpoch?.trim();
    if (pageEpoch != null &&
        pageEpoch.isNotEmpty &&
        _syncEpoch != null &&
        _syncEpoch != pageEpoch) {
      return false;
    }

    final cutoff = _earliestLoadedSeq > 0
        ? _earliestLoadedSeq
        : (_entries.isNotEmpty ? _entries.first.seq : 0);
    final olderEvents = page.events
        .where((e) =>
            e.threadId == threadId &&
            e.seq > 0 &&
            (cutoff == 0 || e.seq < cutoff))
        .toList()
      ..sort((a, b) => a.seq.compareTo(b.seq));

    if (olderEvents.isNotEmpty) {
      final minSeq = olderEvents.first.seq;
      if (_earliestLoadedSeq == 0 || minSeq < _earliestLoadedSeq) {
        _earliestLoadedSeq = minSeq;
      }

      // Replay the older slice in an isolated timeline state so tool updates,
      // thoughts, and assistant chunks within the page coalesce identically.
      final temp = ThreadTimelineState(threadId: threadId);
      for (final ev in olderEvents) {
        temp.applyEvent(ev);
      }
      final olderEntries = List<TimelineEntry>.of(temp._entries);
      final wasEmptyTail = _entries.isEmpty;
      final mergedTailIndices = <int>{};

      if (olderEntries.isNotEmpty && _entries.isNotEmpty) {
        // Merge a split assistant turn across the page boundary only when the
        // older page ended mid-turn (still active) and no divider/user/tool
        // event separates it from the tail's leading assistant turn.
        if (temp._activeAssistantIndex == olderEntries.length - 1 &&
            olderEntries.last.kind == TimelineEntryKind.assistantTurn &&
            _entries.first.kind == TimelineEntryKind.assistantTurn) {
          final oldTurn = olderEntries.removeLast();
          final curTurn = _entries.first;
          _entries[0] = curTurn.copyWith(
            thought: _clipBounded(
                '${oldTurn.thought}${curTurn.thought}', _maxThoughtChars),
            text: _clipBounded(
                '${oldTurn.text}${curTurn.text}', _maxAssistantTextChars),
            thoughtEndedAt: curTurn.thoughtEndedAt ??
                oldTurn.thoughtEndedAt ??
                (oldTurn.thought.isNotEmpty && curTurn.text.isNotEmpty
                    ? (curTurn.ts ?? curTurn.completedAt)
                    : null),
            completedAt: curTurn.completedAt ?? oldTurn.completedAt,
            ts: oldTurn.ts ?? curTurn.ts,
          );
        } else if (temp._activeAssistantIndex == olderEntries.length - 1 &&
            olderEntries.last.kind == TimelineEntryKind.assistantTurn &&
            _entries.first.kind == TimelineEntryKind.toolCall) {
          final oldTurn = olderEntries.last;
          String? tailStopReason;
          int? tailCompletedAt;
          var hitNextTurnBoundary = false;
          TimelineEntry? lastTurnEntry;
          for (final tailEntry in _entries) {
            if (tailEntry.kind == TimelineEntryKind.userMessage ||
                tailEntry.kind == TimelineEntryKind.segmentDivider) {
              hitNextTurnBoundary = true;
              break;
            }
            lastTurnEntry = tailEntry;
            if (tailEntry.kind == TimelineEntryKind.assistantTurn &&
                tailEntry.stopReason != null) {
              tailStopReason = tailEntry.stopReason;
              tailCompletedAt = tailEntry.completedAt ?? tailEntry.ts;
              break;
            }
            if (tailEntry.kind == TimelineEntryKind.error) {
              tailStopReason = 'error';
              tailCompletedAt = tailEntry.completedAt ?? tailEntry.ts;
              break;
            }
          }
          if (tailStopReason == null) {
            if (hitNextTurnBoundary || _status == 'idle') {
              tailStopReason = 'end_turn';
              tailCompletedAt =
                  lastTurnEntry?.completedAt ?? lastTurnEntry?.ts;
            } else if (_status == 'error') {
              tailStopReason = 'error';
              tailCompletedAt =
                  lastTurnEntry?.completedAt ?? lastTurnEntry?.ts;
            }
          }
          final stampedThoughtEnd =
              (oldTurn.thought.isNotEmpty && oldTurn.thoughtEndedAt == null)
                  ? (_entries.first.ts ?? tailCompletedAt)
                  : null;
          if (stampedThoughtEnd != null ||
              (oldTurn.stopReason == null && tailStopReason != null)) {
            olderEntries[olderEntries.length - 1] = oldTurn.copyWith(
              thoughtEndedAt: stampedThoughtEnd,
              stopReason: oldTurn.stopReason ?? tailStopReason,
              completedAt: oldTurn.completedAt ?? tailCompletedAt,
            );
          }
        }

        // Deduplicate tool calls whose initial tool_call fell in the older page
        // while a newer tool_call_update already created an entry in the tail.
        final tailToolIdxById = <String, int>{};
        final tailToolIdxBySubagentId = <String, int>{};
        for (var i = 0; i < _entries.length; i++) {
          final e = _entries[i];
          if (e.kind == TimelineEntryKind.segmentDivider) break;
          if (e.kind == TimelineEntryKind.toolCall) {
            if (e.id.isNotEmpty) {
              tailToolIdxById.putIfAbsent(e.id, () => i);
            }
            final subId = e.subagent?.id;
            if (subId != null && subId.isNotEmpty) {
              tailToolIdxBySubagentId.putIfAbsent(subId, () => i);
            }
          }
        }
        if (tailToolIdxById.isNotEmpty || tailToolIdxBySubagentId.isNotEmpty) {
          var lastOldSegIdx = 0;
          for (var i = olderEntries.length - 1; i >= 0; i--) {
            if (olderEntries[i].kind == TimelineEntryKind.segmentDivider) {
              lastOldSegIdx = i + 1;
              break;
            }
          }
          for (var i = olderEntries.length - 1; i >= lastOldSegIdx; i--) {
            final oldE = olderEntries[i];
            if (oldE.kind != TimelineEntryKind.toolCall) continue;
            final oldSubId = oldE.subagent?.id;
            final tailIdx =
                (oldE.id.isNotEmpty ? tailToolIdxById[oldE.id] : null) ??
                    (oldSubId != null && oldSubId.isNotEmpty
                        ? tailToolIdxBySubagentId[oldSubId]
                        : null);
            if (tailIdx == null) continue;
            final cur = _entries[tailIdx];
            final effToolName =
                (cur.toolName != null && cur.toolName!.isNotEmpty)
                    ? cur.toolName
                    : oldE.toolName;
            final effKind = _mergeToolKind(
              oldE.toolKind,
              cur.toolKind,
              cur.subagent != null || oldE.subagent != null,
            );
            final nextTitle = _selectRicherToolTitle(
              oldE.title,
              cur.title,
              toolName: effToolName,
            );
            final upgradedId = oldE.id.startsWith('subagent_') &&
                    !cur.id.startsWith('subagent_')
                ? cur.id
                : (cur.id.startsWith('subagent_') &&
                        !oldE.id.startsWith('subagent_')
                    ? oldE.id
                    : cur.id);
            final nextStatus = _isTerminalToolStatus(oldE.status) &&
                    !_isTerminalToolStatus(cur.status)
                ? oldE.status
                : cur.status;
            final effRawInput = cur.rawInput ?? oldE.rawInput;
            final effRawOutput =
                (cur.rawOutput != null && cur.rawOutput!.isNotEmpty)
                    ? cur.rawOutput
                    : oldE.rawOutput;
            final effCompletedAt = cur.completedAt ?? oldE.completedAt;
            SubagentInfo? mergedSubagent;
            if (cur.subagent != null && oldE.subagent != null) {
              mergedSubagent = oldE.subagent!.mergeWith(cur.subagent!);
            } else if (oldE.subagent != null) {
              final tailSynth = _synthesizeSubagentInfo(
                    toolKind: effKind,
                    toolName: effToolName,
                    title: cur.title,
                    status: nextStatus,
                    rawInput: cur.rawInput,
                    rawOutput: cur.rawOutput,
                    ts: effCompletedAt ?? cur.ts ?? oldE.ts ?? 0,
                  ) ??
                  SubagentInfo(
                    id: oldE.subagent!.id,
                    status: nextStatus,
                    result: (cur.rawOutput != null &&
                            cur.rawOutput!.trim().isNotEmpty)
                        ? _clipBounded(cur.rawOutput!, 6000)
                        : null,
                    updatedAt: effCompletedAt ?? cur.ts,
                  );
              mergedSubagent = oldE.subagent!.mergeWith(tailSynth);
            } else {
              mergedSubagent = cur.subagent;
            }
            _entries[tailIdx] = cur.copyWith(
              id: upgradedId,
              title: nextTitle,
              toolName: effToolName,
              status: nextStatus,
              toolKind: effKind,
              rawInput: effRawInput,
              locations:
                  cur.locations.isNotEmpty ? cur.locations : oldE.locations,
              diffs: cur.diffs.isNotEmpty ? cur.diffs : oldE.diffs,
              rawOutput: effRawOutput,
              text: cur.text.isNotEmpty ? cur.text : oldE.text,
              completedAt: effCompletedAt,
              subagent: mergedSubagent,
              ts: oldE.ts ?? cur.ts,
            );
            mergedTailIndices.add(tailIdx);
            olderEntries.removeAt(i);
          }
        }
      }

      final shift = olderEntries.length;
      if (olderEntries.isNotEmpty) {
        _entries.insertAll(0, olderEntries);
        for (final key in _toolIndexById.keys.toList(growable: false)) {
          _toolIndexById[key] = _toolIndexById[key]! + shift;
        }
        for (final key in _subagentIndexById.keys.toList(growable: false)) {
          _subagentIndexById[key] = _subagentIndexById[key]! + shift;
        }
        if (_activeAssistantIndex != null) {
          _activeAssistantIndex = _activeAssistantIndex! + shift;
        } else if (wasEmptyTail &&
            _status == 'running' &&
            temp._activeAssistantIndex != null) {
          _activeAssistantIndex = temp._activeAssistantIndex;
        }
        // Index prepended tool calls belonging to the active segment if no divider separates them.
        if (_activeSegmentId != null) {
          final hasDividerAfterPrepend = _entries
              .sublist(shift)
              .any((e) => e.kind == TimelineEntryKind.segmentDivider);
          if (!hasDividerAfterPrepend) {
            var segStart = 0;
            for (var i = shift - 1; i >= 0; i--) {
              if (_entries[i].kind == TimelineEntryKind.segmentDivider) {
                segStart = i + 1;
                break;
              }
            }
            for (var i = segStart; i < shift; i++) {
              final e = _entries[i];
              if (e.kind == TimelineEntryKind.toolCall) {
                _toolIndexById.putIfAbsent('$_activeSegmentId::${e.id}', () => i);
                final subId = e.subagent?.id;
                if (subId != null && subId.isNotEmpty) {
                  _subagentIndexById.putIfAbsent(
                      '$_activeSegmentId::sub::$subId', () => i);
                }
              }
            }
          }
        }
      }

      if (_activeSegmentId != null && mergedTailIndices.isNotEmpty) {
        for (final rawTailIdx in mergedTailIndices) {
          final idx = rawTailIdx + shift;
          if (idx < 0 || idx >= _entries.length) continue;
          final hasDividerAfter = _entries
              .sublist(idx + 1)
              .any((e) => e.kind == TimelineEntryKind.segmentDivider);
          if (hasDividerAfter) continue;
          final e = _entries[idx];
          if (e.kind == TimelineEntryKind.toolCall) {
            if (e.id.isNotEmpty) {
              _toolIndexById['$_activeSegmentId::${e.id}'] = idx;
            }
            final subId = e.subagent?.id;
            if (subId != null && subId.isNotEmpty) {
              _subagentIndexById['$_activeSegmentId::sub::$subId'] = idx;
            }
          }
        }
      }
    }

    final nextCursor = page.nextCursor?.trim();
    _hasOlderHistory =
        page.hasOlder && nextCursor != null && nextCursor.isNotEmpty;
    _olderHistoryCursor = _hasOlderHistory ? nextCursor : null;
    _revision += 1;
    return true;
  }

  /// Applies a single event strictly once (`event.seq > lastSeq`).
  /// Malformed payloads are ignored safely without corrupting `_lastSeq` or crashing stream listeners.
  /// Returns `true` if applied, `false` if duplicate/stale, for another thread, or malformed.
  bool applyEvent(EventRecord event) {
    final applied = _applyEventCore(event);
    if (applied) {
      if (event.seq > 0 &&
          (_earliestLoadedSeq == 0 || event.seq < _earliestLoadedSeq)) {
        _earliestLoadedSeq = event.seq;
      }
      _revision += 1;
    }
    return applied;
  }

  static bool _isTerminalToolStatus(String? status) {
    if (status == null || status.isEmpty) return false;
    return const {
      'completed',
      'done',
      'failed',
      'error',
      'cancelled',
      'canceled',
      'denied',
      'rejected',
    }.contains(status.toLowerCase());
  }

  bool _applyEventCore(EventRecord event) {
    if (event.threadId != threadId) return false;
    if (_isCachedPreview) return false;
    if (event.seq <= _lastSeq) return false;
    if (event.segmentId.isNotEmpty) {
      _activeSegmentId = event.segmentId;
    }

    final p = event.payload;
    switch (event.kind) {
      case 'segment_started':
        _lastSeq = event.seq;
        _activeAssistantIndex = null;
        _toolIndexById.clear();
        _subagentIndexById.clear();
        final isHandoff = p['handoff'] == true;
        final recovered = p['recovered'] == true;
        if (isHandoff) {
          _pendingPermissions.clear();
          _serverQueue = null;
          _asyncQuestion = null;
          _config = const SessionConfigSnapshot();
          _status = 'idle';
        } else if (recovered && _status == 'error') {
          _status = 'idle';
        }
        _entries.add(TimelineEntry(
          id: 'seg_${event.seq}',
          seq: event.seq,
          kind: TimelineEntryKind.segmentDivider,
          engineId: p['engineId'] is String ? p['engineId']! as String : null,
          previousEngineId: p['previousEngineId'] is String
              ? p['previousEngineId']! as String
              : null,
          isHandoff: isHandoff,
          handoffContextIncluded: p['handoffContextIncluded'] == true,
          handoffPreview: p['handoffPreview'] is String
              ? p['handoffPreview']! as String
              : null,
          recovered: recovered,
          ts: event.ts,
        ));
        return true;

      case 'user_message':
        _lastSeq = event.seq;
        _activeAssistantIndex = null;
        _status = 'running';
        final rawAtts = p['attachments'];
        final attachments = rawAtts is List
            ? rawAtts
                .whereType<Map<Object?, Object?>>()
                .map((m) => PromptAttachmentSummary.fromJson(
                    m.map((k, v) => MapEntry(k.toString(), v))))
                .toList(growable: false)
            : const <PromptAttachmentSummary>[];
        _entries.add(TimelineEntry(
          id: 'usr_${event.seq}',
          seq: event.seq,
          kind: TimelineEntryKind.userMessage,
          text: p['text'] is String ? p['text']! as String : '',
          attachments: attachments,
          ts: event.ts,
        ));
        return true;

      case 'thought_chunk':
        _lastSeq = event.seq;
        final chunk = p['text'] is String ? p['text']! as String : '';
        if (chunk.isNotEmpty) {
          final idx = _ensureAssistantEntry(event.seq, ts: event.ts);
          final cur = _entries[idx];
          if (cur.thought.length <= _maxThoughtChars) {
            _entries[idx] = cur.copyWith(
              thought: _clipBounded(cur.thought + chunk, _maxThoughtChars),
            );
          }
        }
        return true;

      case 'message_chunk':
        _lastSeq = event.seq;
        final chunk = p['text'] is String ? p['text']! as String : '';
        if (chunk.isNotEmpty) {
          final idx = _ensureAssistantEntry(event.seq, ts: event.ts);
          final cur = _entries[idx];
          final nextText = cur.text.length <= _maxAssistantTextChars
              ? _clipBounded(cur.text + chunk, _maxAssistantTextChars)
              : cur.text;
          _entries[idx] = cur.copyWith(
            text: nextText,
            thoughtEndedAt:
                (cur.thought.isNotEmpty && cur.thoughtEndedAt == null)
                    ? event.ts
                    : null,
          );
        }
        return true;

      case 'tool_call':
      case 'tool_call_update':
        final rawToolId = p['toolCallId'];
        final toolId = (rawToolId is String && rawToolId.isNotEmpty)
            ? rawToolId
            : 'tc_${event.seq}';
        final rawTitle = p['title'];
        final rawName = p['name'];
        final String? parsedToolName =
            (rawName is String && rawName.trim().isNotEmpty)
                ? rawName.trim()
                : null;
        final String? parsedTitle = (rawTitle is String && rawTitle.isNotEmpty)
            ? rawTitle
            : parsedToolName;
        final status =
            p['status'] is String && (p['status']! as String).isNotEmpty
                ? p['status']! as String
                : null;
        final toolKind =
            p['kind'] is String && (p['kind']! as String).isNotEmpty
                ? p['kind']! as String
                : null;
        final locations = p['locations'] is List
            ? (p['locations']! as List)
                .whereType<String>()
                .toList(growable: false)
            : const <String>[];
        final diffs = _parseDiffsSafely(p['diffs']);
        final rawInput = _parseRawInputSafely(p['rawInput']);
        final rawOutput = _parseRawOutputSafely(p['rawOutput']);
        final explicitSubagent = SubagentInfo.tryFromJson(p['subagent']);
        final isTerminalTool = status != null &&
            const {
              'completed',
              'done',
              'failed',
              'error',
              'cancelled',
              'canceled',
              'denied',
              'rejected'
            }.contains(status.toLowerCase());

        _lastSeq = event.seq;
        final scopedToolKey = '${event.segmentId}::$toolId';
        final explicitSubId = explicitSubagent?.id;
        final scopedSubKey = (explicitSubId != null && explicitSubId.isNotEmpty)
            ? '${event.segmentId}::sub::$explicitSubId'
            : null;
        final existingIdx = _toolIndexById[scopedToolKey] ??
            (scopedSubKey != null ? _subagentIndexById[scopedSubKey] : null);
        if (existingIdx != null) {
          final prev = _entries[existingIdx];
          final effToolName = parsedToolName ?? prev.toolName;
          final effKind =
              _mergeToolKind(prev.toolKind, toolKind, explicitSubagent != null);
          final effRawInput = rawInput ?? prev.rawInput;
          final effRawOutput = rawOutput ?? prev.rawOutput;
          final synthesized = explicitSubagent ??
              _synthesizeSubagentInfo(
                toolKind: effKind,
                toolName: effToolName,
                title: parsedTitle ?? prev.title,
                status: status ?? prev.status,
                rawInput: effRawInput,
                rawOutput: rawOutput,
                ts: event.ts,
                knownSubagent: prev.subagent != null,
              );
          final mergedSubagent = prev.subagent != null && synthesized != null
              ? prev.subagent!.mergeWith(synthesized)
              : (synthesized ?? prev.subagent);
          final nextTitle = _selectRicherToolTitle(
            prev.title,
            parsedTitle,
            toolName: effToolName,
          );
          final upgradedId =
              prev.id.startsWith('subagent_') && !toolId.startsWith('subagent_')
                  ? toolId
                  : prev.id;
          _toolIndexById[scopedToolKey] = existingIdx;
          final mergedSubId = mergedSubagent?.id;
          if (mergedSubId != null && mergedSubId.isNotEmpty) {
            _subagentIndexById['${event.segmentId}::sub::$mergedSubId'] =
                existingIdx;
          }
          final prevTerminal = SubagentInfo._isTerminalStatus(prev.status);
          final nextStatus = (prevTerminal && status != null && !isTerminalTool)
              ? prev.status
              : (status ?? prev.status);
          _entries[existingIdx] = prev.copyWith(
            id: upgradedId,
            title: nextTitle,
            toolName: effToolName,
            status: nextStatus,
            toolKind: effKind,
            locations: locations.isNotEmpty ? locations : prev.locations,
            diffs: diffs.isNotEmpty ? diffs : prev.diffs,
            rawInput: effRawInput,
            rawOutput: effRawOutput,
            subagent: mergedSubagent,
            completedAt:
                (isTerminalTool && prev.completedAt == null) ? event.ts : null,
          );
        } else {
          // Stamp thoughtEndedAt on the preceding open assistant block before
          // resetting `_activeAssistantIndex` for chronological interleaving.
          final activeIdx = _activeAssistantIndex;
          if (activeIdx != null && activeIdx < _entries.length) {
            final prevAsst = _entries[activeIdx];
            if (prevAsst.thought.isNotEmpty &&
                prevAsst.thoughtEndedAt == null) {
              _entries[activeIdx] = prevAsst.copyWith(thoughtEndedAt: event.ts);
            }
          }
          // A new tool call breaks the preceding assistant block so subsequent
          // assistant text/thought renders chronologically AFTER the tool calls.
          _activeAssistantIndex = null;
          final newIdx = _entries.length;
          _toolIndexById[scopedToolKey] = newIdx;
          final effKind = explicitSubagent != null ? 'subagent' : toolKind;
          final subagent = explicitSubagent ??
              _synthesizeSubagentInfo(
                toolKind: effKind,
                toolName: parsedToolName,
                title: parsedTitle,
                status: status ?? 'in_progress',
                rawInput: rawInput,
                rawOutput: rawOutput,
                ts: event.ts,
              );
          final createdSubId = subagent?.id;
          if (createdSubId != null && createdSubId.isNotEmpty) {
            _subagentIndexById['${event.segmentId}::sub::$createdSubId'] =
                newIdx;
          }
          _entries.add(TimelineEntry(
            id: toolId,
            seq: event.seq,
            kind: TimelineEntryKind.toolCall,
            title: parsedTitle,
            toolName: parsedToolName,
            status: status ?? 'in_progress',
            toolKind: effKind,
            locations: locations,
            diffs: diffs,
            rawInput: rawInput,
            rawOutput: rawOutput,
            subagent: subagent,
            ts: event.ts,
            completedAt: isTerminalTool ? event.ts : null,
          ));
        }
        return true;

      case 'permission_request':
        final PendingPermission perm;
        try {
          perm = PendingPermission.fromJson(p);
        } on FormatException {
          return false;
        }
        if (perm.requestId.isEmpty) return false;
        _lastSeq = event.seq;
        _pendingPermissions[perm.requestId] = perm;
        _status = 'waiting_permission';
        return true;

      case 'permission_resolved':
        _lastSeq = event.seq;
        final reqId = p['requestId'];
        PendingPermission? removed;
        if (reqId is String) {
          removed = _pendingPermissions.remove(reqId);
        }
        final receiptDevice =
            PermissionResolvedDevice.tryFromJson(p['resolvedByDevice']);
        final summaryLabel = p['summaryLabel'] is String
            ? (p['summaryLabel']! as String).trim()
            : null;
        if (receiptDevice != null ||
            (summaryLabel != null && summaryLabel.isNotEmpty)) {
          final outcomeStr = p['outcome'] is String
              ? p['outcome']! as String
              : 'selected';
          final stateStr = p['resolutionState'] is String
              ? p['resolutionState']! as String
              : (outcomeStr == 'cancelled' ? 'cancelled' : 'resolved');
          final interactionType = p['interactionType'] is String
              ? p['interactionType']! as String
              : removed?.interactionType;
          _entries.add(TimelineEntry(
            id: 'receipt_${event.seq}_${reqId is String ? reqId : ''}',
            seq: event.seq,
            kind: TimelineEntryKind.interactionReceipt,
            text: summaryLabel ?? '',
            title: removed?.title,
            ts: event.ts,
            receiptDevice: receiptDevice,
            receiptState: stateStr,
            receiptInteractionType: interactionType,
          ));
        }
        if (_pendingPermissions.isEmpty && _status == 'waiting_permission') {
          _status = 'running';
        }
        return true;

      case 'session_info':
        _lastSeq = event.seq;
        if (p['title'] is String && (p['title']! as String).isNotEmpty) {
          _title = p['title']! as String;
        }
        return true;

      case 'usage_update':
        _lastSeq = event.seq;
        final used = p['used'] is int ? p['used']! as int : _config.contextUsed;
        final size = p['size'] is int ? p['size']! as int : _config.contextSize;
        _config = SessionConfigSnapshot(
          currentModelId: _config.currentModelId,
          currentModeId: _config.currentModeId,
          configOptions: _config.configOptions,
          availableCommands: _config.availableCommands,
          contextUsed: used,
          contextSize: size,
        );
        return true;

      case 'commands_update':
        _lastSeq = event.seq;
        final rawCmds = p['commands'];
        if (rawCmds is List) {
          final cmds = rawCmds
              .whereType<Map<Object?, Object?>>()
              .map((m) {
                try {
                  return SlashCommandInfo.fromJson(
                      m.map((k, v) => MapEntry(k.toString(), v)));
                } on FormatException {
                  return null;
                }
              })
              .whereType<SlashCommandInfo>()
              .toList(growable: false);
          _config = SessionConfigSnapshot(
            currentModelId: _config.currentModelId,
            currentModeId: _config.currentModeId,
            configOptions: _config.configOptions,
            availableCommands: cmds,
            contextUsed: _config.contextUsed,
            contextSize: _config.contextSize,
          );
        }
        return true;

      case 'config_update':
        final SessionConfigSnapshot snap;
        try {
          snap = SessionConfigSnapshot.fromJson(p);
        } on FormatException {
          return false;
        }
        _lastSeq = event.seq;
        _config = SessionConfigSnapshot(
          currentModelId: p.containsKey('currentModelId')
              ? snap.currentModelId
              : _config.currentModelId,
          currentModeId: p.containsKey('currentModeId')
              ? snap.currentModeId
              : _config.currentModeId,
          configOptions: p.containsKey('configOptions')
              ? snap.configOptions
              : _config.configOptions,
          availableCommands: p.containsKey('availableCommands')
              ? snap.availableCommands
              : _config.availableCommands,
          contextUsed: p.containsKey('contextUsed')
              ? snap.contextUsed
              : _config.contextUsed,
          contextSize: p.containsKey('contextSize')
              ? snap.contextSize
              : _config.contextSize,
        );
        return true;

      case 'turn_completed':
        _lastSeq = event.seq;
        final stopReason =
            p['stopReason'] is String ? p['stopReason']! as String : 'end_turn';
        // Finalize every open assistant entry in this turn (including pre-tool
        // reasoning/message blocks split by intervening tool_call entries).
        for (var i = _entries.length - 1; i >= 0; i--) {
          final entry = _entries[i];
          if (entry.kind == TimelineEntryKind.userMessage ||
              entry.kind == TimelineEntryKind.segmentDivider) {
            break;
          }
          if (entry.kind == TimelineEntryKind.assistantTurn &&
              entry.stopReason == null) {
            _entries[i] = entry.copyWith(
              stopReason: stopReason,
              completedAt: event.ts,
              thoughtEndedAt:
                  (entry.thought.isNotEmpty && entry.thoughtEndedAt == null)
                      ? event.ts
                      : null,
            );
          }
        }
        _activeAssistantIndex = null;
        _pendingPermissions.clear();
        _status = 'idle';
        return true;

      case 'server_queue_updated':
        final hasQueueKey = p.containsKey('items') ||
            p.containsKey('pausedReason') ||
            p.containsKey('nextMessageId') ||
            p.containsKey('steeringMode');
        final nextQueue = ServerQueueSnapshot.tryFromJson(p);
        if (!hasQueueKey || nextQueue == null) return false;
        _lastSeq = event.seq;
        _serverQueue = nextQueue;
        return true;

      case 'async_question_updated':
        if (!p.containsKey('question')) return false;
        final rawQ = p['question'];
        final nextQ = rawQ == null ? null : AsyncQuestionNotice.tryFromJson(rawQ);
        if (rawQ != null && nextQ == null) return false;
        _lastSeq = event.seq;
        _asyncQuestion = nextQ;
        return true;

      case 'error':
        _lastSeq = event.seq;
        // Finalize any open assistant blocks in the interrupted turn so measured
        // reasoning/turn durations remain available even after a mid-turn error.
        for (var i = _entries.length - 1; i >= 0; i--) {
          final entry = _entries[i];
          if (entry.kind == TimelineEntryKind.userMessage ||
              entry.kind == TimelineEntryKind.segmentDivider) {
            break;
          }
          if (entry.kind == TimelineEntryKind.assistantTurn &&
              entry.stopReason == null) {
            _entries[i] = entry.copyWith(
              stopReason: 'error',
              completedAt: event.ts,
              thoughtEndedAt:
                  (entry.thought.isNotEmpty && entry.thoughtEndedAt == null)
                      ? event.ts
                      : null,
            );
          }
        }
        _activeAssistantIndex = null;
        _pendingPermissions.clear();
        _status = 'error';
        _entries.add(TimelineEntry(
          id: 'err_${event.seq}',
          seq: event.seq,
          kind: TimelineEntryKind.error,
          text: p['message'] is String ? p['message']! as String : '',
          ts: event.ts,
          completedAt: event.ts,
        ));
        return true;

      case 'activity_card':
        final card = ActivityCardPayload.tryFromJson(p);
        if (card == null) {
          _lastSeq = event.seq;
          return true;
        }
        final existingIdx = _entries.indexWhere(
          (e) =>
              e.kind == TimelineEntryKind.activityCard &&
              e.activityCard?.cardId == card.cardId,
        );
        final nextEntry = TimelineEntry(
          id: 'card_${card.cardId}',
          seq: event.seq,
          kind: TimelineEntryKind.activityCard,
          title: card.title,
          text: card.subtitle ?? card.body ?? '',
          ts: card.timestamp > 0 ? card.timestamp : event.ts,
          activityCard: card,
        );
        if (existingIdx >= 0) {
          _entries[existingIdx] = nextEntry;
        } else {
          _entries.add(nextEntry);
        }
        _lastSeq = event.seq;
        return true;

      default:
        _lastSeq = event.seq;
        return true;
    }
  }

  List<DiffContent> _parseDiffsSafely(Object? raw) {
    if (raw is! List) return const [];
    final out = <DiffContent>[];
    for (final item in raw) {
      if (item is! Map<Object?, Object?>) continue;
      try {
        out.add(DiffContent.fromJson(
            item.map((k, v) => MapEntry(k.toString(), v))));
      } on FormatException {
        // Ignore individual malformed diff entries rather than crashing timeline reduction
      }
    }
    return List.unmodifiable(out);
  }

  int _ensureAssistantEntry(int seq, {int? ts}) {
    if (_activeAssistantIndex != null) return _activeAssistantIndex!;
    _activeAssistantIndex = _entries.length;
    _entries.add(TimelineEntry(
      id: 'asst_$seq',
      seq: seq,
      kind: TimelineEntryKind.assistantTurn,
      ts: ts,
    ));
    return _activeAssistantIndex!;
  }
}

Map<String, Object?>? _parseRawInputSafely(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  final out = <String, Object?>{};
  var count = 0;
  for (final entry in raw.entries) {
    if (count >= _maxRawInputFields) break;
    final key = entry.key?.toString().trim() ?? '';
    if (key.isEmpty) continue;
    final val = entry.value;
    if (val is String) {
      out[key] = _clipBounded(val, _maxRawInputFieldChars);
    } else if (val is num || val is bool || val == null) {
      out[key] = val;
    } else if (val is List) {
      final list = <Object?>[];
      for (final item in val.take(24)) {
        if (item is String) {
          list.add(_clipBounded(item, 400));
        } else if (item is num || item is bool || item == null) {
          list.add(item);
        } else if (item is Map<Object?, Object?>) {
          final inner = <String, Object?>{};
          for (final kv in item.entries.take(12)) {
            final ik = kv.key?.toString() ?? '';
            final iv = kv.value;
            if (ik.isEmpty) continue;
            if (iv is String) {
              inner[ik] = _clipBounded(iv, 400);
            } else if (iv is num || iv is bool || iv == null) {
              inner[ik] = iv;
            } else if (iv is List) {
              final nestedList = <Object?>[];
              for (final ni in iv.take(16)) {
                if (ni is String) {
                  nestedList.add(_clipBounded(ni, 400));
                } else if (ni is num || ni is bool || ni == null) {
                  nestedList.add(ni);
                } else if (ni is Map<Object?, Object?>) {
                  final nestedMap = <String, Object?>{};
                  for (final nkv in ni.entries.take(8)) {
                    final nk = nkv.key?.toString() ?? '';
                    final nv = nkv.value;
                    if (nk.isEmpty) continue;
                    if (nv is String) {
                      nestedMap[nk] = _clipBounded(nv, 400);
                    } else if (nv is num || nv is bool || nv == null) {
                      nestedMap[nk] = nv;
                    }
                  }
                  if (nestedMap.isNotEmpty) {
                    nestedList
                        .add(Map<String, Object?>.unmodifiable(nestedMap));
                  }
                }
              }
              inner[ik] = List<Object?>.unmodifiable(nestedList);
            }
          }
          if (inner.isNotEmpty) {
            list.add(Map<String, Object?>.unmodifiable(inner));
          }
        }
      }
      out[key] = List<Object?>.unmodifiable(list);
    } else if (val is Map<Object?, Object?>) {
      try {
        out[key] = _clipBounded(jsonEncode(val), _maxRawInputFieldChars);
      } catch (_) {
        out[key] = _clipBounded(val.toString(), _maxRawInputFieldChars);
      }
    }
    count += 1;
  }
  return out.isEmpty ? null : Map<String, Object?>.unmodifiable(out);
}

String? _parseRawOutputSafely(Object? raw) {
  if (raw == null) return null;
  if (raw is String) {
    return raw.trim().isEmpty ? null : _clipBounded(raw, _maxToolOutputChars);
  }
  if (raw is Map<Object?, Object?>) {
    const preferredKeys = [
      'text',
      'result',
      'output',
      'message',
      'summary',
      'preview',
    ];
    for (final k in preferredKeys) {
      final v = raw[k];
      if (v is String && v.trim().isNotEmpty) {
        return _clipBounded(v, _maxToolOutputChars);
      }
    }
    final lowerMap = <String, String>{};
    for (final entry in raw.entries) {
      final k = entry.key?.toString().toLowerCase();
      final v = entry.value;
      if (k != null && v is String && v.trim().isNotEmpty) {
        lowerMap.putIfAbsent(k, () => v);
      }
    }
    for (final k in preferredKeys) {
      final v = lowerMap[k];
      if (v != null && v.trim().isNotEmpty) {
        return _clipBounded(v, _maxToolOutputChars);
      }
    }
    final content = raw['content'];
    if (content is String && content.trim().isNotEmpty) {
      return _clipBounded(content, _maxToolOutputChars);
    }
    if (content is List) {
      final parts = <String>[];
      for (final item in content) {
        if (item is String && item.trim().isNotEmpty) {
          parts.add(item);
        } else if (item is Map<Object?, Object?> && item['text'] is String) {
          final t = item['text']! as String;
          if (t.trim().isNotEmpty) parts.add(t);
        }
      }
      if (parts.isNotEmpty) {
        return _clipBounded(parts.join('\n'), _maxToolOutputChars);
      }
    }
  }
  try {
    final encoded = jsonEncode(raw);
    if (encoded.isEmpty || encoded == '{}' || encoded == '[]') return null;
    return _clipBounded(encoded, _maxToolOutputChars);
  } catch (_) {
    final s = raw.toString();
    return s.trim().isEmpty ? null : _clipBounded(s, _maxToolOutputChars);
  }
}

bool _isBareGenericToolTitle(String? title, String? toolName) {
  final t = title?.trim() ?? '';
  if (t.isEmpty) return true;
  final norm = t.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
  if (norm.isEmpty) return true;
  const genericSet = {
    'tool',
    'agent',
    'task',
    'subagent',
    'invokesubagent',
    'dispatchagent',
    'createagent',
    'spawnagent',
    'swarm',
    'bash',
    'shell',
    'shellbash',
    'terminal',
    'webfetch',
    'fetchwebfetch',
    'websearch',
    'searchwebsearch',
    'todowrite',
    'edittodowrite',
    'read',
    'edit',
    'write',
    'search',
    'grep',
    'glob',
    'taskoutput',
  };
  if (genericSet.contains(norm)) return true;
  final tn =
      toolName?.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '') ??
          '';
  return tn.isNotEmpty && norm == tn;
}

String? _selectRicherToolTitle(String? prevTitle, String? incomingTitle,
    {String? toolName}) {
  if (incomingTitle == null || incomingTitle.trim().isEmpty) return prevTitle;
  if (prevTitle == null || prevTitle.trim().isEmpty) return incomingTitle;
  final prevBare = _isBareGenericToolTitle(prevTitle, toolName);
  final nextBare = _isBareGenericToolTitle(incomingTitle, toolName);
  if (!prevBare && nextBare) return prevTitle;
  return incomingTitle;
}

String? _mergeToolKind(
    String? prevKind, String? incomingKind, bool hasSubagentPayload) {
  if (hasSubagentPayload) return 'subagent';
  if (incomingKind == null || incomingKind.isEmpty) return prevKind;
  if (prevKind == 'subagent' && incomingKind == 'other') return 'subagent';
  if (prevKind == 'todo' && incomingKind == 'edit') return 'todo';
  return incomingKind;
}

String? _readRawInputStringCI(
  Map<String, Object?>? rawInput,
  List<String> keys,
  int maxLen,
) {
  if (rawInput == null || rawInput.isEmpty) return null;
  for (final k in keys) {
    final v = rawInput[k];
    if (v is String && v.trim().isNotEmpty) {
      return _clipBounded(v.trim(), maxLen);
    }
  }
  final lowerMap = <String, String>{};
  for (final entry in rawInput.entries) {
    final v = entry.value;
    if (v is String && v.trim().isNotEmpty) {
      lowerMap.putIfAbsent(entry.key.toLowerCase(), () => v.trim());
    }
  }
  for (final k in keys) {
    final found = lowerMap[k.toLowerCase()];
    if (found != null && found.isNotEmpty) {
      return _clipBounded(found, maxLen);
    }
  }
  return null;
}

bool _isSwarmSubagentSpawn(Map<String, Object?>? rawInput) {
  if (rawInput == null || rawInput.isEmpty) return false;
  final action = _readRawInputStringCI(rawInput, const ['action'], 32);
  if (action?.toLowerCase() == 'add') return true;
  final brief = _readRawInputStringCI(rawInput, const ['brief'], 64);
  return brief != null && brief.isNotEmpty;
}

bool _looksLikeSubagentTool(
  String? toolKind,
  String? toolName, {
  Map<String, Object?>? rawInput,
}) {
  if (toolKind?.trim().toLowerCase() == 'subagent') return true;
  final name = toolName?.trim().toLowerCase() ?? '';
  if (name.isEmpty) return false;
  final token = name.replaceAll(RegExp(r'[^a-z0-9]+'), '');
  if (token == 'taskoutput' ||
      token == 'taskstop' ||
      token == 'tasklist' ||
      token == 'taskget') {
    return false;
  }
  if (token == 'swarm') {
    return _isSwarmSubagentSpawn(rawInput);
  }
  return token == 'agent' ||
      token == 'task' ||
      token == 'subagent' ||
      token == 'invokesubagent' ||
      token == 'dispatchagent' ||
      token == 'createagent' ||
      token == 'spawnagent' ||
      name.endsWith('__create_agent') ||
      name.endsWith('.create_agent');
}

SubagentInfo? _synthesizeSubagentInfo({
  required String? toolKind,
  required String? toolName,
  required String? title,
  required String? status,
  required Map<String, Object?>? rawInput,
  required String? rawOutput,
  required int ts,
  bool knownSubagent = false,
}) {
  if (!knownSubagent &&
      !_looksLikeSubagentTool(toolKind, toolName, rawInput: rawInput)) {
    return null;
  }

  final explicitAgentType = _readRawInputStringCI(
    rawInput,
    const [
      'subagent_type',
      'subAgentType',
      'agent_type',
      'agentType',
      'typeName',
      'type_name',
      'type',
      'provider',
    ],
    80,
  );
  final roleVal = _readRawInputStringCI(rawInput, const ['role', 'name'], 80);
  final explicitDesc = _readRawInputStringCI(
    rawInput,
    const ['description', 'title', 'task', 'goal'],
    240,
  );
  final prompt = _readRawInputStringCI(
    rawInput,
    const ['prompt', 'initialPrompt', 'brief', 'message', 'instruction'],
    4000,
  );
  final String? agentType;
  final String? desc;
  if (explicitAgentType != null) {
    agentType = explicitAgentType;
    desc = explicitDesc ??
        (roleVal != null &&
                roleVal.toLowerCase() != explicitAgentType.toLowerCase()
            ? roleVal
            : null);
  } else {
    agentType = roleVal;
    desc = explicitDesc;
  }

  final cleanTitle = !_isBareGenericToolTitle(title, toolName) ? title : null;
  final result = (rawOutput != null && rawOutput.trim().isNotEmpty)
      ? _clipBounded(rawOutput, 6000)
      : null;
  if (agentType == null &&
      prompt == null &&
      desc == null &&
      cleanTitle == null &&
      result == null &&
      !knownSubagent) {
    return null;
  }
  return SubagentInfo(
    agentType: agentType,
    title: cleanTitle,
    description: desc,
    prompt: prompt,
    status: status,
    result: result,
    startedAt: ts,
    updatedAt: ts,
  );
}
