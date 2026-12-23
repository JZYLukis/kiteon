import 'package:meta/meta.dart';

import 'protocol_types.dart';

final RegExp _controlCharsRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _httpWithSlashesRe = RegExp(r'^https?://', caseSensitive: false);

String? sanitizeWorkspaceReviewUrl(Object? raw) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.length > 2048 ||
      _controlCharsRe.hasMatch(trimmed) ||
      !_httpWithSlashesRe.hasMatch(trimmed)) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  if (uri.host.isEmpty) return null;
  return uri.toString();
}

@immutable
class BackendCapabilityExtensions {
  const BackendCapabilityExtensions({
    this.workspaceDiff = false,
    this.resolvedByDevice = false,
    this.serverQueue = false,
    this.turnSteering = false,
    this.asyncQuestions = false,
    this.workItems = false,
    this.workItemAttachments = false,
    this.activityCards = false,
  });

  final bool workspaceDiff;
  final bool resolvedByDevice;
  final bool serverQueue;
  final bool turnSteering;
  final bool asyncQuestions;
  final bool workItems;
  final bool workItemAttachments;
  final bool activityCards;

  bool get hasAny =>
      workspaceDiff ||
      resolvedByDevice ||
      serverQueue ||
      turnSteering ||
      asyncQuestions ||
      workItems ||
      workItemAttachments ||
      activityCards;

  Map<String, Object?> toJson() => {
        if (workspaceDiff) 'workspaceDiff': true,
        if (resolvedByDevice) 'resolvedByDevice': true,
        if (serverQueue) 'serverQueue': true,
        if (turnSteering) 'turnSteering': true,
        if (asyncQuestions) 'asyncQuestions': true,
        if (workItems) 'workItems': true,
        if (workItemAttachments) 'workItemAttachments': true,
        if (activityCards) 'activityCards': true,
      };

  static BackendCapabilityExtensions? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    bool readBool(String key) {
      final v = raw[key];
      return v is bool ? v : false;
    }

    final hasKnown = raw['workspaceDiff'] is bool ||
        raw['resolvedByDevice'] is bool ||
        raw['serverQueue'] is bool ||
        raw['turnSteering'] is bool ||
        raw['asyncQuestions'] is bool ||
        raw['workItems'] is bool ||
        raw['workItemAttachments'] is bool ||
        raw['activityCards'] is bool;
    if (!hasKnown) return null;
    return BackendCapabilityExtensions(
      workspaceDiff: readBool('workspaceDiff'),
      resolvedByDevice: readBool('resolvedByDevice'),
      serverQueue: readBool('serverQueue'),
      turnSteering: readBool('turnSteering'),
      asyncQuestions: readBool('asyncQuestions'),
      workItems: readBool('workItems'),
      workItemAttachments: readBool('workItemAttachments'),
      activityCards: readBool('activityCards'),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackendCapabilityExtensions &&
          workspaceDiff == other.workspaceDiff &&
          resolvedByDevice == other.resolvedByDevice &&
          serverQueue == other.serverQueue &&
          turnSteering == other.turnSteering &&
          asyncQuestions == other.asyncQuestions &&
          workItems == other.workItems &&
          workItemAttachments == other.workItemAttachments &&
          activityCards == other.activityCards;

  @override
  int get hashCode => Object.hash(
        workspaceDiff,
        resolvedByDevice,
        serverQueue,
        turnSteering,
        asyncQuestions,
        workItems,
        workItemAttachments,
        activityCards,
      );
}

@immutable
class WorkspaceReviewBadge {
  const WorkspaceReviewBadge({
    required this.kind,
    required this.state,
    this.number,
    this.checks,
    this.url,
  });

  final String kind; // pr | mr
  final int? number;
  final String state; // open | draft | merged | closed | unknown
  final String? checks; // passing | failing | pending
  final String? url;

  Map<String, Object?> toJson() => {
        'kind': kind,
        if (number != null) 'number': number,
        'state': state,
        if (checks != null) 'checks': checks,
        if (url != null) 'url': url,
      };

  static WorkspaceReviewBadge? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawKind = raw['kind'];
    if (rawKind != 'pr' && rawKind != 'mr') return null;
    final rawState = raw['state'];
    final state = (rawState == 'open' ||
            rawState == 'draft' ||
            rawState == 'merged' ||
            rawState == 'closed')
        ? rawState! as String
        : 'unknown';
    final rawChecks = raw['checks'];
    final checks = (rawChecks == 'passing' ||
            rawChecks == 'failing' ||
            rawChecks == 'pending')
        ? rawChecks! as String
        : null;
    final rawNumber = raw['number'];
    final number = rawNumber is int ? rawNumber : null;
    final url = sanitizeWorkspaceReviewUrl(raw['url']);
    return WorkspaceReviewBadge(
      kind: rawKind! as String,
      number: number,
      state: state,
      checks: checks,
      url: url,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceReviewBadge &&
          kind == other.kind &&
          number == other.number &&
          state == other.state &&
          checks == other.checks &&
          url == other.url;

  @override
  int get hashCode => Object.hash(kind, number, state, checks, url);
}

@immutable
class PermissionResolvedDevice {
  const PermissionResolvedDevice({required this.kind, this.name});

  final String kind; // desktop | mobile | other
  final String? name;

  Map<String, Object?> toJson() => {
        'kind': kind,
        if (name != null && name!.isNotEmpty) 'name': name,
      };

  static PermissionResolvedDevice? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawKind = raw['kind'];
    if (rawKind != 'desktop' && rawKind != 'mobile' && rawKind != 'other') {
      return null;
    }
    final rawName = raw['name'];
    String? name;
    if (rawName is String) {
      final trimmed = rawName.trim();
      if (trimmed.isNotEmpty && !_controlCharsRe.hasMatch(trimmed)) {
        name = trimmed.length > 128 ? trimmed.substring(0, 128) : trimmed;
      }
    }
    return PermissionResolvedDevice(kind: rawKind! as String, name: name);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PermissionResolvedDevice &&
          kind == other.kind &&
          name == other.name;

  @override
  int get hashCode => Object.hash(kind, name);
}

@immutable
class WorkspaceChangeEntry {
  const WorkspaceChangeEntry({
    required this.path,
    required this.status,
    required this.area,
    this.oldPath,
    this.additions,
    this.deletions,
    this.binary = false,
  });

  final String path;
  final String? oldPath;
  final String status;
  final String area; // staged | unstaged | untracked | branch
  final int? additions;
  final int? deletions;
  final bool binary;

  Map<String, Object?> toJson() => {
        'path': path,
        if (oldPath != null && oldPath!.isNotEmpty) 'oldPath': oldPath,
        'status': status,
        'area': area,
        if (additions != null) 'additions': additions,
        if (deletions != null) 'deletions': deletions,
        if (binary) 'binary': true,
      };

  static const Set<String> _validStatuses = {
    'modified',
    'added',
    'deleted',
    'renamed',
    'untracked',
    'copied',
    'conflicted',
  };
  static const Set<String> _validAreas = {
    'staged',
    'unstaged',
    'untracked',
    'branch',
  };

  static WorkspaceChangeEntry? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final path = raw['path'];
    if (path is! String || path.isEmpty) return null;
    final rawStatus = raw['status'] is String ? raw['status']! as String : 'modified';
    final rawArea = raw['area'] is String ? raw['area']! as String : 'unstaged';
    final status = _validStatuses.contains(rawStatus) ? rawStatus : 'modified';
    final area = _validAreas.contains(rawArea) ? rawArea : 'unstaged';
    return WorkspaceChangeEntry(
      path: path,
      oldPath: raw['oldPath'] is String ? raw['oldPath']! as String : null,
      status: status,
      area: area,
      additions: raw['additions'] is int ? raw['additions']! as int : null,
      deletions: raw['deletions'] is int ? raw['deletions']! as int : null,
      binary: raw['binary'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceChangeEntry &&
          path == other.path &&
          oldPath == other.oldPath &&
          status == other.status &&
          area == other.area &&
          additions == other.additions &&
          deletions == other.deletions &&
          binary == other.binary;

  @override
  int get hashCode =>
      Object.hash(path, oldPath, status, area, additions, deletions, binary);
}

@immutable
class WorkspaceChangesSnapshot {
  const WorkspaceChangesSnapshot({
    required this.supported,
    this.workspaceId,
    this.branch,
    this.baseRef,
    this.headRef,
    this.truncated = false,
    this.totalCount,
    this.readError,
    this.entries = const [],
  });

  final bool supported;
  final String? workspaceId;
  final String? branch;
  final String? baseRef;
  final String? headRef;
  final bool truncated;
  final int? totalCount;
  final String? readError;
  final List<WorkspaceChangeEntry> entries;

  Map<String, Object?> toJson() => {
        'supported': supported,
        if (workspaceId != null) 'workspaceId': workspaceId,
        if (branch != null) 'branch': branch,
        if (baseRef != null) 'baseRef': baseRef,
        if (headRef != null) 'headRef': headRef,
        if (truncated) 'truncated': true,
        if (totalCount != null) 'totalCount': totalCount,
        if (readError != null) 'readError': readError,
        'entries': entries.map((e) => e.toJson()).toList(growable: false),
      };

  factory WorkspaceChangesSnapshot.fromJson(Map<String, Object?> json) {
    final entries = <WorkspaceChangeEntry>[];
    final rawEntries = json['entries'];
    if (rawEntries is List) {
      for (final item in rawEntries) {
        final parsed = WorkspaceChangeEntry.tryFromJson(item);
        if (parsed != null) entries.add(parsed);
      }
    }
    return WorkspaceChangesSnapshot(
      supported: json['supported'] == true,
      workspaceId: json['workspaceId'] is String ? json['workspaceId']! as String : null,
      branch: json['branch'] is String ? json['branch']! as String : null,
      baseRef: json['baseRef'] is String ? json['baseRef']! as String : null,
      headRef: json['headRef'] is String ? json['headRef']! as String : null,
      truncated: json['truncated'] == true,
      totalCount: json['totalCount'] is int ? json['totalCount']! as int : null,
      readError: json['readError'] is String ? json['readError']! as String : null,
      entries: List.unmodifiable(entries),
    );
  }

  static bool _entriesEqual(
    List<WorkspaceChangeEntry> a,
    List<WorkspaceChangeEntry> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceChangesSnapshot &&
          supported == other.supported &&
          workspaceId == other.workspaceId &&
          branch == other.branch &&
          baseRef == other.baseRef &&
          headRef == other.headRef &&
          truncated == other.truncated &&
          totalCount == other.totalCount &&
          readError == other.readError &&
          _entriesEqual(entries, other.entries);

  @override
  int get hashCode => Object.hash(
        supported,
        workspaceId,
        branch,
        baseRef,
        headRef,
        truncated,
        totalCount,
        readError,
        Object.hashAll(entries),
      );
}

@immutable
class WorkspaceFileDiffResult {
  const WorkspaceFileDiffResult._({
    required this.kind,
    this.diff,
    this.truncated = false,
    this.byteLength,
    this.path,
    this.mimeType,
    this.isImage,
    this.deleted,
    this.maxBytes,
  });

  const WorkspaceFileDiffResult.text({
    required DiffContent diff,
    bool truncated = false,
    int? byteLength,
  }) : this._(
          kind: 'text',
          diff: diff,
          truncated: truncated,
          byteLength: byteLength,
        );

  const WorkspaceFileDiffResult.binary({
    required String path,
    String? mimeType,
    bool? isImage,
    bool? deleted,
  }) : this._(
          kind: 'binary',
          path: path,
          mimeType: mimeType,
          isImage: isImage,
          deleted: deleted,
        );

  const WorkspaceFileDiffResult.tooLarge({
    required String path,
    int? byteLength,
    int? maxBytes,
  }) : this._(
          kind: 'too_large',
          path: path,
          byteLength: byteLength,
          maxBytes: maxBytes,
        );

  final String kind; // text | binary | too_large
  final DiffContent? diff;
  final bool truncated;
  final int? byteLength;
  final String? path;
  final String? mimeType;
  final bool? isImage;
  final bool? deleted;
  final int? maxBytes;

  bool get isText => kind == 'text';
  bool get isBinary => kind == 'binary';
  bool get isTooLarge => kind == 'too_large';

  Map<String, Object?> toJson() => switch (kind) {
        'text' => {
            'kind': 'text',
            if (diff != null) 'diff': diff!.toJson(),
            if (truncated) 'truncated': true,
            if (byteLength != null) 'byteLength': byteLength,
          },
        'binary' => {
            'kind': 'binary',
            'path': path ?? '',
            if (mimeType != null) 'mimeType': mimeType,
            if (isImage != null) 'isImage': isImage,
            if (deleted != null) 'deleted': deleted,
          },
        _ => {
            'kind': 'too_large',
            'path': path ?? '',
            if (byteLength != null) 'byteLength': byteLength,
            if (maxBytes != null) 'maxBytes': maxBytes,
          },
      };

  factory WorkspaceFileDiffResult.fromJson(Map<String, Object?> json) {
    final kind = json['kind'];
    if (kind == 'text') {
      final rawDiff = json['diff'];
      if (rawDiff is! Map<Object?, Object?>) {
        throw const FormatException('WorkspaceFileDiffResult text missing diff');
      }
      final diff = DiffContent.fromJson(
          rawDiff.map((k, v) => MapEntry(k.toString(), v)));
      return WorkspaceFileDiffResult.text(
        diff: diff,
        truncated: json['truncated'] == true,
        byteLength: json['byteLength'] is int ? json['byteLength']! as int : null,
      );
    }
    if (kind == 'binary') {
      return WorkspaceFileDiffResult.binary(
        path: json['path'] is String ? json['path']! as String : '',
        mimeType: json['mimeType'] is String ? json['mimeType']! as String : null,
        isImage: json['isImage'] is bool ? json['isImage']! as bool : null,
        deleted: json['deleted'] is bool ? json['deleted']! as bool : null,
      );
    }
    if (kind == 'too_large') {
      return WorkspaceFileDiffResult.tooLarge(
        path: json['path'] is String ? json['path']! as String : '',
        byteLength: json['byteLength'] is int ? json['byteLength']! as int : null,
        maxBytes: json['maxBytes'] is int ? json['maxBytes']! as int : null,
      );
    }
    throw FormatException('Unknown WorkspaceFileDiffResult kind: $kind');
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceFileDiffResult &&
          kind == other.kind &&
          diff?.path == other.diff?.path &&
          diff?.oldText == other.diff?.oldText &&
          diff?.newText == other.diff?.newText &&
          truncated == other.truncated &&
          byteLength == other.byteLength &&
          path == other.path &&
          mimeType == other.mimeType &&
          isImage == other.isImage &&
          deleted == other.deleted &&
          maxBytes == other.maxBytes;

  @override
  int get hashCode => Object.hash(
        kind,
        diff?.path,
        diff?.oldText,
        diff?.newText,
        truncated,
        byteLength,
        path,
        mimeType,
        isImage,
        deleted,
        maxBytes,
      );
}
