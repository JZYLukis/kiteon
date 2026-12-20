import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'markdown_view.dart';
import 'wide_layout_widgets.dart';

/// Opens a read-only preview sheet for a WorkItem `@path` Markdown/text report
/// or a zoomable image attachment. Supports chunked loading via `offset`.
Future<void> showWorkItemAttachmentSheet({
  required BuildContext context,
  required WorkItemController controller,
  required String itemId,
  required WorkItemAttachmentRef attachment,
  required KiteonStrings strings,
  String? workspaceId,
  String? threadId,
  bool codeHighlightEnabled = true,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (_) => WorkItemAttachmentSheet(
      controller: controller,
      itemId: itemId,
      attachment: attachment,
      strings: strings,
      workspaceId: workspaceId,
      threadId: threadId,
      codeHighlightEnabled: codeHighlightEnabled,
    ),
  );
}

class WorkItemAttachmentSheet extends StatefulWidget {
  const WorkItemAttachmentSheet({
    super.key,
    required this.controller,
    required this.itemId,
    required this.attachment,
    required this.strings,
    this.workspaceId,
    this.threadId,
    this.codeHighlightEnabled = true,
  });

  final WorkItemController controller;
  final String itemId;
  final WorkItemAttachmentRef attachment;
  final KiteonStrings strings;
  final String? workspaceId;
  final String? threadId;
  final bool codeHighlightEnabled;

  @override
  State<WorkItemAttachmentSheet> createState() =>
      _WorkItemAttachmentSheetState();
}

class _WorkItemAttachmentSheetState extends State<WorkItemAttachmentSheet> {
  static const int _kChunkBytes = 65536;

  bool _loading = true;
  bool _loadingMore = false;
  String? _error;
  String _text = '';
  Uint8List? _imageBytes;
  int? _nextOffset;
  bool _hasMore = false;
  bool _truncated = false;

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  Future<void> _loadInitial() async {
    setState(() {
      _loading = true;
      _error = null;
      _text = '';
      _imageBytes = null;
      _nextOffset = null;
      _hasMore = false;
      _truncated = false;
    });
    try {
      final res = await widget.controller.readAttachment(
        itemId: widget.itemId,
        attachmentRef: widget.attachment.ref,
        kind: widget.attachment.kind,
        workspaceId: widget.workspaceId,
        threadId: widget.threadId,
        offset: widget.attachment.kind == 'text' ? 0 : null,
        length: widget.attachment.kind == 'text' ? _kChunkBytes : null,
      );
      if (!mounted) return;
      if (res.kind == 'image' && res.base64 != null && res.base64!.isNotEmpty) {
        setState(() {
          _imageBytes = base64Decode(res.base64!);
          _loading = false;
        });
      } else {
        setState(() {
          _text = res.text ?? '';
          _nextOffset = res.nextOffset;
          _hasMore = res.hasMore == true;
          _truncated = res.truncated == true;
          _loading = false;
        });
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
    }
  }

  Future<void> _loadMore() async {
    final offset = _nextOffset;
    if (_loadingMore || !_hasMore || offset == null) return;
    setState(() => _loadingMore = true);
    try {
      final res = await widget.controller.readAttachment(
        itemId: widget.itemId,
        attachmentRef: widget.attachment.ref,
        kind: 'text',
        workspaceId: widget.workspaceId,
        threadId: widget.threadId,
        offset: offset,
        length: _kChunkBytes,
      );
      if (!mounted) return;
      setState(() {
        _text = '$_text${res.text ?? ''}';
        _nextOffset = res.nextOffset;
        _hasMore = res.hasMore == true;
        _truncated = _truncated || res.truncated == true;
        _loadingMore = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loadingMore = false;
      });
    }
  }

  bool get _isMarkdown {
    final name = widget.attachment.name.toLowerCase();
    final ref = widget.attachment.ref.toLowerCase();
    return name.endsWith('.md') ||
        name.endsWith('.markdown') ||
        ref.endsWith('.md') ||
        (widget.attachment.mimeType?.contains('markdown') ?? false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        key: const Key('work_item_attachment_sheet'),
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
              child: Row(
                children: [
                  Icon(
                    widget.attachment.kind == 'image'
                        ? Icons.image_outlined
                        : Icons.description_outlined,
                    size: 18,
                    color: c.brandAccentBright,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.attachment.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiBase,
                        fontWeight: FontWeight.w700,
                        color: c.foreground,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: s.close,
                    icon: const Icon(Icons.close, size: 19),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: c.border),
            Flexible(
              child: _loading
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(28),
                        child: CircularProgressIndicator(),
                      ),
                    )
                  : _error != null && _text.isEmpty && _imageBytes == null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: c.destructive),
                                ),
                                const SizedBox(height: 12),
                                OutlinedButton(
                                  onPressed: _loadInitial,
                                  child: Text(s.workItemsRetry),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _imageBytes != null
                          ? InteractiveViewer(
                              minScale: 0.8,
                              maxScale: 4.0,
                              child: Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Image.memory(
                                    _imageBytes!,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, __, ___) => Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.broken_image_outlined,
                                            size: 36,
                                            color: c.foregroundSubtlest,
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            s.workItemsImageDecodeError,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              color: c.foregroundSubtle,
                                              fontSize: AppType.uiSm,
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                          OutlinedButton(
                                            key: const Key(
                                              'work_item_image_retry_btn',
                                            ),
                                            onPressed: _loadInitial,
                                            child: Text(s.workItemsRetry),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : _text.isEmpty
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      s.workItemsAttachmentEmpty,
                                      style: TextStyle(
                                          color: c.foregroundSubtle),
                                    ),
                                  ),
                                )
                              : SingleChildScrollView(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      if (_isMarkdown)
                                        KiteonMarkdownView(
                                          data: _text,
                                          strings: s,
                                          codeHighlightEnabled:
                                              widget.codeHighlightEnabled,
                                        )
                                      else
                                        SelectableText(
                                          _text,
                                          style: TextStyle(
                                            fontFamily: 'monospace',
                                            fontSize: AppType.uiSm,
                                            height: 1.5,
                                            color: c.foreground,
                                          ),
                                        ),
                                      if (_truncated) ...[
                                        const SizedBox(height: 10),
                                        Text(
                                          s.workItemsAttachmentTruncated,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            color: c.foregroundSubtlest,
                                          ),
                                        ),
                                      ],
                                      if (_error != null) ...[
                                        const SizedBox(height: 10),
                                        Container(
                                          key: const Key(
                                            'work_item_attachment_chunk_error',
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 8,
                                          ),
                                          decoration: BoxDecoration(
                                            color: c.destructive
                                                .withValues(alpha: 0.08),
                                            borderRadius: BorderRadius.circular(
                                              AppRadius.sm,
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  _error!,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: AppType.uiXs,
                                                    color: c.destructive,
                                                  ),
                                                ),
                                              ),
                                              TextButton(
                                                onPressed: _loadMore,
                                                child: Text(s.workItemsRetry),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                      if (_hasMore) ...[
                                        const SizedBox(height: 12),
                                        OutlinedButton(
                                          key: const Key(
                                              'work_item_attachment_load_more'),
                                          onPressed:
                                              _loadingMore ? null : _loadMore,
                                          child: _loadingMore
                                              ? const SizedBox(
                                                  width: 14,
                                                  height: 14,
                                                  child:
                                                      CircularProgressIndicator(
                                                          strokeWidth: 2),
                                                )
                                              : Text(s
                                                  .workItemsAttachmentLoadMore),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
            ),
          ],
        ),
      ),
    );
  }
}
