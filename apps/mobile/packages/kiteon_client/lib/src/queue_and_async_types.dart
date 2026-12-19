import 'package:meta/meta.dart';

const int kMaxServerQueueItems = 64;
const int kMaxQueueReturnedReasonChars = 256;
const int kMaxQueueEditTextBytes = 256 * 1024;
const int kMaxAsyncQuestionTextChars = 4096;

@immutable
class ServerQueuedMessageItem {
  const ServerQueuedMessageItem({
    required this.messageId,
    required this.position,
    required this.text,
    this.attachmentCount,
    this.state = 'waiting',
    this.steers = false,
    this.paused = false,
    this.returnedReason,
    this.sendActionHint,
    this.editable = false,
  });

  final String messageId;
  final int position;
  final String text;
  final int? attachmentCount;
  final String state; // waiting | returned
  final bool steers;
  final bool paused;
  final String? returnedReason;
  final String? sendActionHint; // steer | interrupt | send
  final bool editable;

  bool get isReturned => state == 'returned';

  Map<String, Object?> toJson() => {
        'messageId': messageId,
        'position': position,
        'text': text,
        if (attachmentCount != null && attachmentCount! > 0)
          'attachmentCount': attachmentCount,
        'state': state,
        if (steers) 'steers': true,
        if (paused) 'paused': true,
        if (returnedReason != null && returnedReason!.isNotEmpty)
          'returnedReason': returnedReason,
        if (sendActionHint != null) 'sendActionHint': sendActionHint,
        'editable': editable,
      };

  static ServerQueuedMessageItem? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawId = raw['messageId'];
    if (rawId is! String || rawId.isEmpty) return null;
    final rawPos = raw['position'];
    final pos = rawPos is int && rawPos >= 0 ? rawPos : 0;
    final text = raw['text'] is String ? raw['text']! as String : '';
    final rawAtt = raw['attachmentCount'];
    final att = rawAtt is int && rawAtt > 0 ? rawAtt : null;
    final rawState = raw['state'];
    final state = rawState == 'returned' ? 'returned' : 'waiting';
    final rawReason = raw['returnedReason'];
    String? returnedReason;
    if (rawReason is String && rawReason.isNotEmpty) {
      returnedReason = rawReason.length > kMaxQueueReturnedReasonChars
          ? rawReason.substring(0, kMaxQueueReturnedReasonChars)
          : rawReason;
    }
    final rawHint = raw['sendActionHint'];
    final hint = (rawHint == 'steer' || rawHint == 'interrupt' || rawHint == 'send')
        ? rawHint! as String
        : null;
    return ServerQueuedMessageItem(
      messageId: rawId,
      position: pos,
      text: text,
      attachmentCount: att,
      state: state,
      steers: raw['steers'] == true,
      paused: raw['paused'] == true,
      returnedReason: returnedReason,
      sendActionHint: hint,
      editable: raw['editable'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ServerQueuedMessageItem &&
          messageId == other.messageId &&
          position == other.position &&
          text == other.text &&
          attachmentCount == other.attachmentCount &&
          state == other.state &&
          steers == other.steers &&
          paused == other.paused &&
          returnedReason == other.returnedReason &&
          sendActionHint == other.sendActionHint &&
          editable == other.editable;

  @override
  int get hashCode => Object.hash(
        messageId,
        position,
        text,
        attachmentCount,
        state,
        steers,
        paused,
        returnedReason,
        sendActionHint,
        editable,
      );
}

@immutable
class ServerQueueSnapshot {
  const ServerQueueSnapshot({
    this.items = const [],
    this.pausedReason,
    this.nextMessageId,
    this.steeringMode,
  });

  final List<ServerQueuedMessageItem> items;
  final String? pausedReason; // stopped | failed | restarted | other | null
  final String? nextMessageId;
  final String? steeringMode; // inject | queue

  bool get isEmpty => items.isEmpty && !isPaused;
  bool get isPaused => pausedReason != null && pausedReason!.isNotEmpty;

  Map<String, Object?> toJson() => {
        'items': items.map((e) => e.toJson()).toList(growable: false),
        'pausedReason': pausedReason,
        'nextMessageId': nextMessageId,
        if (steeringMode != null) 'steeringMode': steeringMode,
      };

  static ServerQueueSnapshot? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawItems = raw['items'];
    final items = <ServerQueuedMessageItem>[];
    if (rawItems is List) {
      for (final entry in rawItems) {
        if (items.length >= kMaxServerQueueItems) break;
        final parsed = ServerQueuedMessageItem.tryFromJson(entry);
        if (parsed != null) items.add(parsed);
      }
    }
    final rawPause = raw['pausedReason'];
    String? pausedReason;
    if (rawPause is String && rawPause.isNotEmpty) {
      pausedReason = (rawPause == 'stopped' ||
              rawPause == 'failed' ||
              rawPause == 'restarted')
          ? rawPause
          : 'other';
    }
    final rawNext = raw['nextMessageId'];
    final nextMessageId =
        rawNext is String && rawNext.isNotEmpty ? rawNext : null;
    final rawSteering = raw['steeringMode'];
    final steeringMode =
        (rawSteering == 'inject' || rawSteering == 'queue')
            ? rawSteering! as String
            : null;
    return ServerQueueSnapshot(
      items: List.unmodifiable(items),
      pausedReason: pausedReason,
      nextMessageId: nextMessageId,
      steeringMode: steeringMode,
    );
  }

  static bool _itemsEqual(
    List<ServerQueuedMessageItem> a,
    List<ServerQueuedMessageItem> b,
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
      other is ServerQueueSnapshot &&
          _itemsEqual(items, other.items) &&
          pausedReason == other.pausedReason &&
          nextMessageId == other.nextMessageId &&
          steeringMode == other.steeringMode;

  @override
  int get hashCode => Object.hash(
        Object.hashAll(items),
        pausedReason,
        nextMessageId,
        steeringMode,
      );
}

@immutable
class AsyncQuestionNotice {
  const AsyncQuestionNotice({
    required this.itemId,
    required this.text,
    this.nonBlocking = true,
    this.createdAt,
  });

  final String itemId;
  final String text;
  final bool nonBlocking;
  final int? createdAt;

  Map<String, Object?> toJson() => {
        'itemId': itemId,
        'text': text,
        'nonBlocking': true,
        if (createdAt != null) 'createdAt': createdAt,
      };

  static AsyncQuestionNotice? tryFromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawId = raw['itemId'];
    final rawText = raw['text'];
    if (rawId is! String || rawId.isEmpty || rawText is! String || rawText.isEmpty) {
      return null;
    }
    final text = rawText.length > kMaxAsyncQuestionTextChars
        ? rawText.substring(0, kMaxAsyncQuestionTextChars)
        : rawText;
    final createdAt = raw['createdAt'] is int ? raw['createdAt']! as int : null;
    return AsyncQuestionNotice(
      itemId: rawId,
      text: text,
      nonBlocking: true,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AsyncQuestionNotice &&
          itemId == other.itemId &&
          text == other.text &&
          nonBlocking == other.nonBlocking &&
          createdAt == other.createdAt;

  @override
  int get hashCode => Object.hash(itemId, text, nonBlocking, createdAt);
}
