import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/server_queue_controller.dart';

const int _kMaxQueueEditTextBytes = 256 * 1024;

/// Displays server-side queued prompts (distinct from local offline [QueueStrip])
/// with steer / interrupt & send, reorder, edit, delete, and paused-queue resume.
class ServerQueueSection extends StatelessWidget {
  const ServerQueueSection({
    super.key,
    required this.threadId,
    required this.snapshot,
    required this.controller,
    required this.strings,
    this.activeHostKey,
    this.getCurrentHostKey,
    this.maxListHeight = 140,
    this.embedInOuterScroll = false,
  });

  final String threadId;
  final ServerQueueSnapshot snapshot;
  final ServerQueueController controller;
  final KiteonStrings strings;
  final String? activeHostKey;
  final String? Function()? getCurrentHostKey;
  final double maxListHeight;

  /// When true, renders queue items without an independent vertical scrollable
  /// so drags anywhere on queue rows drive the enclosing outer scroll view.
  final bool embedInOuterScroll;

  String _sendLabel(ServerQueuedMessageItem item) {
    switch (item.sendActionHint) {
      case 'steer':
        return strings.serverQueueSteerLabel;
      case 'interrupt':
        return strings.serverQueueInterruptLabel;
      default:
        return strings.serverQueueSendNowLabel;
    }
  }

  String _pauseReasonLabel(String reason) {
    switch (reason) {
      case 'stopped':
        return strings.serverQueuePausedStopped;
      case 'failed':
        return strings.serverQueuePausedFailed;
      case 'restarted':
        return strings.serverQueuePausedRestarted;
      default:
        return strings.serverQueuePausedOther;
    }
  }

  Future<void> _openEditDialog(
    BuildContext context,
    ServerQueuedMessageItem item,
  ) async {
    final startEpoch = controller.epoch;
    final startHost = getCurrentHostKey?.call() ?? activeHostKey;
    final updated = await showDialog<String>(
      context: context,
      builder: (ctx) => _ServerQueueEditDialog(
        item: item,
        strings: strings,
      ),
    );
    if (updated == null || updated.trim().isEmpty) return;
    if (!context.mounted) return;
    final currentHost = getCurrentHostKey?.call() ?? activeHostKey;
    if (controller.epoch != startEpoch || currentHost != startHost) return;
    await controller.editItem(
      threadId,
      item.messageId,
      updated,
      expectedEpoch: startEpoch,
    );
  }

  Future<void> _handleSendAction(
    BuildContext context,
    ServerQueuedMessageItem item,
  ) async {
    if (item.sendActionHint == 'interrupt') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(strings.serverQueueInterruptConfirmTitle),
          content: Text(strings.serverQueueInterruptConfirmBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              key: Key('server_queue_interrupt_confirm_${item.messageId}'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(strings.serverQueueInterruptLabel),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    await controller.sendNow(threadId, item.messageId);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final error = controller.errorFor(threadId);
        if (snapshot.isEmpty && (error == null || error.isEmpty)) {
          return const SizedBox.shrink();
        }
        final resumeBusy = controller.isResumeBusy(threadId);
        return Semantics(
          container: true,
          liveRegion: error != null && error.isNotEmpty,
          child: Container(
            key: const Key('server_queue_section'),
            width: double.infinity,
            decoration: BoxDecoration(
              color: c.card,
              border: Border(
                top: BorderSide(color: c.brandAccent.withValues(alpha: 0.45)),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.cloud_queue_outlined,
                        size: 14, color: c.brandAccentBright),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        strings.serverQueueTitle(snapshot.items.length),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.brandAccentBright,
                        ),
                      ),
                    ),
                    if (snapshot.isPaused)
                      TextButton.icon(
                        key: const Key('server_queue_resume_btn'),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          minimumSize: const Size(0, 30),
                        ),
                        onPressed: resumeBusy
                            ? null
                            : () => controller.resumeQueue(threadId),
                        icon: const Icon(Icons.play_arrow, size: 15),
                        label: Text(
                          strings.serverQueueResumeLabel,
                          style: const TextStyle(fontSize: AppType.uiXs),
                        ),
                      ),
                  ],
                ),
                if (snapshot.isPaused)
                  Padding(
                    padding: const EdgeInsets.only(top: 2, bottom: 4),
                    child: Text(
                      _pauseReasonLabel(snapshot.pausedReason!),
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.interactionAskForeground,
                      ),
                    ),
                  ),
                if (error != null && error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            formatUserFriendlyError(error, strings),
                            key: const Key('server_queue_error_text'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          constraints:
                              const BoxConstraints(minWidth: 28, minHeight: 28),
                          padding: EdgeInsets.zero,
                          tooltip: strings.serverQueueDismissErrorTooltip,
                          icon: const Icon(Icons.close, size: 14),
                          onPressed: () => controller.clearError(threadId),
                        ),
                      ],
                    ),
                  ),
                if (snapshot.items.isNotEmpty)
                  Builder(
                    builder: (context) {
                      Widget buildItems(BoxConstraints constraints) {
                        final textScale =
                            MediaQuery.textScalerOf(context).scale(1.0);
                        Widget buildItemRow(int idx) {
                          final item = snapshot.items[idx];
                          final compact =
                              constraints.maxWidth < 360 * textScale ||
                                  (item.sendActionHint == 'interrupt' &&
                                      constraints.maxWidth < 430 * textScale);
                          final busy = controller.isMessageBusy(
                              threadId, item.messageId);
                          final canMoveUp = idx > 0 && !busy;
                          final canMoveDown =
                              idx < snapshot.items.length - 1 && !busy;
                          final preview = item.text.trim().isNotEmpty
                              ? item.text.trim()
                              : strings.queuedImagesPlaceholder(
                                  item.attachmentCount ?? 0,
                                );
                          final metaParts = <String>[
                            if (item.steers) strings.serverQueueSteerBadge,
                            if (item.isReturned)
                              item.returnedReason ??
                                  strings.serverQueueReturnedBadge,
                            if (item.paused) strings.serverQueueItemPausedBadge,
                            if ((item.attachmentCount ?? 0) > 0)
                              strings.serverQueueAttachmentCount(
                                  item.attachmentCount!),
                          ];
                          final textCol = Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                preview,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiSm,
                                  color: c.foreground,
                                ),
                              ),
                              if (metaParts.isNotEmpty)
                                Text(
                                  metaParts.join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: c.foregroundSubtlest,
                                  ),
                                ),
                            ],
                          );
                          final controls = <Widget>[
                            TextButton(
                              key: Key('server_queue_send_${item.messageId}'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                                minimumSize: const Size(0, 30),
                              ),
                              onPressed: busy
                                  ? null
                                  : () => _handleSendAction(context, item),
                              child: Text(
                                _sendLabel(item),
                                style: const TextStyle(fontSize: AppType.uiXs),
                              ),
                            ),
                            IconButton(
                              key: Key('server_queue_up_${item.messageId}'),
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                  minWidth: 28, minHeight: 28),
                              padding: EdgeInsets.zero,
                              tooltip: strings.serverQueueMoveUpTooltip,
                              icon: const Icon(Icons.arrow_upward, size: 14),
                              onPressed: canMoveUp
                                  ? () => controller.moveBefore(
                                        threadId,
                                        item.messageId,
                                        beforeMessageId:
                                            snapshot.items[idx - 1].messageId,
                                      )
                                  : null,
                            ),
                            IconButton(
                              key: Key('server_queue_down_${item.messageId}'),
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                  minWidth: 28, minHeight: 28),
                              padding: EdgeInsets.zero,
                              tooltip: strings.serverQueueMoveDownTooltip,
                              icon: const Icon(Icons.arrow_downward, size: 14),
                              onPressed: canMoveDown
                                  ? () => controller.moveAfter(
                                        threadId,
                                        item.messageId,
                                        afterMessageId:
                                            snapshot.items[idx + 1].messageId,
                                      )
                                  : null,
                            ),
                            if (item.editable)
                              IconButton(
                                key: Key('server_queue_edit_${item.messageId}'),
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints(
                                    minWidth: 28, minHeight: 28),
                                padding: EdgeInsets.zero,
                                tooltip: strings.serverQueueEditTooltip,
                                icon: const Icon(Icons.edit_outlined, size: 14),
                                onPressed: busy
                                    ? null
                                    : () => _openEditDialog(context, item),
                              ),
                            IconButton(
                              key: Key('server_queue_delete_${item.messageId}'),
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                  minWidth: 28, minHeight: 28),
                              padding: EdgeInsets.zero,
                              tooltip: strings.removeQueuedTooltip,
                              icon: const Icon(Icons.close, size: 14),
                              onPressed: busy
                                  ? null
                                  : () => controller.deleteItem(
                                      threadId, item.messageId),
                            ),
                          ];
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: compact
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      textCol,
                                      Wrap(
                                        alignment: WrapAlignment.end,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: controls,
                                      ),
                                    ],
                                  )
                                : Row(
                                    children: [
                                      Expanded(child: textCol),
                                      ...controls,
                                    ],
                                  ),
                          );
                        }

                        if (embedInOuterScroll) {
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < snapshot.items.length; i++)
                                buildItemRow(i),
                            ],
                          );
                        }
                        return ListView.builder(
                          shrinkWrap: true,
                          itemCount: snapshot.items.length,
                          itemBuilder: (_, idx) => buildItemRow(idx),
                        );
                      }

                      final listContent = LayoutBuilder(
                        builder: (context, constraints) =>
                            buildItems(constraints),
                      );
                      if (embedInOuterScroll) return listContent;
                      return ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: maxListHeight),
                        child: listContent,
                      );
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ServerQueueEditDialog extends StatefulWidget {
  const _ServerQueueEditDialog({
    required this.item,
    required this.strings,
  });

  final ServerQueuedMessageItem item;
  final KiteonStrings strings;

  @override
  State<_ServerQueueEditDialog> createState() => _ServerQueueEditDialogState();
}

class _ServerQueueEditDialogState extends State<_ServerQueueEditDialog> {
  late final TextEditingController _textCtrl =
      TextEditingController(text: widget.item.text);
  bool _dirty = false;

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.item.messageId;
    final isImageOnly = widget.item.text.trim().isEmpty &&
        (widget.item.attachmentCount ?? 0) > 0;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _textCtrl,
      builder: (context, value, _) {
        final isEmpty = value.text.trim().isEmpty;
        final tooLarge =
            utf8.encode(value.text).length > _kMaxQueueEditTextBytes;
        final canSave = !isEmpty && !tooLarge;
        final showEmptyError = isEmpty && (!isImageOnly || _dirty);
        final errText = tooLarge
            ? widget.strings.serverQueueEditTooLarge
            : showEmptyError
                ? widget.strings.serverQueueEditEmpty
                : null;
        return AlertDialog(
          title: Text(widget.strings.serverQueueEditTitle),
          content: TextField(
            key: Key('server_queue_edit_field_$id'),
            controller: _textCtrl,
            autofocus: true,
            minLines: 2,
            maxLines: 6,
            onChanged: (_) {
              if (!_dirty) setState(() => _dirty = true);
            },
            decoration: InputDecoration(
              hintText: widget.strings.serverQueueEditHint,
              errorText: errText,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(widget.strings.cancel),
            ),
            FilledButton(
              key: Key('server_queue_edit_save_$id'),
              onPressed: canSave ? () => Navigator.of(context).pop(_textCtrl.text) : null,
              child: Text(widget.strings.saveAction),
            ),
          ],
        );
      },
    );
  }
}
