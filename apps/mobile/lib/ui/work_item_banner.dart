import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

/// Compact collapsible Amber banner pinned above the message stream in Bot
/// conversations whenever `needsAttentionForWorkspace(workspaceId) > 0`.
class WorkItemBanner extends StatefulWidget {
  const WorkItemBanner({
    super.key,
    required this.count,
    required this.strings,
    required this.onOpen,
    this.firstItemTitle,
    this.onEnsureLoaded,
  });

  final int count;
  final String? firstItemTitle;
  final KiteonStrings strings;
  final VoidCallback onOpen;
  final VoidCallback? onEnsureLoaded;

  @override
  State<WorkItemBanner> createState() => _WorkItemBannerState();
}

class _WorkItemBannerState extends State<WorkItemBanner> {
  bool _collapsed = false;

  void _maybeEnsureLoaded() {
    if (widget.count > 0 &&
        (widget.firstItemTitle == null ||
            widget.firstItemTitle!.trim().isEmpty)) {
      final cb = widget.onEnsureLoaded;
      if (cb != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) cb();
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _maybeEnsureLoaded();
  }

  @override
  void didUpdateWidget(covariant WorkItemBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.count > oldWidget.count) {
      _collapsed = false;
    }
    if (oldWidget.count != widget.count ||
        oldWidget.firstItemTitle != widget.firstItemTitle) {
      _maybeEnsureLoaded();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.count <= 0) return const SizedBox.shrink();
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = c.warning.withValues(alpha: isDark ? 0.14 : 0.08);
    final border = c.warning.withValues(alpha: isDark ? 0.55 : 0.45);
    final s = widget.strings;
    final headline = widget.firstItemTitle != null &&
            widget.firstItemTitle!.trim().isNotEmpty
        ? '${s.workItemsBannerCount(widget.count)} · ${widget.firstItemTitle!.trim()}'
        : s.workItemsBannerCount(widget.count);

    return DecoratedBox(
      key: const Key('work_item_banner'),
      decoration: BoxDecoration(
        color: bg,
        border: Border(bottom: BorderSide(color: border)),
      ),
      child: _collapsed
          ? InkWell(
              key: const Key('work_item_banner_expand'),
              onTap: () => setState(() => _collapsed = false),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  child: Row(
                    children: [
                      Icon(Icons.priority_high_rounded,
                          size: 13, color: c.warning),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          s.workItemsBannerCount(widget.count),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                            color: c.warning,
                          ),
                        ),
                      ),
                      Icon(Icons.expand_more_rounded, size: 16, color: c.warning),
                    ],
                  ),
                ),
              ),
            )
          : Row(
              children: [
                Expanded(
                  child: InkWell(
                    key: const Key('work_item_banner_tap'),
                    onTap: widget.onOpen,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                      child: Row(
                        children: [
                          Icon(Icons.diamond_outlined,
                              size: 14, color: c.warning),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              headline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiSm,
                                fontWeight: FontWeight.w600,
                                color: c.warning,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(Icons.chevron_right_rounded,
                              size: 16, color: c.warning),
                        ],
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('work_item_banner_collapse'),
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  padding: EdgeInsets.zero,
                  tooltip: s.workItemsCollapseBannerTooltip,
                  icon: Icon(Icons.expand_less_rounded,
                      size: 17, color: c.warning),
                  onPressed: () => setState(() => _collapsed = true),
                ),
                const SizedBox(width: 4),
              ],
            ),
    );
  }
}
