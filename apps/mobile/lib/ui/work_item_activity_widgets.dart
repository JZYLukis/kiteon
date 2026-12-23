import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'markdown_view.dart';
import 'work_item_list_view.dart';

List<WorkItemLink> sortWorkItemLinks(List<WorkItemLink> links) {
  int rank(String kind) => switch (kind) {
        'worker' => 0,
        'pr' => 1,
        'url' => 2,
        'file' => 3,
        'automation' => 4,
        _ => 5,
      };
  final copy = List<WorkItemLink>.of(links);
  copy.sort((a, b) => rank(a.kind).compareTo(rank(b.kind)));
  return copy;
}

class WorkItemLinkTile extends StatelessWidget {
  const WorkItemLinkTile({
    super.key,
    required this.link,
    required this.strings,
    this.onOpenThread,
    this.onOpenFile,
  });

  final WorkItemLink link;
  final KiteonStrings strings;
  final ValueChanged<String>? onOpenThread;
  final ValueChanged<WorkItemAttachmentRef>? onOpenFile;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final icon = switch (link.kind) {
      'worker' => Icons.smart_toy_outlined,
      'pr' => Icons.merge_type_rounded,
      'url' => Icons.link_rounded,
      'file' => Icons.description_outlined,
      'automation' => Icons.schedule_rounded,
      _ => Icons.attach_file_rounded,
    };
    final kindLabel = switch (link.kind) {
      'worker' => strings.workItemsLinkWorker,
      'pr' => strings.workItemsLinkPr,
      'url' => strings.workItemsLinkUrl,
      'file' => strings.workItemsLinkFile,
      'automation' => strings.workItemsLinkAutomation,
      _ => link.kind,
    };
    final title = link.title?.trim().isNotEmpty == true
        ? link.title!.trim()
        : (link.filePath ?? link.url ?? link.ref);
    final canOpenThread = link.kind == 'worker' &&
        link.threadId != null &&
        link.threadId!.isNotEmpty &&
        onOpenThread != null;
    final canOpenFile = link.kind == 'file' &&
        (link.filePath ?? link.ref).isNotEmpty &&
        onOpenFile != null;
    final copyUrl = (link.kind == 'pr' || link.kind == 'url') &&
        (link.url?.isNotEmpty == true);

    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Material(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: Key('work_item_link_${link.kind}_${link.ref}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: canOpenThread
              ? () => onOpenThread!(link.threadId!)
              : canOpenFile
                  ? () {
                      final ref = link.filePath ?? link.ref;
                      final name = ref.split(RegExp(r'[\\/]')).last;
                      onOpenFile!(WorkItemAttachmentRef(
                        ref: ref,
                        name: name.isEmpty ? ref : name,
                        kind: 'text',
                      ));
                    }
                  : copyUrl
                      ? () {
                          Clipboard.setData(ClipboardData(text: link.url!))
                              .catchError((Object _) {});
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(
                              content: Text(strings.linkCopied(link.url!)),
                              duration: const Duration(seconds: 2),
                            ),
                          );
                        }
                      : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: c.borderFaint),
            ),
            child: Row(
              children: [
                Icon(icon, size: 15, color: c.brandAccentBright),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiSm,
                          fontWeight: FontWeight.w600,
                          color: c.foreground,
                        ),
                      ),
                      if (link.subtitle != null || link.status != null)
                        Text(
                          [
                            kindLabel,
                            if (link.status != null) link.status!,
                            if (link.subtitle != null) link.subtitle!,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                    ],
                  ),
                ),
                if (canOpenThread || canOpenFile || copyUrl)
                  Icon(Icons.chevron_right_rounded,
                      size: 16, color: c.foregroundSubtlest),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class WorkItemEventRow extends StatelessWidget {
  const WorkItemEventRow({
    super.key,
    required this.event,
    required this.strings,
    required this.onOpenAttachment,
    this.onOpenWorkItem,
    this.codeHighlightEnabled = true,
  });

  final WorkItemEvent event;
  final KiteonStrings strings;
  final ValueChanged<WorkItemAttachmentRef> onOpenAttachment;
  final void Function(String itemNumber)? onOpenWorkItem;
  final bool codeHighlightEnabled;

  String _actorLabel() {
    final name = event.actor.name?.trim();
    if (name != null && name.isNotEmpty) return name;
    return switch (event.actor.kind) {
      'owner' => strings.workItemsActorOwner,
      'system' => strings.workItemsActorSystem,
      _ => strings.workItemsActorAgent,
    };
  }

  String _summaryLabel() {
    if (event.summary != null && event.summary!.trim().isNotEmpty) {
      return event.summary!.trim();
    }
    return switch (event.kind) {
      'created' => strings.workItemsEventCreated,
      'edited' => strings.workItemsEventEdited,
      'status_changed' => event.toStatus != null
          ? '${strings.workItemsEventStatusChanged}: ${workItemStatusLabel(event.toStatus!, strings)}'
          : strings.workItemsEventStatusChanged,
      'linked' => strings.workItemsEventLinked,
      'reassigned' => strings.workItemsEventReassigned,
      'snoozed' => strings.workItemsEventSnoozed,
      'unsnoozed' => strings.workItemsEventUnsnoozed,
      'wait_ended' => strings.workItemsEventWaitEnded,
      _ => event.kind,
    };
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ts = formatWorkItemTimestamp(event.at);
    final isComment = event.kind == 'commented' ||
        (event.text != null && event.text!.trim().isNotEmpty) ||
        event.attachments.isNotEmpty;

    if (!isComment) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: c.borderHover,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${_actorLabel()} · ${_summaryLabel()}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtlest,
                ),
              ),
            ),
            if (ts.isNotEmpty) ...[
              const SizedBox(width: 6),
              Text(
                ts,
                style: TextStyle(fontSize: 10, color: c.foregroundSubtlest),
              ),
            ],
          ],
        ),
      );
    }

    final textAttachments =
        event.attachments.where((a) => a.kind != 'image').toList(growable: false);
    final imgAttachments =
        event.attachments.where((a) => a.kind == 'image').toList(growable: false);

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(
          color: event.actor.kind == 'owner'
              ? c.brandAccent.withValues(alpha: 0.28)
              : c.borderFaint,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                _actorLabel(),
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontWeight: FontWeight.w700,
                  color: event.actor.kind == 'owner'
                      ? c.brandAccentBright
                      : c.foregroundSubtle,
                ),
              ),
              if (event.answeredPromptId != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: c.accent,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    strings.workItemsAnsweredLabel,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: c.brandAccentBright,
                    ),
                  ),
                ),
              ],
              const Spacer(),
              if (ts.isNotEmpty)
                Text(
                  ts,
                  style: TextStyle(fontSize: 10, color: c.foregroundSubtlest),
                ),
            ],
          ),
          if (event.text != null && event.text!.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            KiteonMarkdownView(
              data: event.text!.trim(),
              strings: strings,
              codeHighlightEnabled: codeHighlightEnabled,
              onOpenWorkItem: onOpenWorkItem,
            ),
          ],
          if (textAttachments.isNotEmpty || imgAttachments.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final att in textAttachments)
                  ActionChip(
                    key: Key('work_item_att_${att.name}'),
                    avatar: Icon(Icons.description_outlined,
                        size: 14, color: c.brandAccentBright),
                    label: Text(
                      att.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    side: BorderSide(color: c.border),
                    backgroundColor: c.surface,
                    onPressed: () => onOpenAttachment(att),
                  ),
                for (final img in imgAttachments)
                  ActionChip(
                    key: Key('work_item_att_${img.name}'),
                    avatar: Icon(Icons.image_outlined,
                        size: 14, color: c.brandAccentBright),
                    label: Text(
                      img.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foreground,
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    side: BorderSide(color: c.border),
                    backgroundColor: c.surface,
                    onPressed: () => onOpenAttachment(img),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
