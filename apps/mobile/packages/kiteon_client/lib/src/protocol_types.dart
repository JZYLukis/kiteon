import 'package:meta/meta.dart';

import 'queue_and_async_types.dart';
import 'workspace_diff_types.dart';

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
      message: json['message'] is String
          ? json['message']! as String
          : 'Unknown daemon error',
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
      result: rawResult is Map<String, Object?>
          ? rawResult
          : _castMapOrNull(rawResult),
      error: rawError is Map ? DaemonError.fromJson(_castMap(rawError)) : null,
    );
  }
}

enum VerificationTier {
  gate0Verified('gate0_verified'),
  contractVerified('contract_verified'),
  unverifiedCustom('unverified_custom');

  const VerificationTier(this.wireValue);
  final String wireValue;

  static VerificationTier? tryParse(Object? raw) {
    if (raw is! String) return null;
    switch (raw) {
      case 'gate0_verified':
        return VerificationTier.gate0Verified;
      case 'contract_verified':
        return VerificationTier.contractVerified;
      case 'unverified_custom':
        return VerificationTier.unverifiedCustom;
      default:
        return null;
    }
  }

  static VerificationTier? parseOptionalStrict(Map<String, Object?> json) {
    if (!json.containsKey('verificationTier') || json['verificationTier'] == null) {
      return null;
    }
    final raw = json['verificationTier'];
    final parsed = tryParse(raw);
    if (parsed == null) {
      throw FormatException('Invalid verificationTier: $raw');
    }
    return parsed;
  }
}

@immutable
class EngineRuntimeCapabilities {
  const EngineRuntimeCapabilities({
    this.supportsImages,
    this.supportsLoadSession,
    this.requiresAuth,
    this.authMethods,
    this.probedAt,
  });

  final bool? supportsImages;
  final bool? supportsLoadSession;
  final bool? requiresAuth;
  final List<String>? authMethods;
  final int? probedAt;

  Map<String, Object?> toJson() => {
        if (supportsImages != null) 'supportsImages': supportsImages,
        if (supportsLoadSession != null)
          'supportsLoadSession': supportsLoadSession,
        if (requiresAuth != null) 'requiresAuth': requiresAuth,
        if (authMethods != null) 'authMethods': authMethods,
        if (probedAt != null) 'probedAt': probedAt,
      };

  factory EngineRuntimeCapabilities.fromJson(Map<String, Object?> json) {
    List<String>? authMethods;
    final rawAuth = json['authMethods'];
    if (rawAuth is List) {
      final parsedAuth = rawAuth
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .take(16)
          .toList(growable: false);
      if (parsedAuth.isNotEmpty) {
        authMethods = List.unmodifiable(parsedAuth);
      }
    }
    return EngineRuntimeCapabilities(
      supportsImages:
          json['supportsImages'] is bool ? json['supportsImages'] as bool : null,
      supportsLoadSession: json['supportsLoadSession'] is bool
          ? json['supportsLoadSession'] as bool
          : null,
      requiresAuth:
          json['requiresAuth'] is bool ? json['requiresAuth'] as bool : null,
      authMethods: authMethods,
      probedAt: _optInt(json, 'probedAt'),
    );
  }

  static bool _stringListEquals(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EngineRuntimeCapabilities &&
          supportsImages == other.supportsImages &&
          supportsLoadSession == other.supportsLoadSession &&
          requiresAuth == other.requiresAuth &&
          _stringListEquals(authMethods, other.authMethods) &&
          probedAt == other.probedAt;

  @override
  int get hashCode => Object.hash(
        supportsImages,
        supportsLoadSession,
        requiresAuth,
        authMethods == null ? null : Object.hashAll(authMethods!),
        probedAt,
      );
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
    this.connectorId,
    this.connectorName,
    this.verificationTier,
    this.capabilities,
  });

  final String id;
  final String name;
  final bool isDefault;
  final List<ConfigOptionValue> models;
  final String? defaultModelId;
  final String? lastModelId;
  final int? modelsUpdatedAt;
  final String? connectorId;
  final String? connectorName;
  final VerificationTier? verificationTier;
  final EngineRuntimeCapabilities? capabilities;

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
        if (models.isNotEmpty)
          'models': models.map((m) => m.toJson()).toList(growable: false),
        if (defaultModelId != null) 'defaultModelId': defaultModelId,
        if (lastModelId != null) 'lastModelId': lastModelId,
        if (modelsUpdatedAt != null) 'modelsUpdatedAt': modelsUpdatedAt,
        if (connectorId != null && connectorId!.isNotEmpty)
          'connectorId': connectorId,
        if (connectorName != null && connectorName!.isNotEmpty)
          'connectorName': connectorName,
        if (verificationTier != null)
          'verificationTier': verificationTier!.wireValue,
        if (capabilities != null) 'capabilities': capabilities!.toJson(),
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
    final rawCaps = _castMapOrNull(json['capabilities']);
    return EngineDescriptor(
      id: id,
      name: _optString(json, 'name') ?? id,
      isDefault: json['isDefault'] == true,
      models: models,
      defaultModelId: _optString(json, 'defaultModelId'),
      lastModelId: _optString(json, 'lastModelId'),
      modelsUpdatedAt: _optInt(json, 'modelsUpdatedAt'),
      connectorId: _optTrimmedString(json, 'connectorId'),
      connectorName: _optTrimmedString(json, 'connectorName'),
      verificationTier: VerificationTier.tryParse(json['verificationTier']),
      capabilities:
          rawCaps != null ? EngineRuntimeCapabilities.fromJson(rawCaps) : null,
    );
  }

  static bool _modelsEqual(
      List<ConfigOptionValue> a, List<ConfigOptionValue> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].value != b[i].value ||
          a[i].name != b[i].name ||
          a[i].description != b[i].description) {
        return false;
      }
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EngineDescriptor &&
          id == other.id &&
          name == other.name &&
          isDefault == other.isDefault &&
          _modelsEqual(models, other.models) &&
          defaultModelId == other.defaultModelId &&
          lastModelId == other.lastModelId &&
          modelsUpdatedAt == other.modelsUpdatedAt &&
          connectorId == other.connectorId &&
          connectorName == other.connectorName &&
          verificationTier == other.verificationTier &&
          capabilities == other.capabilities;

  @override
  int get hashCode => Object.hash(
        id,
        name,
        isDefault,
        Object.hashAll(
          models.map((m) => Object.hash(m.value, m.name, m.description)),
        ),
        defaultModelId,
        lastModelId,
        modelsUpdatedAt,
        connectorId,
        connectorName,
        verificationTier,
        capabilities,
      );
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
      throw const FormatException(
          'Missing thread or segment in switch_engine result');
    }
    final rawConfig = _castMapOrNull(json['config']);
    return EngineSwitchResult(
      thread: ThreadSummary.fromJson(rawThread),
      segment: EngineSegment.fromJson(rawSegment),
      config: rawConfig != null
          ? SessionConfigSnapshot.fromJson(rawConfig)
          : const SessionConfigSnapshot(),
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
class ProjectDescriptor {
  const ProjectDescriptor({
    required this.projectId,
    required this.name,
    required this.rootPath,
    this.kind,
    this.connectorId,
    this.connectorName,
  });

  final String projectId;
  final String name;
  final String rootPath;
  final String? kind; // directory | git | non_git
  final String? connectorId;
  final String? connectorName;

  bool get isGit => kind == 'git';

  Map<String, Object?> toJson() => {
        'projectId': projectId,
        'name': name,
        'rootPath': rootPath,
        if (kind != null && kind!.isNotEmpty) 'kind': kind,
        if (connectorId != null && connectorId!.isNotEmpty)
          'connectorId': connectorId,
        if (connectorName != null && connectorName!.isNotEmpty)
          'connectorName': connectorName,
      };

  factory ProjectDescriptor.fromJson(Map<String, Object?> json) {
    final id = _reqString(json, 'projectId').trim();
    if (id.isEmpty) throw const FormatException('Empty projectId');
    final rootPath = _optString(json, 'rootPath') ?? '.';
    final name = _optString(json, 'name')?.trim();
    return ProjectDescriptor(
      projectId: id,
      name: (name != null && name.isNotEmpty) ? name : id,
      rootPath: rootPath,
      kind: _optString(json, 'kind'),
      connectorId: _optTrimmedString(json, 'connectorId'),
      connectorName: _optTrimmedString(json, 'connectorName'),
    );
  }
}

@immutable
class WorkspaceDescriptor {
  const WorkspaceDescriptor({
    required this.workspaceId,
    required this.title,
    required this.cwd,
    required this.kind,
    this.projectId,
    this.projectName,
    this.branch,
    this.pinned = false,
    this.createdAt,
    this.updatedAt,
    this.connectorId,
    this.connectorName,
    this.category,
    this.parentWorkspaceId,
    this.reviewBadge,
    this.dirtyCount,
    this.unread = false,
  });

  final String workspaceId;
  final String title;
  final String cwd;
  final String kind; // directory | worktree
  final String? projectId;
  final String? projectName;
  final String? branch;
  final bool pinned;
  final int? createdAt;
  final int? updatedAt;
  final String? connectorId;
  final String? connectorName;
  final String? category; // project | assistant
  final String? parentWorkspaceId;
  final WorkspaceReviewBadge? reviewBadge;
  final int? dirtyCount;
  final bool unread;

  bool get isWorktree => kind == 'worktree';
  bool get isAssistant => category == 'assistant';

  WorkspaceDescriptor copyWith({
    String? title,
    String? projectName,
    String? branch,
    bool? pinned,
    int? updatedAt,
    String? connectorId,
    String? connectorName,
    String? category,
    String? parentWorkspaceId,
    WorkspaceReviewBadge? reviewBadge,
    int? dirtyCount,
    bool? unread,
  }) =>
      WorkspaceDescriptor(
        workspaceId: workspaceId,
        title: title ?? this.title,
        cwd: cwd,
        kind: kind,
        projectId: projectId,
        projectName: projectName ?? this.projectName,
        branch: branch ?? this.branch,
        pinned: pinned ?? this.pinned,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        connectorId: connectorId ?? this.connectorId,
        connectorName: connectorName ?? this.connectorName,
        category: category ?? this.category,
        parentWorkspaceId: parentWorkspaceId ?? this.parentWorkspaceId,
        reviewBadge: reviewBadge ?? this.reviewBadge,
        dirtyCount: dirtyCount ?? this.dirtyCount,
        unread: unread ?? this.unread,
      );

  Map<String, Object?> toJson() => {
        'workspaceId': workspaceId,
        'title': title,
        'cwd': cwd,
        'kind': kind,
        if (projectId != null && projectId!.isNotEmpty) 'projectId': projectId,
        if (projectName != null && projectName!.isNotEmpty)
          'projectName': projectName,
        if (branch != null && branch!.isNotEmpty) 'branch': branch,
        if (pinned) 'pinned': true,
        if (createdAt != null) 'createdAt': createdAt,
        if (updatedAt != null) 'updatedAt': updatedAt,
        if (connectorId != null && connectorId!.isNotEmpty)
          'connectorId': connectorId,
        if (connectorName != null && connectorName!.isNotEmpty)
          'connectorName': connectorName,
        if (category != null && category!.isNotEmpty) 'category': category,
        if (parentWorkspaceId != null && parentWorkspaceId!.isNotEmpty)
          'parentWorkspaceId': parentWorkspaceId,
        if (reviewBadge != null) 'reviewBadge': reviewBadge!.toJson(),
        if (dirtyCount != null) 'dirtyCount': dirtyCount,
        if (unread) 'unread': true,
      };

  factory WorkspaceDescriptor.fromJson(Map<String, Object?> json) {
    final id = _reqString(json, 'workspaceId').trim();
    if (id.isEmpty) throw const FormatException('Empty workspaceId');
    final rawKind = _optString(json, 'kind');
    final kind = rawKind == 'worktree' ? 'worktree' : 'directory';
    final cwd = _optString(json, 'cwd') ?? '.';
    final title = _optString(json, 'title')?.trim();
    final rawCategory = _optString(json, 'category');
    final category =
        (rawCategory == 'assistant' || rawCategory == 'project')
            ? rawCategory
            : null;
    final rawDirty = _optInt(json, 'dirtyCount');
    return WorkspaceDescriptor(
      workspaceId: id,
      title: (title != null && title.isNotEmpty) ? title : id,
      cwd: cwd,
      kind: kind,
      projectId: _optTrimmedString(json, 'projectId'),
      projectName: _optTrimmedString(json, 'projectName'),
      branch: _optTrimmedString(json, 'branch'),
      pinned: json['pinned'] == true,
      createdAt: _optInt(json, 'createdAt'),
      updatedAt: _optInt(json, 'updatedAt'),
      connectorId: _optTrimmedString(json, 'connectorId'),
      connectorName: _optTrimmedString(json, 'connectorName'),
      category: category,
      parentWorkspaceId: _optTrimmedString(json, 'parentWorkspaceId'),
      reviewBadge: WorkspaceReviewBadge.tryFromJson(json['reviewBadge']),
      dirtyCount: rawDirty != null && rawDirty >= 0 ? rawDirty : null,
      unread: json['unread'] == true,
    );
  }
}

@immutable
class WorkspaceDirectorySnapshot {
  const WorkspaceDirectorySnapshot({
    required this.supported,
    this.projects = const [],
    this.workspaces = const [],
  });

  final bool supported;
  final List<ProjectDescriptor> projects;
  final List<WorkspaceDescriptor> workspaces;

  factory WorkspaceDirectorySnapshot.fromJson(
    Map<String, Object?> json, {
    bool defaultSupported = false,
  }) {
    final supported = json['supported'] is bool
        ? json['supported']! as bool
        : defaultSupported;
    final rawProjects = json['projects'];
    final projects = <ProjectDescriptor>[];
    if (rawProjects is List) {
      for (final item in rawProjects) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          projects.add(ProjectDescriptor.fromJson(_castMap(item)));
        } on FormatException {
          // Skip malformed project entries safely
        }
      }
    }
    final rawWorkspaces = json['workspaces'];
    final workspaces = <WorkspaceDescriptor>[];
    if (rawWorkspaces is List) {
      for (final item in rawWorkspaces) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          workspaces.add(WorkspaceDescriptor.fromJson(_castMap(item)));
        } on FormatException {
          // Skip malformed workspace entries safely
        }
      }
    }
    return WorkspaceDirectorySnapshot(
      supported: supported,
      projects: List.unmodifiable(projects),
      workspaces: List.unmodifiable(workspaces),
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
    this.projectId,
    this.projectName,
    this.workspaceId,
    this.workspaceTitle,
    this.workspaceKind,
    this.branch,
    this.connectorId,
    this.connectorName,
    this.isHomeThread = false,
    this.workspaceCategory,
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
  final String? projectId;
  final String? projectName;
  final String? workspaceId;
  final String? workspaceTitle;
  final String? workspaceKind; // directory | worktree
  final String? branch;
  final String? connectorId;
  final String? connectorName;
  final bool isHomeThread;
  final String? workspaceCategory; // project | assistant

  bool get isAssistantThread => workspaceCategory == 'assistant';

  ThreadSummary copyWith({
    String? title,
    String? status,
    int? latestSeq,
    int? updatedAt,
    String? projectId,
    String? projectName,
    String? workspaceId,
    String? workspaceTitle,
    String? workspaceKind,
    String? branch,
    String? connectorId,
    String? connectorName,
    bool? isHomeThread,
    String? workspaceCategory,
  }) =>
      ThreadSummary(
        threadId: threadId,
        title: title ?? this.title,
        cwd: cwd,
        activeSegmentId: activeSegmentId,
        activeEngineId: activeEngineId,
        status: status ?? this.status,
        latestSeq: latestSeq ?? this.latestSeq,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        projectId: projectId ?? this.projectId,
        projectName: projectName ?? this.projectName,
        workspaceId: workspaceId ?? this.workspaceId,
        workspaceTitle: workspaceTitle ?? this.workspaceTitle,
        workspaceKind: workspaceKind ?? this.workspaceKind,
        branch: branch ?? this.branch,
        connectorId: connectorId ?? this.connectorId,
        connectorName: connectorName ?? this.connectorName,
        isHomeThread: isHomeThread ?? this.isHomeThread,
        workspaceCategory: workspaceCategory ?? this.workspaceCategory,
      );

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
        if (projectId != null && projectId!.isNotEmpty) 'projectId': projectId,
        if (projectName != null && projectName!.isNotEmpty)
          'projectName': projectName,
        if (workspaceId != null && workspaceId!.isNotEmpty)
          'workspaceId': workspaceId,
        if (workspaceTitle != null && workspaceTitle!.isNotEmpty)
          'workspaceTitle': workspaceTitle,
        if (workspaceKind != null && workspaceKind!.isNotEmpty)
          'workspaceKind': workspaceKind,
        if (branch != null && branch!.isNotEmpty) 'branch': branch,
        if (connectorId != null && connectorId!.isNotEmpty)
          'connectorId': connectorId,
        if (connectorName != null && connectorName!.isNotEmpty)
          'connectorName': connectorName,
        if (isHomeThread) 'isHomeThread': true,
        if (workspaceCategory != null && workspaceCategory!.isNotEmpty)
          'workspaceCategory': workspaceCategory,
      };

  factory ThreadSummary.fromJson(Map<String, Object?> json) {
    final rawWsKind = _optString(json, 'workspaceKind');
    final wsKind = (rawWsKind == 'directory' || rawWsKind == 'worktree')
        ? rawWsKind
        : null;
    final rawWsCat = _optString(json, 'workspaceCategory');
    final wsCat = (rawWsCat == 'assistant' || rawWsCat == 'project')
        ? rawWsCat
        : null;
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
      projectId: _optTrimmedString(json, 'projectId'),
      projectName: _optTrimmedString(json, 'projectName'),
      workspaceId: _optTrimmedString(json, 'workspaceId'),
      workspaceTitle: _optTrimmedString(json, 'workspaceTitle'),
      workspaceKind: wsKind,
      branch: _optTrimmedString(json, 'branch'),
      connectorId: _optTrimmedString(json, 'connectorId'),
      connectorName: _optTrimmedString(json, 'connectorName'),
      isHomeThread: json['isHomeThread'] == true,
      workspaceCategory: wsCat,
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
class InteractionQuestionOption {
  const InteractionQuestionOption({
    required this.label,
    this.description,
    this.value,
    this.optionId,
  });

  final String label;
  final String? description;
  final String? value;
  final String? optionId;

  String get effectiveValue =>
      (value != null && value!.trim().isNotEmpty) ? value!.trim() : label;

  Map<String, Object?> toJson() => {
        'label': label,
        if (description != null && description!.isNotEmpty)
          'description': description,
        if (value != null && value!.isNotEmpty) 'value': value,
        if (optionId != null && optionId!.isNotEmpty) 'optionId': optionId,
      };

  static InteractionQuestionOption? tryFromDynamic(Object? raw) {
    if (raw is String) {
      final t = raw.trim();
      if (t.isEmpty) return null;
      return InteractionQuestionOption(label: t);
    }
    if (raw is! Map<Object?, Object?>) return null;
    final map = _castMap(raw);
    final label = _optString(map, 'label')?.trim() ??
        _optString(map, 'name')?.trim() ??
        _optString(map, 'value')?.trim() ??
        '';
    if (label.isEmpty) return null;
    final desc = _optString(map, 'description')?.trim();
    final val = _optString(map, 'value')?.trim();
    final optId = _optString(map, 'optionId')?.trim();
    return InteractionQuestionOption(
      label: label.length > 400 ? label.substring(0, 400) : label,
      description: (desc != null && desc.isNotEmpty)
          ? (desc.length > 800 ? desc.substring(0, 800) : desc)
          : null,
      value: (val != null && val.isNotEmpty)
          ? (val.length > 400 ? val.substring(0, 400) : val)
          : null,
      optionId: (optId != null && optId.isNotEmpty)
          ? (optId.length > 128 ? optId.substring(0, 128) : optId)
          : null,
    );
  }
}

@immutable
class InteractionQuestion {
  const InteractionQuestion({
    required this.question,
    required this.options,
    this.id,
    this.header,
    this.multiSelect = false,
    this.allowOther = true,
  });

  final String? id;
  final String? header;
  final String question;
  final bool multiSelect;
  final bool allowOther;
  final List<InteractionQuestionOption> options;

  String get answerKey =>
      (id != null && id!.trim().isNotEmpty) ? id!.trim() : question;

  Map<String, Object?> toJson() => {
        if (id != null && id!.isNotEmpty) 'id': id,
        if (header != null && header!.isNotEmpty) 'header': header,
        'question': question,
        if (multiSelect) 'multiSelect': true,
        if (!allowOther) 'allowOther': false,
        'options': options.map((o) => o.toJson()).toList(growable: false),
      };

  static InteractionQuestion? tryFromDynamic(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final map = _castMap(raw);
    final qText = _optString(map, 'question')?.trim() ??
        _optString(map, 'prompt')?.trim() ??
        _optString(map, 'title')?.trim() ??
        '';
    if (qText.isEmpty) return null;
    final rawOpts = map['options'];
    final opts = <InteractionQuestionOption>[];
    if (rawOpts is List) {
      for (final item in rawOpts.take(24)) {
        final parsed = InteractionQuestionOption.tryFromDynamic(item);
        if (parsed != null) opts.add(parsed);
      }
    }
    final multi = map['multiSelect'] == true || map['is_multi_select'] == true;
    final allowOther =
        map['allowOther'] != false && map['allow_other'] != false;
    final id = _optString(map, 'id')?.trim();
    final header = _optString(map, 'header')?.trim();
    return InteractionQuestion(
      id: (id != null && id.isNotEmpty)
          ? (id.length > 128 ? id.substring(0, 128) : id)
          : null,
      header: (header != null && header.isNotEmpty)
          ? (header.length > 80 ? header.substring(0, 80) : header)
          : null,
      question: qText.length > 1000 ? qText.substring(0, 1000) : qText,
      multiSelect: multi,
      allowOther: allowOther,
      options: List.unmodifiable(opts),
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
    this.interactionType,
    this.description,
    this.questions = const [],
    this.locations = const [],
    this.diffs = const [],
    this.rawInput,
  });

  final String requestId;
  final String threadId;
  final String segmentId;
  final String? toolCallId;
  final String title;
  final String? kind;
  final String? interactionType; // 'permission' | 'question' | 'plan' | 'mode'
  final String? description;
  final List<InteractionQuestion> questions;
  final List<String> locations;
  final List<DiffContent> diffs;
  final Map<String, Object?>? rawInput;
  final List<PermissionOption> options;
  final int createdAt;

  String get effectiveInteractionType {
    final explicit = interactionType?.trim().toLowerCase();
    if (explicit == 'question' ||
        explicit == 'plan' ||
        explicit == 'mode' ||
        explicit == 'permission') {
      return explicit!;
    }
    if (questions.isNotEmpty) return 'question';
    final lowerKind = kind?.trim().toLowerCase();
    if (lowerKind == 'question' || lowerKind == 'plan' || lowerKind == 'mode') {
      return lowerKind!;
    }
    return 'permission';
  }

  bool get isQuestion => effectiveInteractionType == 'question';
  bool get isPlan => effectiveInteractionType == 'plan';

  factory PendingPermission.fromJson(Map<String, Object?> json) {
    final rawLocations = json['locations'];
    final rawDiffs = json['diffs'];
    final rawOptions = json['options'];
    final rawQuestions = json['questions'];
    final parsedQuestions = <InteractionQuestion>[];
    if (rawQuestions is List) {
      for (final item in rawQuestions.take(16)) {
        final q = InteractionQuestion.tryFromDynamic(item);
        if (q != null) parsedQuestions.add(q);
      }
    }
    final rawDesc = _optString(json, 'description')?.trim();
    final parsedDiffs = <DiffContent>[];
    if (rawDiffs is List) {
      for (final item in rawDiffs) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          parsedDiffs.add(DiffContent.fromJson(_castMap(item)));
        } on FormatException {
          // Ignore malformed individual diff entries
        }
      }
    }
    final parsedOptions = <PermissionOption>[];
    if (rawOptions is List) {
      for (final item in rawOptions) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          parsedOptions.add(PermissionOption.fromJson(_castMap(item)));
        } on FormatException {
          // Ignore malformed individual option entries
        }
      }
    }
    return PendingPermission(
      requestId: _reqString(json, 'requestId'),
      threadId: _reqString(json, 'threadId'),
      segmentId: _reqString(json, 'segmentId'),
      toolCallId: _optString(json, 'toolCallId'),
      title: _reqString(json, 'title'),
      kind: _optString(json, 'kind'),
      interactionType: _optString(json, 'interactionType'),
      description: (rawDesc != null && rawDesc.isNotEmpty)
          ? (rawDesc.length > 16384
              ? '${rawDesc.substring(0, 16384)}\n…'
              : rawDesc)
          : null,
      questions: List.unmodifiable(parsedQuestions),
      locations: rawLocations is List
          ? rawLocations.whereType<String>().toList(growable: false)
          : const [],
      diffs: List.unmodifiable(parsedDiffs),
      rawInput: _parseBoundedRawInput(json['rawInput']),
      options: List.unmodifiable(parsedOptions),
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
    final parsedOpts = <ConfigOptionValue>[];
    if (rawOpts is List) {
      for (final m in rawOpts.whereType<Map<Object?, Object?>>()) {
        try {
          parsedOpts.add(ConfigOptionValue.fromJson(_castMap(m)));
        } on FormatException {
          // Skip malformed optional option value rather than tearing down the session.
        }
      }
    }
    return ConfigOption(
      id: _reqString(json, 'id'),
      name: _reqString(json, 'name'),
      category: _optString(json, 'category'),
      currentValue: _optString(json, 'currentValue') ?? '',
      options: parsedOpts,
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
    this.durationSeconds,
  });

  final String id;
  final String label;
  final double? usedPercent;
  final double? remainingPercent;
  final String? resetsAt;
  final String tone;

  /// Window length in seconds when the upstream source reports it.
  /// `null` when absent or not a positive whole number of seconds.
  final int? durationSeconds;

  factory UsageWindowMetric.fromJson(Map<String, Object?> json) {
    final used = _optDouble(json, 'usedPercent');
    final remaining = _optDouble(json, 'remainingPercent');
    final normUsed = used != null
        ? used.clamp(0.0, 100.0)
        : (remaining != null ? (100.0 - remaining).clamp(0.0, 100.0) : null);
    final normRemaining = remaining != null
        ? remaining.clamp(0.0, 100.0)
        : (used != null ? (100.0 - used).clamp(0.0, 100.0) : null);
    final rawDuration = json['durationSeconds'];
    final duration = rawDuration is num && rawDuration.isFinite && rawDuration == rawDuration.truncate()
        ? rawDuration.toInt()
        : null;
    return UsageWindowMetric(
      id: _optString(json, 'id') ?? '',
      label: _optString(json, 'label') ?? '',
      usedPercent: normUsed,
      remainingPercent: normRemaining,
      resetsAt: _optString(json, 'resetsAt'),
      tone: _optString(json, 'tone') ?? 'default',
      durationSeconds: duration != null && duration > 0 ? duration : null,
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
      displayName: _optString(json, 'displayName') ??
          _optString(json, 'providerId') ??
          '',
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
          ? rawNotes
              .whereType<String>()
              .take(maxNotesPerProvider)
              .toList(growable: false)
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
    this.localSummary =
        const UsageLocalSummary(activeThreads: 0, totalThreads: 0),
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

enum CapabilitySupportLevel {
  native('native'),
  emulated('emulated'),
  partial('partial'),
  unsupported('unsupported');

  const CapabilitySupportLevel(this.wireValue);
  final String wireValue;

  static CapabilitySupportLevel parse(String? raw) {
    switch (raw) {
      case 'native':
        return CapabilitySupportLevel.native;
      case 'emulated':
        return CapabilitySupportLevel.emulated;
      case 'partial':
        return CapabilitySupportLevel.partial;
      case 'unsupported':
        return CapabilitySupportLevel.unsupported;
      default:
        throw FormatException('Invalid capability support level: $raw');
    }
  }
}

enum BackendContinuityMode {
  liveDesktop('live_desktop'),
  headlessLocal('headless_local');

  const BackendContinuityMode(this.wireValue);
  final String wireValue;

  static BackendContinuityMode parse(String? raw) {
    switch (raw) {
      case 'live_desktop':
        return BackendContinuityMode.liveDesktop;
      case 'headless_local':
        return BackendContinuityMode.headlessLocal;
      default:
        throw FormatException('Invalid backend continuity mode: $raw');
    }
  }
}

enum ThreadDeleteSemantics {
  delete('delete'),
  archive('archive');

  const ThreadDeleteSemantics(this.wireValue);
  final String wireValue;

  static ThreadDeleteSemantics parse(String? raw) {
    switch (raw) {
      case 'delete':
        return ThreadDeleteSemantics.delete;
      case 'archive':
        return ThreadDeleteSemantics.archive;
      default:
        throw FormatException('Invalid thread delete semantics: $raw');
    }
  }
}

@immutable
class CapabilityItemStatus {
  const CapabilityItemStatus({
    required this.level,
    this.reason,
  });

  final CapabilitySupportLevel level;
  final String? reason;

  bool get isSupported => level != CapabilitySupportLevel.unsupported;

  Map<String, Object?> toJson() => {
        'level': level.wireValue,
        if (reason != null && reason!.isNotEmpty) 'reason': reason,
      };

  factory CapabilityItemStatus.fromJson(Map<String, Object?> json) {
    final level = CapabilitySupportLevel.parse(_optString(json, 'level'));
    final reason = _optTrimmedString(json, 'reason');
    return CapabilityItemStatus(
      level: level,
      reason: reason != null && reason.length > 512
          ? reason.substring(0, 512)
          : reason,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CapabilityItemStatus &&
          level == other.level &&
          reason == other.reason;

  @override
  int get hashCode => Object.hash(level, reason);
}

@immutable
class BackendCapabilitiesMap {
  const BackendCapabilitiesMap({
    required this.compliantAccess,
    required this.sessionCrud,
    required this.turnStreaming,
    required this.losslessSync,
    required this.liveDesktopContinuity,
    required this.processTransparency,
    required this.structuredDiff,
    required this.permissionApproval,
    required this.runtimeControls,
    required this.imageAttachments,
    required this.historyPagination,
    required this.commandsAndContext,
    required this.workspaceHierarchy,
    required this.crossEngineHandoff,
    required this.providerUsage,
  });

  final CapabilityItemStatus compliantAccess;
  final CapabilityItemStatus sessionCrud;
  final CapabilityItemStatus turnStreaming;
  final CapabilityItemStatus losslessSync;
  final CapabilityItemStatus liveDesktopContinuity;
  final CapabilityItemStatus processTransparency;
  final CapabilityItemStatus structuredDiff;
  final CapabilityItemStatus permissionApproval;
  final CapabilityItemStatus runtimeControls;
  final CapabilityItemStatus imageAttachments;
  final CapabilityItemStatus historyPagination;
  final CapabilityItemStatus commandsAndContext;
  final CapabilityItemStatus workspaceHierarchy;
  final CapabilityItemStatus crossEngineHandoff;
  final CapabilityItemStatus providerUsage;

  Map<String, Object?> toJson() => {
        'compliantAccess': compliantAccess.toJson(),
        'sessionCrud': sessionCrud.toJson(),
        'turnStreaming': turnStreaming.toJson(),
        'losslessSync': losslessSync.toJson(),
        'liveDesktopContinuity': liveDesktopContinuity.toJson(),
        'processTransparency': processTransparency.toJson(),
        'structuredDiff': structuredDiff.toJson(),
        'permissionApproval': permissionApproval.toJson(),
        'runtimeControls': runtimeControls.toJson(),
        'imageAttachments': imageAttachments.toJson(),
        'historyPagination': historyPagination.toJson(),
        'commandsAndContext': commandsAndContext.toJson(),
        'workspaceHierarchy': workspaceHierarchy.toJson(),
        'crossEngineHandoff': crossEngineHandoff.toJson(),
        'providerUsage': providerUsage.toJson(),
      };

  static CapabilityItemStatus _reqItem(Map<String, Object?> json, String key) {
    final raw = _castMapOrNull(json[key]);
    if (raw == null) {
      throw FormatException('Missing capability item "$key"');
    }
    return CapabilityItemStatus.fromJson(raw);
  }

  factory BackendCapabilitiesMap.fromJson(Map<String, Object?> json) {
    return BackendCapabilitiesMap(
      compliantAccess: _reqItem(json, 'compliantAccess'),
      sessionCrud: _reqItem(json, 'sessionCrud'),
      turnStreaming: _reqItem(json, 'turnStreaming'),
      losslessSync: _reqItem(json, 'losslessSync'),
      liveDesktopContinuity: _reqItem(json, 'liveDesktopContinuity'),
      processTransparency: _reqItem(json, 'processTransparency'),
      structuredDiff: _reqItem(json, 'structuredDiff'),
      permissionApproval: _reqItem(json, 'permissionApproval'),
      runtimeControls: _reqItem(json, 'runtimeControls'),
      imageAttachments: _reqItem(json, 'imageAttachments'),
      historyPagination: _reqItem(json, 'historyPagination'),
      commandsAndContext: _reqItem(json, 'commandsAndContext'),
      workspaceHierarchy: _reqItem(json, 'workspaceHierarchy'),
      crossEngineHandoff: _reqItem(json, 'crossEngineHandoff'),
      providerUsage: _reqItem(json, 'providerUsage'),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackendCapabilitiesMap &&
          compliantAccess == other.compliantAccess &&
          sessionCrud == other.sessionCrud &&
          turnStreaming == other.turnStreaming &&
          losslessSync == other.losslessSync &&
          liveDesktopContinuity == other.liveDesktopContinuity &&
          processTransparency == other.processTransparency &&
          structuredDiff == other.structuredDiff &&
          permissionApproval == other.permissionApproval &&
          runtimeControls == other.runtimeControls &&
          imageAttachments == other.imageAttachments &&
          historyPagination == other.historyPagination &&
          commandsAndContext == other.commandsAndContext &&
          workspaceHierarchy == other.workspaceHierarchy &&
          crossEngineHandoff == other.crossEngineHandoff &&
          providerUsage == other.providerUsage;

  @override
  int get hashCode => Object.hashAll([
        compliantAccess,
        sessionCrud,
        turnStreaming,
        losslessSync,
        liveDesktopContinuity,
        processTransparency,
        structuredDiff,
        permissionApproval,
        runtimeControls,
        imageAttachments,
        historyPagination,
        commandsAndContext,
        workspaceHierarchy,
        crossEngineHandoff,
        providerUsage,
      ]);
}

enum ConnectorHealthStatus {
  online('online'),
  offline('offline');

  const ConnectorHealthStatus(this.wireValue);
  final String wireValue;

  static ConnectorHealthStatus parse(String? raw) {
    switch (raw) {
      case 'online':
        return ConnectorHealthStatus.online;
      case 'offline':
        return ConnectorHealthStatus.offline;
      default:
        throw FormatException('Invalid connector status: $raw');
    }
  }
}

@immutable
class ConnectorCapabilitySummary {
  const ConnectorCapabilitySummary({
    required this.connectorId,
    required this.displayName,
    required this.status,
    required this.continuityMode,
    required this.protocolSummary,
    required this.deleteSemantics,
    required this.capabilities,
    this.verificationTier,
    this.extensions,
    this.error,
  });

  final String connectorId;
  final String displayName;
  final ConnectorHealthStatus status;
  final String? error;
  final BackendContinuityMode continuityMode;
  final String protocolSummary;
  final ThreadDeleteSemantics deleteSemantics;
  final VerificationTier? verificationTier;
  final BackendCapabilitiesMap capabilities;
  final BackendCapabilityExtensions? extensions;

  bool get isOnline => status == ConnectorHealthStatus.online;
  bool get isLiveDesktop => continuityMode == BackendContinuityMode.liveDesktop;

  Map<String, Object?> toJson() => {
        'connectorId': connectorId,
        'displayName': displayName,
        'status': status.wireValue,
        if (error != null && error!.isNotEmpty) 'error': error,
        'continuityMode': continuityMode.wireValue,
        'protocolSummary': protocolSummary,
        'deleteSemantics': deleteSemantics.wireValue,
        if (verificationTier != null)
          'verificationTier': verificationTier!.wireValue,
        'capabilities': capabilities.toJson(),
        if (extensions != null) 'extensions': extensions!.toJson(),
      };

  factory ConnectorCapabilitySummary.fromJson(Map<String, Object?> json) {
    final connectorId = _reqString(json, 'connectorId').trim();
    final displayName = _reqString(json, 'displayName').trim();
    final protocolSummary = _reqString(json, 'protocolSummary').trim();
    if (connectorId.isEmpty ||
        displayName.isEmpty ||
        protocolSummary.isEmpty) {
      throw const FormatException(
          'ConnectorCapabilitySummary requires non-empty metadata fields');
    }
    final rawCaps = _castMapOrNull(json['capabilities']);
    if (rawCaps == null) {
      throw const FormatException(
          'ConnectorCapabilitySummary missing capabilities map');
    }
    final err = _optTrimmedString(json, 'error');
    return ConnectorCapabilitySummary(
      connectorId: connectorId,
      displayName: displayName,
      status: ConnectorHealthStatus.parse(_optString(json, 'status')),
      error: err != null && err.length > 512 ? err.substring(0, 512) : err,
      continuityMode:
          BackendContinuityMode.parse(_optString(json, 'continuityMode')),
      protocolSummary: protocolSummary,
      deleteSemantics:
          ThreadDeleteSemantics.parse(_optString(json, 'deleteSemantics')),
      verificationTier: VerificationTier.parseOptionalStrict(json),
      capabilities: BackendCapabilitiesMap.fromJson(rawCaps),
      extensions: BackendCapabilityExtensions.tryFromJson(json['extensions']),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConnectorCapabilitySummary &&
          connectorId == other.connectorId &&
          displayName == other.displayName &&
          status == other.status &&
          error == other.error &&
          continuityMode == other.continuityMode &&
          protocolSummary == other.protocolSummary &&
          deleteSemantics == other.deleteSemantics &&
          verificationTier == other.verificationTier &&
          capabilities == other.capabilities &&
          extensions == other.extensions;

  @override
  int get hashCode => Object.hash(
        connectorId,
        displayName,
        status,
        error,
        continuityMode,
        protocolSummary,
        deleteSemantics,
        verificationTier,
        capabilities,
        extensions,
      );
}

@immutable
class BackendCapabilitiesSnapshot {
  const BackendCapabilitiesSnapshot({
    required this.schemaVersion,
    required this.backendId,
    required this.displayName,
    required this.continuityMode,
    required this.protocolSummary,
    required this.deleteSemantics,
    required this.capabilities,
    this.verificationTier,
    this.extensions,
    this.connectors,
  });

  final int schemaVersion;
  final String backendId;
  final String displayName;
  final BackendContinuityMode continuityMode;
  final String protocolSummary;
  final ThreadDeleteSemantics deleteSemantics;
  final VerificationTier? verificationTier;
  final BackendCapabilitiesMap capabilities;
  final BackendCapabilityExtensions? extensions;
  final List<ConnectorCapabilitySummary>? connectors;

  bool get isLiveDesktop => continuityMode == BackendContinuityMode.liveDesktop;
  bool get isAggregated => connectors != null && connectors!.length >= 2;

  ConnectorCapabilitySummary? connectorById(String? connectorId) {
    final list = connectors;
    if (list == null || connectorId == null || connectorId.isEmpty) return null;
    for (final item in list) {
      if (item.connectorId == connectorId) return item;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'backendId': backendId,
        'displayName': displayName,
        'continuityMode': continuityMode.wireValue,
        'protocolSummary': protocolSummary,
        'deleteSemantics': deleteSemantics.wireValue,
        if (verificationTier != null)
          'verificationTier': verificationTier!.wireValue,
        'capabilities': capabilities.toJson(),
        if (extensions != null) 'extensions': extensions!.toJson(),
        if (connectors != null)
          'connectors':
              connectors!.map((c) => c.toJson()).toList(growable: false),
      };

  factory BackendCapabilitiesSnapshot.fromJson(Map<String, Object?> json) {
    final version = _reqInt(json, 'schemaVersion');
    if (version != 1) {
      throw FormatException('Unsupported capabilities schemaVersion: $version');
    }
    final backendId = _reqString(json, 'backendId').trim();
    final displayName = _reqString(json, 'displayName').trim();
    final protocolSummary = _reqString(json, 'protocolSummary').trim();
    if (backendId.isEmpty || displayName.isEmpty || protocolSummary.isEmpty) {
      throw const FormatException(
          'BackendCapabilitiesSnapshot requires non-empty metadata fields');
    }
    final rawCaps = _castMapOrNull(json['capabilities']);
    if (rawCaps == null) {
      throw const FormatException(
          'BackendCapabilitiesSnapshot missing capabilities map');
    }
    List<ConnectorCapabilitySummary>? connectors;
    final rawConns = json['connectors'];
    if (rawConns is List) {
      final parsed = <ConnectorCapabilitySummary>[];
      for (final item in rawConns.take(32)) {
        final m = _castMapOrNull(item);
        if (m != null) {
          parsed.add(ConnectorCapabilitySummary.fromJson(m));
        }
      }
      connectors = List.unmodifiable(parsed);
    }
    return BackendCapabilitiesSnapshot(
      schemaVersion: version,
      backendId: backendId,
      displayName: displayName,
      continuityMode:
          BackendContinuityMode.parse(_optString(json, 'continuityMode')),
      protocolSummary: protocolSummary,
      deleteSemantics:
          ThreadDeleteSemantics.parse(_optString(json, 'deleteSemantics')),
      verificationTier: VerificationTier.parseOptionalStrict(json),
      capabilities: BackendCapabilitiesMap.fromJson(rawCaps),
      extensions: BackendCapabilityExtensions.tryFromJson(json['extensions']),
      connectors: connectors,
    );
  }

  static bool _connectorsEqual(
    List<ConnectorCapabilitySummary>? a,
    List<ConnectorCapabilitySummary>? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackendCapabilitiesSnapshot &&
          schemaVersion == other.schemaVersion &&
          backendId == other.backendId &&
          displayName == other.displayName &&
          continuityMode == other.continuityMode &&
          protocolSummary == other.protocolSummary &&
          deleteSemantics == other.deleteSemantics &&
          verificationTier == other.verificationTier &&
          capabilities == other.capabilities &&
          extensions == other.extensions &&
          _connectorsEqual(connectors, other.connectors);

  @override
  int get hashCode => Object.hash(
        schemaVersion,
        backendId,
        displayName,
        continuityMode,
        protocolSummary,
        deleteSemantics,
        verificationTier,
        capabilities,
        extensions,
        connectors == null ? null : Object.hashAll(connectors!),
      );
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
        'configOptions':
            configOptions.map((o) => o.toJson()).toList(growable: false),
        'availableCommands':
            availableCommands.map((c) => c.toJson()).toList(growable: false),
        if (contextUsed != null) 'contextUsed': contextUsed,
        if (contextSize != null) 'contextSize': contextSize,
      };

  factory SessionConfigSnapshot.fromJson(Map<String, Object?> json) {
    final rawConfig = json['configOptions'];
    final rawCmds = json['availableCommands'];
    final parsedConfig = <ConfigOption>[];
    if (rawConfig is List) {
      for (final m in rawConfig.whereType<Map<Object?, Object?>>()) {
        try {
          parsedConfig.add(ConfigOption.fromJson(_castMap(m)));
        } on FormatException {
          // Skip malformed optional config entry rather than tearing down the session.
        }
      }
    }
    final parsedCmds = <SlashCommandInfo>[];
    if (rawCmds is List) {
      for (final m in rawCmds.whereType<Map<Object?, Object?>>()) {
        try {
          parsedCmds.add(SlashCommandInfo.fromJson(_castMap(m)));
        } on FormatException {
          // Skip malformed slash command entry (e.g. `{}`) rather than tearing down the session.
        }
      }
    }
    return SessionConfigSnapshot(
      currentModelId: _optString(json, 'currentModelId'),
      currentModeId: _optString(json, 'currentModeId'),
      configOptions: parsedConfig,
      availableCommands: parsedCmds,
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
    this.syncEpoch,
    this.fullReset = false,
    this.hasOlder = false,
    this.historyCursor,
    this.historyError,
    this.hasServerQueue = false,
    this.serverQueue,
    this.hasAsyncQuestion = false,
    this.asyncQuestion,
  });

  final String threadId;
  final ThreadSummary thread;
  final List<EngineSegment> segments;
  final List<EventRecord> events;
  final int latestSeq;
  final List<PendingPermission> pendingPermissions;
  final SessionConfigSnapshot config;
  final String? syncEpoch;
  final bool fullReset;
  final bool hasOlder;
  final String? historyCursor;
  final String? historyError;
  final bool hasServerQueue;
  final ServerQueueSnapshot? serverQueue;
  final bool hasAsyncQuestion;
  final AsyncQuestionNotice? asyncQuestion;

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
      syncEpoch: _optString(json, 'syncEpoch'),
      fullReset: json['fullReset'] == true,
      hasOlder: json['hasOlder'] == true,
      historyCursor: _optString(json, 'historyCursor'),
      hasServerQueue: json.containsKey('serverQueue'),
      serverQueue: ServerQueueSnapshot.tryFromJson(json['serverQueue']),
      hasAsyncQuestion: json.containsKey('asyncQuestion'),
      asyncQuestion: AsyncQuestionNotice.tryFromJson(json['asyncQuestion']),
    );
  }

  SyncBatch withRecoveredHistory(List<EventRecord> events,
      {ThreadSummary? latestThread}) {
    return SyncBatch(
      threadId: threadId,
      thread: latestThread ?? thread,
      segments: segments,
      events: events,
      latestSeq: latestSeq,
      pendingPermissions: pendingPermissions,
      config: config,
      syncEpoch: syncEpoch,
      fullReset: true,
      hasServerQueue: hasServerQueue,
      serverQueue: serverQueue,
      hasAsyncQuestion: hasAsyncQuestion,
      asyncQuestion: asyncQuestion,
    );
  }

  SyncBatch withThreadSummary(ThreadSummary latestThread) {
    final useLatest = latestThread.threadId == threadId &&
        (latestThread.latestSeq > thread.latestSeq ||
            (latestThread.latestSeq == thread.latestSeq &&
                latestThread.updatedAt >= thread.updatedAt));
    return SyncBatch(
      threadId: threadId,
      thread: useLatest ? latestThread : thread,
      segments: segments,
      events: events,
      latestSeq: latestSeq,
      pendingPermissions: pendingPermissions,
      config: config,
      syncEpoch: syncEpoch,
      fullReset: fullReset,
      hasOlder: hasOlder,
      historyCursor: historyCursor,
      historyError: historyError,
      hasServerQueue: hasServerQueue,
      serverQueue: serverQueue,
      hasAsyncQuestion: hasAsyncQuestion,
      asyncQuestion: asyncQuestion,
    );
  }

  SyncBatch withHistoryError(String message) {
    return SyncBatch(
      threadId: threadId,
      thread: thread,
      segments: segments,
      events: events,
      latestSeq: latestSeq,
      pendingPermissions: pendingPermissions,
      config: config,
      syncEpoch: syncEpoch,
      fullReset: fullReset,
      hasOlder: true,
      historyCursor: historyCursor,
      historyError: message,
      hasServerQueue: hasServerQueue,
      serverQueue: serverQueue,
      hasAsyncQuestion: hasAsyncQuestion,
      asyncQuestion: asyncQuestion,
    );
  }
}

@immutable
class ThreadHistoryPage {
  const ThreadHistoryPage({
    required this.threadId,
    required this.events,
    required this.hasOlder,
    this.nextCursor,
    this.syncEpoch,
  });

  final String threadId;
  final List<EventRecord> events;
  final bool hasOlder;
  final String? nextCursor;
  final String? syncEpoch;

  factory ThreadHistoryPage.fromJson(Map<String, Object?> json) {
    final rawEvents = json['events'];
    return ThreadHistoryPage(
      threadId: _reqString(json, 'threadId'),
      events: rawEvents is List
          ? rawEvents
              .whereType<Map<Object?, Object?>>()
              .map((m) => EventRecord.fromJson(_castMap(m)))
              .toList(growable: false)
          : const [],
      hasOlder: json['hasOlder'] == true,
      nextCursor: _optString(json, 'nextCursor'),
      syncEpoch: _optString(json, 'syncEpoch'),
    );
  }
}

Map<String, Object?>? _parseBoundedRawInput(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  final out = <String, Object?>{};
  var count = 0;
  for (final entry in raw.entries) {
    if (count >= 24) break;
    final key = entry.key?.toString().trim() ?? '';
    if (key.isEmpty) continue;
    final val = entry.value;
    if (val is String) {
      out[key] = val.length > 2048 ? '${val.substring(0, 2048)}…' : val;
    } else if (val is num || val is bool || val == null) {
      out[key] = val;
    } else if (val is List) {
      final list = <Object?>[];
      for (final item in val.take(16)) {
        if (item is String) {
          list.add(item.length > 400 ? '${item.substring(0, 400)}…' : item);
        } else if (item is num || item is bool || item == null) {
          list.add(item);
        } else if (item is Map<Object?, Object?>) {
          final inner = <String, Object?>{};
          for (final kv in item.entries.take(8)) {
            final ik = kv.key?.toString() ?? '';
            final iv = kv.value;
            if (ik.isEmpty) continue;
            if (iv is String) {
              inner[ik] = iv.length > 300 ? '${iv.substring(0, 300)}…' : iv;
            } else if (iv is num || iv is bool || iv == null) {
              inner[ik] = iv;
            }
          }
          if (inner.isNotEmpty) {
            list.add(Map<String, Object?>.unmodifiable(inner));
          }
        }
      }
      out[key] = List<Object?>.unmodifiable(list);
    } else if (val is Map<Object?, Object?>) {
      final inner = <String, Object?>{};
      for (final kv in val.entries.take(12)) {
        final ik = kv.key?.toString() ?? '';
        final iv = kv.value;
        if (ik.isEmpty) continue;
        if (iv is String) {
          inner[ik] = iv.length > 500 ? '${iv.substring(0, 500)}…' : iv;
        } else if (iv is num || iv is bool || iv == null) {
          inner[ik] = iv;
        }
      }
      if (inner.isNotEmpty) out[key] = Map<String, Object?>.unmodifiable(inner);
    }
    count += 1;
  }
  return out.isEmpty ? null : Map<String, Object?>.unmodifiable(out);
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

String? _optTrimmedString(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v is! String) return null;
  final trimmed = v.trim();
  return trimmed.isEmpty ? null : trimmed;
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
