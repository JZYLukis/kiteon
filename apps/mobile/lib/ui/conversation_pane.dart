import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'motion.dart';
import 'task_home_model.dart';

/// Modular conversation pane.
///
/// Batch 1 establishes the monochrome physical surface structure, slide-in
/// permission banner, and double-tap-guarded composer; Batch 2 upgrades cell
/// renderers with Markdown + syntax highlighting, inline/full-screen Diff,
/// in-session search, and restrained collapse transitions.
class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.controller,
    required this.promptController,
    required this.strings,
    required this.showBackButton,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final bool showBackButton;

  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane> {
  bool _sending = false;
  final Set<String> _replyingRequestIds = {};

  Future<void> _submitPrompt(String text) async {
    if (_sending || text.trim().isEmpty) return;
    setState(() => _sending = true);
    try {
      final ok = await widget.controller.sendPrompt(text);
      if (mounted && ok && widget.promptController.text == text) {
        widget.promptController.clear();
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
  }) async {
    if (_replyingRequestIds.contains(requestId)) return;
    setState(() => _replyingRequestIds.add(requestId));
    try {
      await widget.controller.replyPermission(
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
      );
    } finally {
      if (mounted) {
        setState(() => _replyingRequestIds.remove(requestId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final timeline = ctrl.activeTimeline;
    final thread = ctrl.activeThread;
    final isRunning = timeline?.status == 'running' || timeline?.status == 'waiting_permission';

    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null ? threadDisplayTitle(thread, fallback: s.otherWorkspace) : '');

    return Column(
      children: [
        if (widget.showBackButton || thread != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: c.header,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: [
                if (widget.showBackButton)
                  IconButton(
                    key: const Key('back_to_threads_btn'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.arrow_back, size: 18),
                    tooltip: s.backToThreads,
                    onPressed: () => ctrl.selectThread(null),
                  ),
                Expanded(
                  child: Text(
                    headerTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiBase),
                  ),
                ),
                if (timeline?.config.currentModeId != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(color: c.border),
                      ),
                      child: Text(
                        timeline!.config.currentModeId!,
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(14),
            itemCount: timeline?.entries.length ?? 0,
            itemBuilder: (context, idx) {
              final entry = timeline!.entries[idx];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _TimelineEntryTile(entry: entry, strings: s),
              );
            },
          ),
        ),
        if (timeline != null && timeline.pendingPermissions.isNotEmpty)
          SlideIn(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: timeline.pendingPermissions
                      .map(
                        (perm) => _PermissionBanner(
                          permission: perm,
                          strings: s,
                          busy: _replyingRequestIds.contains(perm.requestId),
                          onSelect: (optId) => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'selected',
                            optionId: optId,
                          ),
                          onCancel: () => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'cancelled',
                          ),
                        ),
                      )
                      .toList(growable: false),
                ),
              ),
            ),
          ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: c.header,
            border: Border(top: BorderSide(color: c.border)),
          ),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('prompt_input_field'),
                    controller: widget.promptController,
                    style: const TextStyle(fontSize: AppType.mobileInputSafe),
                    decoration: InputDecoration(hintText: s.promptHint),
                    onSubmitted: (val) {
                      if (!isRunning) {
                        _submitPrompt(val);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 8),
                if (isRunning)
                  PressScale(
                    child: FilledButton.tonal(
                      key: const Key('cancel_turn_btn'),
                      onPressed: () => ctrl.cancelTurn(),
                      child: Text(s.stopTurn),
                    ),
                  )
                else
                  PressScale(
                    child: FilledButton(
                      key: const Key('send_prompt_btn'),
                      onPressed: _sending ? null : () => _submitPrompt(widget.promptController.text),
                      child: Text(s.send),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _TimelineEntryTile extends StatelessWidget {
  const _TimelineEntryTile({required this.entry, required this.strings});

  final TimelineEntry entry;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    switch (entry.kind) {
      case TimelineEntryKind.segmentDivider:
        final label = entry.title ?? (entry.recovered ? strings.sessionRecovered : strings.sessionStarted);
        return Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.pill),
            ),
            child: Text(
              '$label · ${entry.engineId ?? 'acp'}',
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
            ),
          ),
        );
      case TimelineEntryKind.userMessage:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 460),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: c.brand,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(AppRadius.bubble),
                topRight: Radius.circular(AppRadius.bubbleTail),
                bottomLeft: Radius.circular(AppRadius.bubble),
                bottomRight: Radius.circular(AppRadius.bubble),
              ),
            ),
            child: Text(entry.text, style: TextStyle(color: c.onBrand, fontSize: AppType.uiBase, height: 1.5)),
          ),
        );
      case TimelineEntryKind.assistantTurn:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (entry.thought.isNotEmpty)
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(
                      strings.thinkingLabel,
                      style: TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600, color: c.foregroundSubtle),
                    ),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          entry.thought,
                          style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle, height: 1.5),
                        ),
                      ),
                    ],
                  ),
                if (entry.text.isNotEmpty)
                  SelectableText(
                    entry.text,
                    style: const TextStyle(fontSize: AppType.uiBase, height: 1.6),
                  ),
              ],
            ),
          ),
        );
      case TimelineEntryKind.toolCall:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.build_outlined, size: 15, color: c.foregroundSubtle),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        entry.title ?? strings.toolFallback,
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiCaption),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (entry.status != null)
                      Text(
                        strings.localizeToolStatus(entry.status!),
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                      ),
                  ],
                ),
                if (entry.locations.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      entry.locations.join(', '),
                      style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
                    ),
                  ),
                if (entry.diffs.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Text(
                        entry.diffs.map((d) => '${d.path}\n+ ${d.newText}').join('\n'),
                        style: const TextStyle(fontFamily: 'monospace', fontSize: AppType.uiXs),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      case TimelineEntryKind.error:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Text(
              entry.text.isNotEmpty ? entry.text : strings.unknownError,
              style: TextStyle(color: c.destructive, fontSize: AppType.uiCaption),
            ),
          ),
        );
    }
  }
}

class _PermissionBanner extends StatelessWidget {
  const _PermissionBanner({
    required this.permission,
    required this.strings,
    required this.busy,
    required this.onSelect,
    required this.onCancel,
  });

  final PendingPermission permission;
  final KiteonStrings strings;
  final bool busy;
  final void Function(String optionId) onSelect;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      key: Key('permission_banner_${permission.requestId}'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.card,
        border: Border(top: BorderSide(color: c.brandAccent, width: 1.5)),
        boxShadow: context.shadows.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${strings.permissionRequired}: ${permission.title}',
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: AppType.uiCaption),
          ),
          if (permission.locations.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              permission.locations.join(', '),
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ...permission.options.map((opt) {
                final isAllow = opt.kind.startsWith('allow');
                return isAllow
                    ? FilledButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: busy ? null : () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      )
                    : OutlinedButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: busy ? null : () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      );
              }),
              TextButton(onPressed: busy ? null : onCancel, child: Text(strings.cancel)),
            ],
          ),
        ],
      ),
    );
  }
}
