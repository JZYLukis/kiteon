import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../state/send_queue_store.dart';
import '../state/session_controller.dart';
import 'conversation_handoff_sheet.dart';
import 'conversation_helpers.dart';
import 'diff_viewer_page.dart';
import 'image_annotator_page.dart';
import 'session_controls_sheet.dart';

void openConversationFullDiff(
  BuildContext context, {
  required List<DiffContent> diffs,
  required KiteonStrings strings,
  required bool codeHighlightEnabled,
  String? initialPath,
  void Function(List<DiffContent> diffs, {String? initialPath})? onInspectDiff,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  if (onInspectDiff != null) {
    onInspectDiff(diffs, initialPath: initialPath);
    return;
  }
  Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => DiffViewerPage(
        diffs: diffs,
        strings: strings,
        initialPath: initialPath,
        codeHighlightEnabled: codeHighlightEnabled,
      ),
    ),
  );
}

Future<void> runEngineHandoffFlow(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  required String? Function() getEffectiveThreadId,
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  if (!controller.isConnected ||
      !controller.supportsCrossEngineHandoffFor(thread) ||
      controller.enginesForThread(thread).length < 2) {
    return;
  }
  final origHostKey = controller.activeHostKey;
  final origThreadId = thread.threadId;
  final res = await showEngineHandoffSheet(
    context,
    controller: controller,
    thread: thread,
    strings: strings,
  );
  if (!context.mounted ||
      res == null ||
      controller.activeHostKey != origHostKey ||
      getEffectiveThreadId() != origThreadId) {
    return;
  }
  final ok = await controller.switchEngine(
    res.engineId,
    modelId: res.modelId,
    includeHandoffContext: res.includeHandoffContext,
    handoffNote: res.handoffNote.isEmpty ? null : res.handoffNote,
  );
  if (ok) {
    unawaited(HapticFeedback.lightImpact());
  }
}

void openConversationSessionControls(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  required ThreadSummary? Function() getEffectiveThread,
  required Future<void> Function(ThreadSummary liveThread) onOpenEngineHandoff,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  if (!controller.isConnected) return;
  unawaited(
    showSessionControlsSheet(
      context: context,
      controller: controller,
      thread: thread,
      strings: strings,
      onOpenEngineHandoff: () {
        if (!context.mounted) return;
        final live = getEffectiveThread();
        if (live == null || live.threadId != thread.threadId) return;
        unawaited(onOpenEngineHandoff(live));
      },
    ),
  );
}

void openConversationModePicker(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  if (!controller.isConnected) return;
  unawaited(
    showModePickerSheet(
      context: context,
      controller: controller,
      thread: thread,
      strings: strings,
    ),
  );
}

Future<PendingAttachment?> pickAndValidateAttachment({
  required SessionController controller,
  required ThreadSummary? effectiveThread,
  required String? Function() getEffectiveThreadId,
  required bool Function() isMounted,
  required List<PendingAttachment> existingAttachments,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
  ImagePickerCallback? onPickImage,
}) async {
  if (!controller.supportsImageAttachmentsFor(effectiveThread)) return null;
  if (existingAttachments.length >= maxPromptAttachments) {
    onNotice(strings.attachmentLimitError);
    return null;
  }
  final origHostKey = controller.activeHostKey;
  final origThreadId = getEffectiveThreadId();
  PickedImageData? picked;
  try {
    if (onPickImage != null) {
      picked = await onPickImage();
    } else {
      final xfile = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
      if (xfile == null) return null;
      final bytes = await xfile.readAsBytes();
      final detected = detectAllowedImageMime(bytes);
      if (detected == null) {
        onNotice(strings.attachmentUnsupportedError);
        return null;
      }
      picked = PickedImageData(
          bytes: bytes, mimeType: detected, fileName: xfile.name);
    }
  } catch (_) {
    return null;
  }
  if (!isMounted() ||
      picked == null ||
      controller.activeHostKey != origHostKey ||
      getEffectiveThreadId() != origThreadId) {
    return null;
  }

  final detectedMime = detectAllowedImageMime(picked.bytes) ??
      (allowedImageMimeTypes.contains(picked.mimeType)
          ? picked.mimeType
          : null);
  if (detectedMime == null) {
    onNotice(strings.attachmentUnsupportedError);
    return null;
  }
  final b64Len = ((picked.bytes.length + 2) ~/ 3) * 4;
  if (b64Len == 0 || b64Len > maxAttachmentBase64Chars) {
    onNotice(strings.attachmentTooLargeError);
    return null;
  }
  final currentTotal = existingAttachments.fold<int>(
    0,
    (sum, a) => sum + ((a.bytes.length + 2) ~/ 3) * 4,
  );
  if (currentTotal + b64Len > maxTotalAttachmentsBase64Chars) {
    onNotice(strings.attachmentTooLargeError);
    return null;
  }
  return PendingAttachment(
    bytes: picked.bytes,
    mimeType: detectedMime,
    fileName: sanitizeAttachmentName(picked.fileName, detectedMime),
  );
}

Future<PendingAttachment?> annotateAndValidateAttachment(
  BuildContext context, {
  required int index,
  required SessionController controller,
  required String? Function() getEffectiveThreadId,
  required List<PendingAttachment> existingAttachments,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  if (index < 0 || index >= existingAttachments.length) return null;
  final origHostKey = controller.activeHostKey;
  final origThreadId = getEffectiveThreadId();
  final original = existingAttachments[index];
  final annotated = await Navigator.of(context).push<Uint8List>(
    MaterialPageRoute<Uint8List>(
      builder: (_) => ImageAnnotatorPage(
        imageBytes: original.bytes,
        strings: strings,
      ),
    ),
  );
  if (!context.mounted ||
      annotated == null ||
      identical(annotated, original.bytes) ||
      controller.activeHostKey != origHostKey ||
      getEffectiveThreadId() != origThreadId) {
    return null;
  }
  final b64Len = ((annotated.length + 2) ~/ 3) * 4;
  if (b64Len > maxAttachmentBase64Chars) {
    onNotice(strings.attachmentTooLargeError);
    return null;
  }
  var otherTotal = 0;
  for (var i = 0; i < existingAttachments.length; i++) {
    if (i == index) continue;
    otherTotal += ((existingAttachments[i].bytes.length + 2) ~/ 3) * 4;
  }
  if (otherTotal + b64Len > maxTotalAttachmentsBase64Chars) {
    onNotice(strings.attachmentTooLargeError);
    return null;
  }
  final mime = detectAllowedImageMime(annotated) ?? 'image/png';
  final nextName = original.fileName.endsWith('.png')
      ? original.fileName
      : '${original.fileName.replaceAll(RegExp(r'\.[^.]+$'), '')}.png';
  return PendingAttachment(
    bytes: annotated,
    mimeType: mime,
    fileName: sanitizeAttachmentName(nextName, mime),
  );
}

Future<({String text, List<PendingAttachment> attachments})?>
    restoreQueuedPromptForEdit({
  required QueuedPrompt item,
  required SessionController controller,
  required String? Function() getEffectiveThreadId,
  required ThreadSummary? Function() getEffectiveThread,
  required bool Function() isMounted,
  required KiteonStrings strings,
  required ValueChanged<String> onNotice,
}) async {
  final queue = controller.sendQueueStore;
  if (queue == null) return null;
  final origHostKey = controller.activeHostKey;
  final origThreadId = getEffectiveThreadId();
  final preThread = getEffectiveThread();
  if (preThread == null) return null;
  if (item.attachments.isNotEmpty &&
      !controller.supportsImageAttachmentsFor(preThread)) {
    if (isMounted()) {
      onNotice(strings.queueEditAttachmentsUnsupportedError);
    }
    return null;
  }
  await queue.remove(item.id);
  final postThread = getEffectiveThread();
  if (!isMounted() ||
      controller.activeHostKey != origHostKey ||
      getEffectiveThreadId() != origThreadId ||
      postThread == null ||
      (item.attachments.isNotEmpty &&
          !controller.supportsImageAttachmentsFor(postThread))) {
    await queue.requeueFront(item);
    if (isMounted() &&
        item.attachments.isNotEmpty &&
        postThread != null &&
        !controller.supportsImageAttachmentsFor(postThread)) {
      onNotice(strings.queueEditAttachmentsUnsupportedError);
    }
    return null;
  }
  final restored = <PendingAttachment>[];
  for (final a in item.attachments) {
    try {
      restored.add(PendingAttachment(
        bytes: Uint8List.fromList(base64Decode(a.data)),
        mimeType: a.mimeType,
        fileName: sanitizeAttachmentName(a.fileName, a.mimeType),
      ));
    } catch (_) {
      // handled below
    }
  }
  if (item.attachments.isNotEmpty &&
      restored.length < item.attachments.length) {
    await queue.requeueFront(item);
    if (isMounted()) {
      onNotice(strings.queueEditAttachmentsUnsupportedError);
    }
    return null;
  }
  return (
    text: item.text,
    attachments: restored.take(maxPromptAttachments).toList(growable: false),
  );
}
