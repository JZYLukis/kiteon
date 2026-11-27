import 'package:meta/meta.dart';

import 'protocol_types.dart';

enum TimelineEntryKind {
  segmentDivider,
  userMessage,
  assistantTurn,
  toolCall,
  error,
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
    this.status,
    this.toolKind,
    this.locations = const [],
    this.diffs = const [],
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
  });

  final String id;
  final int seq;
  final TimelineEntryKind kind;
  final String text;
  final String thought;
  final String? title;
  final String? status;
  final String? toolKind;
  final List<String> locations;
  final List<DiffContent> diffs;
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

  TimelineEntry copyWith({
    String? text,
    String? thought,
    String? title,
    String? status,
    String? toolKind,
    List<String>? locations,
    List<DiffContent>? diffs,
    List<PromptAttachmentSummary>? attachments,
    bool? recovered,
    String? stopReason,
    int? ts,
    int? thoughtEndedAt,
    int? completedAt,
  }) {
    return TimelineEntry(
      id: id,
      seq: seq,
      kind: kind,
      text: text ?? this.text,
      thought: thought ?? this.thought,
      title: title ?? this.title,
      status: status ?? this.status,
      toolKind: toolKind ?? this.toolKind,
      locations: locations ?? this.locations,
      diffs: diffs ?? this.diffs,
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
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'seq': seq,
        'kind': kind.name,
        if (text.isNotEmpty) 'text': text,
        if (thought.isNotEmpty) 'thought': thought,
        if (title != null) 'title': title,
        if (status != null) 'status': status,
        if (toolKind != null) 'toolKind': toolKind,
        if (locations.isNotEmpty) 'locations': locations,
        if (diffs.isNotEmpty) 'diffs': diffs.map((d) => d.toJson()).toList(growable: false),
        if (attachments.isNotEmpty)
          'attachments': attachments.map((a) => a.toJson()).toList(growable: false),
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
      };

  static TimelineEntry? tryFromJson(Map<String, Object?> json) {
    final id = json['id'];
    final seq = json['seq'];
    final kindName = json['kind'];
    if (id is! String || id.isEmpty || seq is! int || kindName is! String) return null;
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
                  return DiffContent.fromJson(m.map((k, v) => MapEntry(k.toString(), v)));
                } on FormatException {
                  return null;
                }
              })
              .whereType<DiffContent>()
              .toList(growable: false)
          : const [],
      attachments: rawAttachments is List
          ? rawAttachments
              .whereType<Map<Object?, Object?>>()
              .map((m) => PromptAttachmentSummary.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
              .toList(growable: false)
          : const [],
      engineId: json['engineId'] is String ? json['engineId']! as String : null,
      previousEngineId: json['previousEngineId'] is String ? json['previousEngineId']! as String : null,
      isHandoff: json['isHandoff'] == true,
      handoffContextIncluded: json['handoffContextIncluded'] == true,
      handoffPreview: json['handoffPreview'] is String ? json['handoffPreview']! as String : null,
      recovered: json['recovered'] == true,
      stopReason: json['stopReason'] is String ? json['stopReason']! as String : null,
      ts: json['ts'] is int ? json['ts']! as int : null,
      thoughtEndedAt: json['thoughtEndedAt'] is int ? json['thoughtEndedAt']! as int : null,
      completedAt: json['completedAt'] is int ? json['completedAt']! as int : null,
    );
  }
}

/// Pure-Dart monotonic `seq` reducer that builds a deduplicated timeline,
/// tracks active pending permissions, and preserves `lastSeq` across reconnects.
class ThreadTimelineState {
  ThreadTimelineState({required this.threadId});

  final String threadId;
  int _lastSeq = 0;
  String _status = 'idle';
  String _title = '';
  SessionConfigSnapshot _config = const SessionConfigSnapshot();
  final List<TimelineEntry> _entries = [];
  final Map<String, PendingPermission> _pendingPermissions = {};
  final Map<String, int> _toolIndexById = {};
  int? _activeAssistantIndex;
  bool _isCachedPreview = false;

  int get lastSeq => _lastSeq;
  String get status => _status;
  String get title => _title;
  SessionConfigSnapshot get config => _config;
  bool get isCachedPreview => _isCachedPreview;
  List<TimelineEntry> get entries => List.unmodifiable(_entries);
  List<PendingPermission> get pendingPermissions => List.unmodifiable(_pendingPermissions.values);

  /// Updates the cached/live timeline title when a thread summary rename
  /// arrives out-of-band (e.g., via `thread_updated` while unsubscribed).
  void updateTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isNotEmpty) {
      _title = trimmed;
    }
  }

  /// Hydrates a read-only offline SWR preview snapshot. Live [applySyncBatch]
  /// will replace this preview authoritatively once reconnected.
  void hydrateCachedPreview({
    required String title,
    required SessionConfigSnapshot config,
    required List<TimelineEntry> entries,
  }) {
    if (!_isCachedPreview && _entries.isNotEmpty) return;
    _isCachedPreview = true;
    _lastSeq = 0;
    _status = 'idle';
    _title = title;
    _config = config;
    _entries
      ..clear()
      ..addAll(entries);
    _pendingPermissions.clear();
    _toolIndexById.clear();
    _activeAssistantIndex = null;
  }

  Map<String, Object?> toCacheJson({int maxEntries = 120}) {
    final slice = _entries.length > maxEntries
        ? _entries.sublist(_entries.length - maxEntries)
        : _entries;
    return {
      'threadId': threadId,
      'title': _title,
      'config': _config.toJson(),
      'entries': slice.map((e) => e.toJson()).toList(growable: false),
    };
  }

  void applySyncBatch(SyncBatch batch) {
    if (batch.threadId != threadId) return;
    if (_isCachedPreview) {
      _isCachedPreview = false;
      _lastSeq = 0;
      _entries.clear();
      _toolIndexById.clear();
      _activeAssistantIndex = null;
    }

    for (final event in batch.events) {
      applyEvent(event);
    }
    if (batch.latestSeq > _lastSeq) {
      _lastSeq = batch.latestSeq;
    }

    // Apply authoritative snapshot fields AFTER replaying events so historical
    // permission_request/error events from before a restart never overwrite live daemon state.
    _status = batch.thread.status;
    _title = batch.thread.title;
    _config = batch.config;
    _pendingPermissions
      ..clear()
      ..addEntries(batch.pendingPermissions.map((p) => MapEntry(p.requestId, p)));
  }

  /// Applies a single event strictly once (`event.seq > lastSeq`).
  /// Malformed payloads are ignored safely without corrupting `_lastSeq` or crashing stream listeners.
  /// Returns `true` if applied, `false` if duplicate/stale, for another thread, or malformed.
  bool applyEvent(EventRecord event) {
    if (event.threadId != threadId) return false;
    if (_isCachedPreview) return false;
    if (event.seq <= _lastSeq) return false;

    final p = event.payload;
    switch (event.kind) {
      case 'segment_started':
        _lastSeq = event.seq;
        _activeAssistantIndex = null;
        _toolIndexById.clear();
        final isHandoff = p['handoff'] == true;
        final recovered = p['recovered'] == true;
        if (isHandoff) {
          _pendingPermissions.clear();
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
          previousEngineId: p['previousEngineId'] is String ? p['previousEngineId']! as String : null,
          isHandoff: isHandoff,
          handoffContextIncluded: p['handoffContextIncluded'] == true,
          handoffPreview: p['handoffPreview'] is String ? p['handoffPreview']! as String : null,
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
                .map((m) => PromptAttachmentSummary.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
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
          _entries[idx] = cur.copyWith(thought: cur.thought + chunk);
        }
        return true;

      case 'message_chunk':
        _lastSeq = event.seq;
        final chunk = p['text'] is String ? p['text']! as String : '';
        if (chunk.isNotEmpty) {
          final idx = _ensureAssistantEntry(event.seq, ts: event.ts);
          final cur = _entries[idx];
          _entries[idx] = cur.copyWith(
            text: cur.text + chunk,
            thoughtEndedAt: (cur.thought.isNotEmpty && cur.thoughtEndedAt == null) ? event.ts : null,
          );
        }
        return true;

      case 'tool_call':
      case 'tool_call_update':
        final rawToolId = p['toolCallId'];
        final toolId = (rawToolId is String && rawToolId.isNotEmpty) ? rawToolId : 'tc_${event.seq}';
        final rawTitle = p['title'];
        final rawName = p['name'];
        final String? parsedTitle = (rawTitle is String && rawTitle.isNotEmpty)
            ? rawTitle
            : ((rawName is String && rawName.isNotEmpty) ? rawName : null);
        final status = p['status'] is String && (p['status']! as String).isNotEmpty ? p['status']! as String : null;
        final toolKind = p['kind'] is String && (p['kind']! as String).isNotEmpty ? p['kind']! as String : null;
        final locations = p['locations'] is List
            ? (p['locations']! as List).whereType<String>().toList(growable: false)
            : const <String>[];
        final diffs = _parseDiffsSafely(p['diffs']);
        final isTerminalTool = status != null &&
            const {'completed', 'done', 'failed', 'error', 'cancelled', 'denied', 'rejected'}
                .contains(status.toLowerCase());

        _lastSeq = event.seq;
        final scopedToolKey = '${event.segmentId}::$toolId';
        final existingIdx = _toolIndexById[scopedToolKey];
        if (existingIdx != null) {
          final prev = _entries[existingIdx];
          _entries[existingIdx] = prev.copyWith(
            title: parsedTitle ?? prev.title,
            status: status ?? prev.status,
            toolKind: toolKind ?? prev.toolKind,
            locations: locations.isNotEmpty ? locations : prev.locations,
            diffs: diffs.isNotEmpty ? diffs : prev.diffs,
            completedAt: (isTerminalTool && prev.completedAt == null) ? event.ts : null,
          );
        } else {
          // Stamp thoughtEndedAt on the preceding open assistant block before
          // resetting `_activeAssistantIndex` for chronological interleaving.
          final activeIdx = _activeAssistantIndex;
          if (activeIdx != null && activeIdx < _entries.length) {
            final prevAsst = _entries[activeIdx];
            if (prevAsst.thought.isNotEmpty && prevAsst.thoughtEndedAt == null) {
              _entries[activeIdx] = prevAsst.copyWith(thoughtEndedAt: event.ts);
            }
          }
          // A new tool call breaks the preceding assistant block so subsequent
          // assistant text/thought renders chronologically AFTER the tool calls.
          _activeAssistantIndex = null;
          _toolIndexById[scopedToolKey] = _entries.length;
          _entries.add(TimelineEntry(
            id: toolId,
            seq: event.seq,
            kind: TimelineEntryKind.toolCall,
            title: parsedTitle,
            status: status ?? 'in_progress',
            toolKind: toolKind,
            locations: locations,
            diffs: diffs,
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
        if (reqId is String) {
          _pendingPermissions.remove(reqId);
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
                  return SlashCommandInfo.fromJson(m.map((k, v) => MapEntry(k.toString(), v)));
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
          currentModelId: p.containsKey('currentModelId') ? snap.currentModelId : _config.currentModelId,
          currentModeId: p.containsKey('currentModeId') ? snap.currentModeId : _config.currentModeId,
          configOptions: p.containsKey('configOptions') ? snap.configOptions : _config.configOptions,
          availableCommands: p.containsKey('availableCommands') ? snap.availableCommands : _config.availableCommands,
          contextUsed: p.containsKey('contextUsed') ? snap.contextUsed : _config.contextUsed,
          contextSize: p.containsKey('contextSize') ? snap.contextSize : _config.contextSize,
        );
        return true;

      case 'turn_completed':
        _lastSeq = event.seq;
        final stopReason = p['stopReason'] is String ? p['stopReason']! as String : 'end_turn';
        // Finalize every open assistant entry in this turn (including pre-tool
        // reasoning/message blocks split by intervening tool_call entries).
        for (var i = _entries.length - 1; i >= 0; i--) {
          final entry = _entries[i];
          if (entry.kind == TimelineEntryKind.userMessage || entry.kind == TimelineEntryKind.segmentDivider) {
            break;
          }
          if (entry.kind == TimelineEntryKind.assistantTurn && entry.stopReason == null) {
            _entries[i] = entry.copyWith(
              stopReason: stopReason,
              completedAt: event.ts,
              thoughtEndedAt: (entry.thought.isNotEmpty && entry.thoughtEndedAt == null) ? event.ts : null,
            );
          }
        }
        _activeAssistantIndex = null;
        _pendingPermissions.clear();
        _status = 'idle';
        return true;

      case 'error':
        _lastSeq = event.seq;
        // Finalize any open assistant blocks in the interrupted turn so measured
        // reasoning/turn durations remain available even after a mid-turn error.
        for (var i = _entries.length - 1; i >= 0; i--) {
          final entry = _entries[i];
          if (entry.kind == TimelineEntryKind.userMessage || entry.kind == TimelineEntryKind.segmentDivider) {
            break;
          }
          if (entry.kind == TimelineEntryKind.assistantTurn && entry.stopReason == null) {
            _entries[i] = entry.copyWith(
              stopReason: 'error',
              completedAt: event.ts,
              thoughtEndedAt: (entry.thought.isNotEmpty && entry.thoughtEndedAt == null) ? event.ts : null,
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
        out.add(DiffContent.fromJson(item.map((k, v) => MapEntry(k.toString(), v))));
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
