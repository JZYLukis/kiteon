import 'package:meta/meta.dart';

const int kiteonProtocolVersion = 1;

const List<String> allowedImageMimeTypes = [
  'image/png',
  'image/jpeg',
  'image/webp',
];
const int maxPromptAttachments = 4;
const int maxAttachmentBase64Chars = 2 * 1024 * 1024;
const int maxTotalAttachmentsBase64Chars = 6 * 1024 * 1024;

@immutable
class PromptImageAttachment {
  const PromptImageAttachment({
    required this.mimeType,
    required this.data,
    this.fileName,
  });

  final String mimeType;
  final String data;
  final String? fileName;

  int get estimatedSizeBytes {
    final pad = data.endsWith('==') ? 2 : (data.endsWith('=') ? 1 : 0);
    final raw = (data.length * 3) ~/ 4 - pad;
    return raw < 0 ? 0 : raw;
  }

  Map<String, Object?> toJson() => {
        'mimeType': mimeType,
        'data': data,
        if (fileName != null && fileName!.isNotEmpty) 'fileName': fileName,
      };

  factory PromptImageAttachment.fromJson(Map<String, Object?> json) {
    final mime = _reqString(json, 'mimeType');
    if (!allowedImageMimeTypes.contains(mime)) {
      throw FormatException('Unsupported attachment mimeType: $mime');
    }
    return PromptImageAttachment(
      mimeType: mime,
      data: _reqString(json, 'data'),
      fileName: _optString(json, 'fileName'),
    );
  }
}

@immutable
class PromptAttachmentSummary {
  const PromptAttachmentSummary({
    required this.mimeType,
    required this.sizeBytes,
    this.fileName,
  });

  final String mimeType;
  final String? fileName;
  final int sizeBytes;

  Map<String, Object?> toJson() => {
        'mimeType': mimeType,
        'sizeBytes': sizeBytes,
        if (fileName != null && fileName!.isNotEmpty) 'fileName': fileName,
      };

  factory PromptAttachmentSummary.fromJson(Map<String, Object?> json) {
    return PromptAttachmentSummary(
      mimeType: _optString(json, 'mimeType') ?? 'image/png',
      fileName: _optString(json, 'fileName'),
      sizeBytes: _optInt(json, 'sizeBytes') ?? 0,
    );
  }
}

enum KiteonDirection {
  c2d('c2d'),
  d2c('d2c');

  const KiteonDirection(this.wireValue);
  final String wireValue;
}

enum KiteonConnectionState {
  disconnected,
  connecting,
  connected,
  error,
}

@immutable
class PairingUriData {
  const PairingUriData({
    required this.version,
    required this.url,
    required this.daemonIdentityPub,
    required this.pairingToken,
    this.daemonName,
    this.relayUrl,
  });

  final int version;
  final String url;
  final String daemonIdentityPub;
  final String pairingToken;
  final String? daemonName;
  final String? relayUrl;
}

@immutable
class ServerReadyInfo {
  const ServerReadyInfo({
    required this.daemonId,
    required this.daemonName,
    required this.paired,
  });

  final String daemonId;
  final String daemonName;
  final bool paired;

  factory ServerReadyInfo.fromJson(Map<String, Object?> json) {
    final daemonId = json['daemonId'];
    final daemonName = json['daemonName'];
    final paired = json['paired'];
    if (daemonId is! String ||
        daemonId.isEmpty ||
        daemonName is! String ||
        daemonName.isEmpty ||
        paired is! bool) {
      throw const FormatException('Invalid server_ready payload');
    }
    return ServerReadyInfo(
      daemonId: daemonId,
      daemonName: daemonName,
      paired: paired,
    );
  }
}

@immutable
class DaemonError {
  const DaemonError({required this.code, required this.message});

  final String code;
  final String message;

  factory DaemonError.fromJson(Map<String, Object?> json) {
    return DaemonError(
      code: json['code'] is String ? json['code']! as String : 'UNKNOWN_ERROR',
      message: json['message'] is String ? json['message']! as String : 'Unknown daemon error',
    );
  }

  @override
  String toString() => 'DaemonError($code: $message)';
}

@immutable
class DaemonResponse {
  const DaemonResponse({
    required this.reqId,
    required this.ok,
    this.result,
    this.error,
  });

  final String reqId;
  final bool ok;
  final Map<String, Object?>? result;
  final DaemonError? error;

  factory DaemonResponse.fromJson(Map<String, Object?> json) {
    final reqId = json['reqId'];
    final ok = json['ok'];
    if (reqId is! String || ok is! bool) {
      throw const FormatException('Invalid response frame');
    }
    final rawResult = json['result'];
    final rawError = json['error'];
    return DaemonResponse(
      reqId: reqId,
      ok: ok,
      result: rawResult is Map<String, Object?> ? rawResult : _castMapOrNull(rawResult),
      error: rawError is Map ? DaemonError.fromJson(_castMap(rawError)) : null,
    );
  }
}

@immutable
class EngineDescriptor {
  const EngineDescriptor({
    required this.id,
    required this.name,
    this.isDefault = false,
    this.models = const [],
    this.defaultModelId,
    this.lastModelId,
    this.modelsUpdatedAt,
  });

  final String id;
  final String name;
  final bool isDefault;
  final List<ConfigOptionValue> models;
  final String? defaultModelId;
  final String? lastModelId;
  final int? modelsUpdatedAt;

  /// Best initial model to pre-select for this engine:
  /// 1. User's last selected model on this engine (if still available)
  /// 2. Engine's advertised default model (if still available)
  /// 3. First cached model, or null if none cached yet.
  String? get preferredModelId {
    bool isKnown(String? id) {
      if (id == null || id.isEmpty) return false;
      if (models.isEmpty) return true;
      return models.any((m) => m.value == id);
    }

    if (isKnown(lastModelId)) return lastModelId;
    if (isKnown(defaultModelId)) return defaultModelId;
    return models.isNotEmpty ? models.first.value : null;
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        if (isDefault) 'isDefault': true,
        if (models.isNotEmpty) 'models': models.map((m) => m.toJson()).toList(growable: false),
        if (defaultModelId != null) 'defaultModelId': defaultModelId,
        if (lastModelId != null) 'lastModelId': lastModelId,
        if (modelsUpdatedAt != null) 'modelsUpdatedAt': modelsUpdatedAt,
      };

  factory EngineDescriptor.fromJson(Map<String, Object?> json) {
    final id = _reqString(json, 'id');
    final rawModels = json['models'];
    final models = rawModels is List
        ? rawModels
            .whereType<Map<Object?, Object?>>()
            .map((m) => ConfigOptionValue.fromJson(_castMap(m)))
            .where((m) => m.value.isNotEmpty)
            .toList(growable: false)
        : const <ConfigOptionValue>[];
    return EngineDescriptor(
      id: id,
      name: _optString(json, 'name') ?? id,
      isDefault: json['isDefault'] == true,
      models: models,
      defaultModelId: _optString(json, 'defaultModelId'),
      lastModelId: _optString(json, 'lastModelId'),
      modelsUpdatedAt: _optInt(json, 'modelsUpdatedAt'),
    );
  }
}

@immutable
class EngineCatalog {
  const EngineCatalog({
    required this.engines,
    required this.defaultEngineId,
  });

  final List<EngineDescriptor> engines;
  final String defaultEngineId;

  factory EngineCatalog.fromJson(Map<String, Object?> json) {
    final rawEngines = json['engines'];
    final engines = rawEngines is List
        ? rawEngines
            .whereType<Map<Object?, Object?>>()
            .map((m) => EngineDescriptor.fromJson(_castMap(m)))
            .toList(growable: false)
        : const <EngineDescriptor>[];
    final rawDefault = json['defaultEngineId'];
    final defaultId = rawDefault is String && rawDefault.isNotEmpty
        ? rawDefault
        : (engines.isNotEmpty ? engines.first.id : '');
    return EngineCatalog(engines: engines, defaultEngineId: defaultId);
  }
}

@immutable
class EngineSwitchResult {
  const EngineSwitchResult({
    required this.thread,
    required this.segment,
    required this.config,
  });

  final ThreadSummary thread;
  final EngineSegment segment;
  final SessionConfigSnapshot config;

  factory EngineSwitchResult.fromJson(Map<String, Object?> json) {
    final rawThread = _castMapOrNull(json['thread']);
    final rawSegment = _castMapOrNull(json['segment']);
    if (rawThread == null || rawSegment == null) {
      throw const FormatException('Missing thread or segment in switch_engine result');
    }
    final rawConfig = _castMapOrNull(json['config']);
    return EngineSwitchResult(
      thread: ThreadSummary.fromJson(rawThread),
      segment: EngineSegment.fromJson(rawSegment),
      config: rawConfig != null ? SessionConfigSnapshot.fromJson(rawConfig) : const SessionConfigSnapshot(),
    );
  }
}

@immutable
class EngineSegment {
  const EngineSegment({
    required this.segmentId,
    required this.engineId,
    required this.engineSessionId,
    required this.cwd,
    required this.startedAt,
    this.endedAt,
    this.modelId,
    this.modeId,
    this.handoffFromEngineId,
  });

  final String segmentId;
  final String engineId;
  final String engineSessionId;
  final String cwd;
  final int startedAt;
  final int? endedAt;
  final String? modelId;
  final String? modeId;
  final String? handoffFromEngineId;

  factory EngineSegment.fromJson(Map<String, Object?> json) {
    return EngineSegment(
      segmentId: _reqString(json, 'segmentId'),
      engineId: _reqString(json, 'engineId'),
      engineSessionId: _reqString(json, 'engineSessionId'),
      cwd: _reqString(json, 'cwd'),
      startedAt: _reqInt(json, 'startedAt'),
      endedAt: _optInt(json, 'endedAt'),
      modelId: _optString(json, 'modelId'),
      modeId: _optString(json, 'modeId'),
      handoffFromEngineId: _optString(json, 'handoffFromEngineId'),
    );
  }
}

@immutable
class ThreadSummary {
  const ThreadSummary({
    required this.threadId,
    required this.title,
    required this.cwd,
    required this.activeSegmentId,
    required this.activeEngineId,
    required this.status,
    required this.latestSeq,
    required this.createdAt,
    required this.updatedAt,
  });

  final String threadId;
  final String title;
  final String cwd;
  final String activeSegmentId;
  final String activeEngineId;
  final String status; // idle | running | waiting_permission | error
  final int latestSeq;
  final int createdAt;
  final int updatedAt;

  Map<String, Object?> toJson() => {
        'threadId': threadId,
        'title': title,
        'cwd': cwd,
        'activeSegmentId': activeSegmentId,
        'activeEngineId': activeEngineId,
        'status': status,
        'latestSeq': latestSeq,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
      };

  factory ThreadSummary.fromJson(Map<String, Object?> json) {
    return ThreadSummary(
      threadId: _reqString(json, 'threadId'),
      title: _reqString(json, 'title'),
      cwd: _reqString(json, 'cwd'),
      activeSegmentId: _reqString(json, 'activeSegmentId'),
      activeEngineId: _reqString(json, 'activeEngineId'),
      status: _reqString(json, 'status'),
      latestSeq: _reqInt(json, 'latestSeq'),
      createdAt: _reqInt(json, 'createdAt'),
      updatedAt: _reqInt(json, 'updatedAt'),
    );
  }
}

@immutable
class DiffContent {
  const DiffContent({
    required this.path,
    required this.newText,
    this.oldText,
  });

  final String path;
  final String? oldText;
  final String newText;

  Map<String, Object?> toJson() => {
        'path': path,
        if (oldText != null) 'oldText': oldText,
        'newText': newText,
      };

  factory DiffContent.fromJson(Map<String, Object?> json) {
    return DiffContent(
      path: _reqString(json, 'path'),
      oldText: _optString(json, 'oldText'),
      newText: _reqString(json, 'newText'),
    );
  }
}

@immutable
class PermissionOption {
  const PermissionOption({
    required this.optionId,
    required this.name,
    required this.kind,
  });

  final String optionId;
  final String name;
  final String kind;

  factory PermissionOption.fromJson(Map<String, Object?> json) {
    return PermissionOption(
      optionId: _reqString(json, 'optionId'),
      name: _reqString(json, 'name'),
      kind: _optString(json, 'kind') ?? 'other',
    );
  }
}

@immutable
class PendingPermission {
  const PendingPermission({
    required this.requestId,
    required this.threadId,
    required this.segmentId,
    required this.title,
    required this.options,
    required this.createdAt,
    this.toolCallId,
    this.kind,
    this.locations = const [],
    this.diffs = const [],
  });

  final String requestId;
  final String threadId;
  final String segmentId;
  final String? toolCallId;
  final String title;
  final String? kind;
  final List<String> locations;
  final List<DiffContent> diffs;
  final List<PermissionOption> options;
  final int createdAt;

  factory PendingPermission.fromJson(Map<String, Object?> json) {
    final rawLocations = json['locations'];
    final rawDiffs = json['diffs'];
    final rawOptions = json['options'];
    return PendingPermission(
      requestId: _reqString(json, 'requestId'),
      threadId: _reqString(json, 'threadId'),
      segmentId: _reqString(json, 'segmentId'),
      toolCallId: _optString(json, 'toolCallId'),
      title: _reqString(json, 'title'),
      kind: _optString(json, 'kind'),
      locations: rawLocations is List
          ? rawLocations.whereType<String>().toList(growable: false)
          : const [],
      diffs: rawDiffs is List
          ? rawDiffs
              .whereType<Map<Object?, Object?>>()
              .map((m) => DiffContent.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      options: rawOptions is List
          ? rawOptions
              .whereType<Map<Object?, Object?>>()
              .map((m) => PermissionOption.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      createdAt: _optInt(json, 'createdAt') ?? 0,
    );
  }
}

@immutable
class ConfigOptionValue {
  const ConfigOptionValue({
    required this.value,
    required this.name,
    this.description,
  });

  final String value;
  final String name;
  final String? description;

  Map<String, Object?> toJson() => {
        'value': value,
        'name': name,
        if (description != null) 'description': description,
      };

  factory ConfigOptionValue.fromJson(Map<String, Object?> json) {
    return ConfigOptionValue(
      value: _reqString(json, 'value'),
      name: _reqString(json, 'name'),
      description: _optString(json, 'description'),
    );
  }
}

@immutable
class ConfigOption {
  const ConfigOption({
    required this.id,
    required this.name,
    required this.currentValue,
    required this.options,
    this.category,
  });

  final String id;
  final String name;
  final String? category;
  final String currentValue;
  final List<ConfigOptionValue> options;

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        if (category != null) 'category': category,
        'currentValue': currentValue,
        'options': options.map((o) => o.toJson()).toList(growable: false),
      };

  factory ConfigOption.fromJson(Map<String, Object?> json) {
    final rawOpts = json['options'];
    return ConfigOption(
      id: _reqString(json, 'id'),
      name: _reqString(json, 'name'),
      category: _optString(json, 'category'),
      currentValue: _optString(json, 'currentValue') ?? '',
      options: rawOpts is List
          ? rawOpts
              .whereType<Map<Object?, Object?>>()
              .map((m) => ConfigOptionValue.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
    );
  }
}

@immutable
class SlashCommandInfo {
  const SlashCommandInfo({required this.name, this.description});

  final String name;
  final String? description;

  Map<String, Object?> toJson() => {
        'name': name,
        if (description != null) 'description': description,
      };

  factory SlashCommandInfo.fromJson(Map<String, Object?> json) {
    return SlashCommandInfo(
      name: _reqString(json, 'name'),
      description: _optString(json, 'description'),
    );
  }
}

@immutable
class UsageWindowMetric {
  const UsageWindowMetric({
    required this.id,
    required this.label,
    this.usedPercent,
    this.remainingPercent,
    this.resetsAt,
    this.tone = 'default',
  });

  final String id;
  final String label;
  final double? usedPercent;
  final double? remainingPercent;
  final String? resetsAt;
  final String tone;

  factory UsageWindowMetric.fromJson(Map<String, Object?> json) {
    final used = _optDouble(json, 'usedPercent');
    final remaining = _optDouble(json, 'remainingPercent');
    final normUsed = used != null
        ? used.clamp(0.0, 100.0)
        : (remaining != null ? (100.0 - remaining).clamp(0.0, 100.0) : null);
    final normRemaining = remaining != null
        ? remaining.clamp(0.0, 100.0)
        : (used != null ? (100.0 - used).clamp(0.0, 100.0) : null);
    return UsageWindowMetric(
      id: _optString(json, 'id') ?? '',
      label: _optString(json, 'label') ?? '',
      usedPercent: normUsed,
      remainingPercent: normRemaining,
      resetsAt: _optString(json, 'resetsAt'),
      tone: _optString(json, 'tone') ?? 'default',
    );
  }
}

@immutable
class UsageProviderReport {
  const UsageProviderReport({
    required this.id,
    required this.providerId,
    required this.displayName,
    required this.status,
    this.planLabel,
    this.accountLabel,
    this.windows = const [],
    this.notes = const [],
    this.error,
    this.fetchedAt,
  });

  final String id;
  final String providerId;
  final String displayName;
  final String? planLabel;
  final String? accountLabel;
  final String status; // 'available' | 'unavailable' | 'error'
  final List<UsageWindowMetric> windows;
  final List<String> notes;
  final String? error;
  final int? fetchedAt;

  static const int maxWindowsPerProvider = 12;
  static const int maxNotesPerProvider = 8;

  factory UsageProviderReport.fromJson(Map<String, Object?> json) {
    final rawWindows = json['windows'];
    final rawNotes = json['notes'];
    return UsageProviderReport(
      id: _optString(json, 'id') ?? _optString(json, 'providerId') ?? '',
      providerId: _optString(json, 'providerId') ?? '',
      displayName: _optString(json, 'displayName') ?? _optString(json, 'providerId') ?? '',
      planLabel: _optString(json, 'planLabel'),
      accountLabel: _optString(json, 'accountLabel'),
      status: _optString(json, 'status') ?? 'unavailable',
      windows: rawWindows is List
          ? rawWindows
              .whereType<Map<Object?, Object?>>()
              .take(maxWindowsPerProvider)
              .map((m) => UsageWindowMetric.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      notes: rawNotes is List
          ? rawNotes.whereType<String>().take(maxNotesPerProvider).toList(growable: false)
          : const [],
      error: _optString(json, 'error'),
      fetchedAt: _optInt(json, 'fetchedAt'),
    );
  }
}

@immutable
class UsageLocalSummary {
  const UsageLocalSummary({
    required this.activeThreads,
    required this.totalThreads,
    this.byEngine = const {},
  });

  static const int maxEngines = 32;

  final int activeThreads;
  final int totalThreads;
  final Map<String, int> byEngine;

  factory UsageLocalSummary.fromJson(Map<String, Object?> json) {
    final rawByEngine = json['byEngine'];
    final map = <String, int>{};
    if (rawByEngine is Map<Object?, Object?>) {
      for (final entry in rawByEngine.entries) {
        if (map.length >= maxEngines) break;
        if (entry.key is String && entry.value is int) {
          final key = (entry.key! as String).trim();
          final count = entry.value! as int;
          if (key.isNotEmpty) {
            map[key] = count < 0 ? 0 : count;
          }
        }
      }
    }
    final active = _optInt(json, 'activeThreads') ?? 0;
    final total = _optInt(json, 'totalThreads') ?? 0;
    return UsageLocalSummary(
      activeThreads: active < 0 ? 0 : active,
      totalThreads: total < 0 ? 0 : total,
      byEngine: Map.unmodifiable(map),
    );
  }
}

@immutable
class UsageReportSnapshot {
  const UsageReportSnapshot({
    required this.fetchedAt,
    required this.source,
    this.providers = const [],
    this.localSummary = const UsageLocalSummary(activeThreads: 0, totalThreads: 0),
  });

  static const int maxProviders = 32;

  final int fetchedAt;
  final String source; // 'paseo' | 'acp' | 'demo'
  final List<UsageProviderReport> providers;
  final UsageLocalSummary localSummary;

  factory UsageReportSnapshot.fromJson(Map<String, Object?> json) {
    final rawProviders = json['providers'];
    final rawLocal = _castMapOrNull(json['localSummary']);
    final fetched = _optInt(json, 'fetchedAt') ?? 0;
    return UsageReportSnapshot(
      fetchedAt: fetched < 0 ? 0 : fetched,
      source: _optString(json, 'source') ?? 'acp',
      providers: rawProviders is List
          ? rawProviders
              .whereType<Map<Object?, Object?>>()
              .take(maxProviders)
              .map((m) => UsageProviderReport.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      localSummary: rawLocal != null
          ? UsageLocalSummary.fromJson(rawLocal)
          : const UsageLocalSummary(activeThreads: 0, totalThreads: 0),
    );
  }
}

@immutable
class SessionConfigSnapshot {
  const SessionConfigSnapshot({
    this.currentModelId,
    this.currentModeId,
    this.configOptions = const [],
    this.availableCommands = const [],
    this.contextUsed,
    this.contextSize,
  });

  final String? currentModelId;
  final String? currentModeId;
  final List<ConfigOption> configOptions;
  final List<SlashCommandInfo> availableCommands;
  final int? contextUsed;
  final int? contextSize;

  Map<String, Object?> toJson() => {
        if (currentModelId != null) 'currentModelId': currentModelId,
        if (currentModeId != null) 'currentModeId': currentModeId,
        'configOptions': configOptions.map((o) => o.toJson()).toList(growable: false),
        'availableCommands': availableCommands.map((c) => c.toJson()).toList(growable: false),
        if (contextUsed != null) 'contextUsed': contextUsed,
        if (contextSize != null) 'contextSize': contextSize,
      };

  factory SessionConfigSnapshot.fromJson(Map<String, Object?> json) {
    final rawConfig = json['configOptions'];
    final rawCmds = json['availableCommands'];
    return SessionConfigSnapshot(
      currentModelId: _optString(json, 'currentModelId'),
      currentModeId: _optString(json, 'currentModeId'),
      configOptions: rawConfig is List
          ? rawConfig
              .whereType<Map<Object?, Object?>>()
              .map((m) => ConfigOption.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      availableCommands: rawCmds is List
          ? rawCmds
              .whereType<Map<Object?, Object?>>()
              .map((m) => SlashCommandInfo.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      contextUsed: _optInt(json, 'contextUsed'),
      contextSize: _optInt(json, 'contextSize'),
    );
  }
}

@immutable
class EventRecord {
  const EventRecord({
    required this.seq,
    required this.ts,
    required this.threadId,
    required this.segmentId,
    required this.kind,
    required this.payload,
  });

  final int seq;
  final int ts;
  final String threadId;
  final String segmentId;
  final String kind;
  final Map<String, Object?> payload;

  factory EventRecord.fromJson(Map<String, Object?> json) {
    return EventRecord(
      seq: _reqInt(json, 'seq'),
      ts: _reqInt(json, 'ts'),
      threadId: _reqString(json, 'threadId'),
      segmentId: _reqString(json, 'segmentId'),
      kind: _reqString(json, 'kind'),
      payload: _castMapOrNull(json['payload']) ?? const {},
    );
  }
}

@immutable
class SyncBatch {
  const SyncBatch({
    required this.threadId,
    required this.thread,
    required this.segments,
    required this.events,
    required this.latestSeq,
    required this.pendingPermissions,
    required this.config,
  });

  final String threadId;
  final ThreadSummary thread;
  final List<EngineSegment> segments;
  final List<EventRecord> events;
  final int latestSeq;
  final List<PendingPermission> pendingPermissions;
  final SessionConfigSnapshot config;

  factory SyncBatch.fromJson(Map<String, Object?> json) {
    final rawThreadVal = json['thread'];
    if (rawThreadVal is! Map<Object?, Object?>) {
      throw const FormatException('Missing thread object in sync_batch');
    }
    final rawThread = _castMap(rawThreadVal);
    final rawSegments = json['segments'];
    final rawEvents = json['events'];
    final rawPerms = json['pendingPermissions'];
    final rawConfig = json['config'];
    return SyncBatch(
      threadId: _reqString(json, 'threadId'),
      thread: ThreadSummary.fromJson(rawThread),
      segments: rawSegments is List
          ? rawSegments
              .whereType<Map<Object?, Object?>>()
              .map((m) => EngineSegment.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      events: rawEvents is List
          ? rawEvents
              .whereType<Map<Object?, Object?>>()
              .map((m) => EventRecord.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      latestSeq: _reqInt(json, 'latestSeq'),
      pendingPermissions: rawPerms is List
          ? rawPerms
              .whereType<Map<Object?, Object?>>()
              .map((m) => PendingPermission.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      config: rawConfig is Map<Object?, Object?>
          ? SessionConfigSnapshot.fromJson(_castMap(rawConfig))
          : const SessionConfigSnapshot(),
    );
  }
}

Map<String, Object?> _castMap(Map<Object?, Object?> raw) {
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    if (entry.key is String) {
      out[entry.key! as String] = entry.value;
    }
  }
  return out;
}

Map<String, Object?>? _castMapOrNull(Object? raw) {
  if (raw is Map<Object?, Object?>) return _castMap(raw);
  return null;
}

String _reqString(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v is! String) throw FormatException('Missing string field "$key"');
  return v;
}

String? _optString(Map<String, Object?> json, String key) {
  final v = json[key];
  return v is String ? v : null;
}

int _reqInt(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v is int) return v;
  throw FormatException('Missing int field "$key"');
}

int? _optInt(Map<String, Object?> json, String key) {
  final v = json[key];
  return v is int ? v : null;
}

double? _optDouble(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v is num && v.isFinite) return v.toDouble();
  return null;
}
