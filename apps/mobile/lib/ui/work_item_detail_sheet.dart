import 'dart:async';

import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'wide_layout_widgets.dart';
import 'work_item_detail_body.dart';
import 'work_item_list_view.dart';

/// Opens the narrow (`< 600dp`) or multi-pane fallback modal bottom sheet
/// switching seamlessly between [WorkItemListView] and [WorkItemDetailBody].
Future<void> showWorkItemDetailSheet({
  required BuildContext context,
  required WorkItemController controller,
  required String workspaceId,
  required KiteonStrings strings,
  String? threadId,
  String? initialItemRef,
  ValueChanged<String>? onOpenThread,
  bool codeHighlightEnabled = true,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.card)),
    ),
    constraints: wideSheetConstraints(context),
    builder: (_) => WorkItemDetailSheet(
      controller: controller,
      workspaceId: workspaceId,
      threadId: threadId,
      strings: strings,
      initialItemRef: initialItemRef,
      onOpenThread: onOpenThread,
      codeHighlightEnabled: codeHighlightEnabled,
    ),
  );
}

class WorkItemDetailSheet extends StatefulWidget {
  const WorkItemDetailSheet({
    super.key,
    required this.controller,
    required this.workspaceId,
    required this.strings,
    this.threadId,
    this.initialItemRef,
    this.onOpenThread,
    this.codeHighlightEnabled = true,
  });

  final WorkItemController controller;
  final String workspaceId;
  final String? threadId;
  final KiteonStrings strings;
  final String? initialItemRef;
  final ValueChanged<String>? onOpenThread;
  final bool codeHighlightEnabled;

  @override
  State<WorkItemDetailSheet> createState() => _WorkItemDetailSheetState();
}

class _WorkItemDetailSheetState extends State<WorkItemDetailSheet> {
  late bool _showingDetail;

  @override
  void initState() {
    super.initState();
    _showingDetail = widget.initialItemRef != null &&
        widget.initialItemRef!.trim().isNotEmpty;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initRef = widget.initialItemRef?.trim();
      if (initRef != null &&
          initRef.isNotEmpty &&
          widget.controller.activeItemRef != initRef &&
          widget.controller.activeDetail?.summary.itemId != initRef) {
        unawaited(widget.controller.openItem(
          itemRef: initRef,
          workspaceId: widget.workspaceId,
          threadId: widget.threadId,
          force: true,
        ));
      }
      unawaited(widget.controller.markOpened(workspaceId: widget.workspaceId));
    });
  }

  void _openItemRef(String itemRef) {
    setState(() => _showingDetail = true);
    unawaited(widget.controller.openItem(
      itemRef: itemRef,
      workspaceId: widget.workspaceId,
      threadId: widget.threadId,
      force: true,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.sizeOf(context).height;
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final availableH = (screenH - kbInset - 24).clamp(220.0, screenH * 0.92);
    return Padding(
      padding: EdgeInsets.only(bottom: kbInset),
      child: ConstrainedBox(
        key: const Key('work_item_detail_sheet'),
        constraints: BoxConstraints(maxHeight: availableH),
        child: SizedBox(
          height: availableH,
          child: _showingDetail
              ? WorkItemDetailBody(
                  controller: widget.controller,
                  strings: widget.strings,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                  onBackToList: () {
                    widget.controller.clearActiveDetail();
                    setState(() => _showingDetail = false);
                  },
                  onOpenThread: widget.onOpenThread == null
                      ? null
                      : (tid) {
                          Navigator.of(context).pop();
                          widget.onOpenThread!(tid);
                        },
                  onOpenWorkItem: _openItemRef,
                )
              : WorkItemListView(
                  controller: widget.controller,
                  workspaceId: widget.workspaceId,
                  threadId: widget.threadId,
                  strings: widget.strings,
                  onSelectItem: (item) => _openItemRef(item.itemId),
                ),
        ),
      ),
    );
  }
}
