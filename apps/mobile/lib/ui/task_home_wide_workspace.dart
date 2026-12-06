import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'companion_inspector_pane.dart';
import 'conversation_pane.dart';
import 'multi_pane_cockpit.dart';
import 'task_home_chrome.dart';

/// Wide (`>= 600dp`) dual-pane / foldable multi-pane / docked Companion
/// Inspector workspace layout with touch-driven sidebar & inspector gestures.
class WideTaskWorkspace extends StatefulWidget {
  const WideTaskWorkspace({
    super.key,
    required this.controller,
    required this.promptController,
    required this.conversationPaneKey,
    required this.strings,
    required this.hostLabel,
    required this.width,
    required this.paneCollapsed,
    required this.savedSidebarWidth,
    required this.multiPaneMode,
    required this.paneSlots,
    required this.focusedPaneIndex,
    required this.maximizedPaneIndex,
    required this.multiPaneGridActive,
    required this.multiPaneReplyExpanded,
    required this.multiPaneImeBottomInset,
    required this.multiPaneOverlaySidebarOpen,
    required this.inspector,
    required this.inspectorActive,
    required this.canQuickOpenInspector,
    required this.activeInspectables,
    required this.activeThreadIdForInspector,
    required this.inspectorFraction,
    required this.tabDropdownOpen,
    required this.sidebarBuilder,
    required this.codeHighlightEnabled,
    required this.followStreamingOutput,
    required this.toolDetailsDisplayMode,
    required this.groupConsecutiveTools,
    required this.groupFailedTools,
    required this.autoDrainQueue,
    this.onToggleAutoDrain,
    this.onPickImage,
    this.homeNow,
    required this.onSetPaneCollapsed,
    required this.onTogglePaneCollapsed,
    required this.onSidebarWidthSaved,
    required this.onDismissOverlaySidebar,
    required this.onMultiPaneReplyExpandedChanged,
    required this.onFocusPane,
    required this.onToggleMaximizePane,
    required this.onClosePane,
    required this.onSwapPaneThread,
    required this.onCreateThreadForPane,
    required this.onInspectFromMultiPane,
    required this.onOpenInspector,
    required this.onInspectorStateChanged,
    required this.onCloseInspector,
    required this.onInspectorFractionChanged,
    required this.onCreateThread,
    required this.onCreateTabInWorkspace,
    required this.onRenameWorkspace,
    required this.onArchiveWorkspace,
    required this.onRenameThread,
    required this.onDeleteThread,
    required this.onTabDropdownOpenChanged,
    required this.onInPaneOverlayChanged,
    required this.onRestoreMaximizedGrid,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final GlobalKey conversationPaneKey;
  final KiteonStrings strings;
  final String hostLabel;
  final double width;
  final bool paneCollapsed;
  final double? savedSidebarWidth;
  final MultiPaneLayoutMode multiPaneMode;
  final List<String?> paneSlots;
  final int focusedPaneIndex;
  final int? maximizedPaneIndex;
  final bool multiPaneGridActive;
  final bool multiPaneReplyExpanded;
  final double multiPaneImeBottomInset;
  final bool multiPaneOverlaySidebarOpen;
  final CompanionInspectorState? inspector;
  final bool inspectorActive;
  final bool canQuickOpenInspector;
  final ThreadInspectableSummary? activeInspectables;
  final String? activeThreadIdForInspector;
  final double? inspectorFraction;
  final bool tabDropdownOpen;
  final WidgetBuilder sidebarBuilder;
  final bool codeHighlightEnabled;
  final bool followStreamingOutput;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool groupConsecutiveTools;
  final bool groupFailedTools;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final ImagePickerCallback? onPickImage;
  final DateTime? homeNow;
  final ValueChanged<bool> onSetPaneCollapsed;
  final VoidCallback onTogglePaneCollapsed;
  final ValueChanged<double?> onSidebarWidthSaved;
  final VoidCallback onDismissOverlaySidebar;
  final ValueChanged<bool> onMultiPaneReplyExpandedChanged;
  final ValueChanged<int> onFocusPane;
  final ValueChanged<int> onToggleMaximizePane;
  final ValueChanged<int> onClosePane;
  final ValueChanged<int> onSwapPaneThread;
  final ValueChanged<int> onCreateThreadForPane;
  final void Function(String threadId, CompanionInspectorState state)
      onInspectFromMultiPane;
  final ValueChanged<CompanionInspectorState> onOpenInspector;
  final ValueChanged<CompanionInspectorState> onInspectorStateChanged;
  final VoidCallback onCloseInspector;
  final ValueChanged<double?> onInspectorFractionChanged;
  final VoidCallback onCreateThread;
  final ValueChanged<WorkspaceDescriptor> onCreateTabInWorkspace;
  final ValueChanged<WorkspaceDescriptor> onRenameWorkspace;
  final ValueChanged<WorkspaceDescriptor> onArchiveWorkspace;
  final Future<void> Function(ThreadSummary thread) onRenameThread;
  final Future<void> Function(ThreadSummary thread) onDeleteThread;
  final ValueChanged<bool> onTabDropdownOpenChanged;
  final ValueChanged<bool> onInPaneOverlayChanged;
  final VoidCallback onRestoreMaximizedGrid;

  @override
  State<WideTaskWorkspace> createState() => _WideTaskWorkspaceState();
}

class _WideTaskWorkspaceState extends State<WideTaskWorkspace> {
  double? _draggingSidebarWidth;
  double? _dividerDragOriginX;
  double? _dividerDragOriginWidth;
  double? _convDragDownX;
  double _convDragLastX = 0.0;
  double? _draggingInspectorWidth;

  @override
  void didUpdateWidget(covariant WideTaskWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.paneCollapsed != widget.paneCollapsed ||
        oldWidget.savedSidebarWidth != widget.savedSidebarWidth ||
        oldWidget.multiPaneMode != widget.multiPaneMode ||
        oldWidget.controller != widget.controller) {
      _draggingSidebarWidth = null;
      _dividerDragOriginX = null;
      _dividerDragOriginWidth = null;
    }
    if (!widget.inspectorActive ||
        oldWidget.inspectorActive != widget.inspectorActive ||
        !identical(oldWidget.inspector, widget.inspector) ||
        oldWidget.controller != widget.controller) {
      _draggingInspectorWidth = null;
    }
    if (oldWidget.multiPaneGridActive != widget.multiPaneGridActive ||
        oldWidget.controller != widget.controller) {
      _convDragDownX = null;
      _convDragLastX = 0.0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;
    final width = widget.width;
    final resolvedSidebarWidth =
        resolveWideSidebarWidth(width, widget.savedSidebarWidth);
    final maxSidebarDragWidth = math.max(
      kiteonSidebarMinWidth,
      math.min(kiteonSidebarMaxWidth, width - kiteonConversationMinWidth),
    );
    // Keep rendered sidebar width strictly >= kiteonSidebarMinWidth during
    // live drag so the header SegmentedButton never overflows while dragging
    // left past the snap-collapse threshold.
    final paneWidth = (_draggingSidebarWidth ?? resolvedSidebarWidth)
        .clamp(kiteonSidebarMinWidth, maxSidebarDragWidth);
    final leftUsedWidth = widget.paneCollapsed ? 30.0 : (paneWidth + 16.0);

    return Stack(
      children: [
        Positioned.fill(
          child: Row(
            key: const Key('wide_dual_pane_shell'),
            children: [
              if (!widget.paneCollapsed) ...[
                _SidebarSwipeLeftDetector(
                  gestureKey: const Key('wide_sidebar_swipe_region'),
                  enabled: !widget.paneCollapsed,
                  haptic: true,
                  onSwipeCollapse: () {
                    _draggingSidebarWidth = null;
                    _dividerDragOriginX = null;
                    _dividerDragOriginWidth = null;
                    widget.onSetPaneCollapsed(true);
                  },
                  child: SizedBox(
                    width: paneWidth,
                    child: ColoredBox(
                      color: c.sidebar,
                      child: widget.sidebarBuilder(context),
                    ),
                  ),
                ),
                DraggableSidebarDivider(
                  tooltip: s.resizeSidebarTooltip,
                  dragging: _draggingSidebarWidth != null,
                  onDragDown: (globalX) {
                    _dividerDragOriginX = globalX;
                    _dividerDragOriginWidth = resolvedSidebarWidth;
                  },
                  onDragStart: (globalX) {
                    setState(() {
                      final originX = _dividerDragOriginX ?? globalX;
                      final originW =
                          _dividerDragOriginWidth ?? resolvedSidebarWidth;
                      _dividerDragOriginX = originX;
                      _dividerDragOriginWidth = originW;
                      _draggingSidebarWidth = (originW + (globalX - originX))
                          .clamp(120.0, maxSidebarDragWidth);
                    });
                  },
                  onDragUpdate: (globalX) {
                    setState(() {
                      final originX = _dividerDragOriginX ?? globalX;
                      final originW =
                          _dividerDragOriginWidth ?? resolvedSidebarWidth;
                      _draggingSidebarWidth = (originW + (globalX - originX))
                          .clamp(120.0, maxSidebarDragWidth);
                    });
                  },
                  onDragEnd: (velocityX) {
                    final current =
                        _draggingSidebarWidth ?? resolvedSidebarWidth;
                    _dividerDragOriginX = null;
                    _dividerDragOriginWidth = null;
                    if (velocityX < -280.0 ||
                        current < kiteonSidebarSnapCollapseThreshold) {
                      unawaited(HapticFeedback.lightImpact()
                          .catchError((Object _) {}));
                      setState(() => _draggingSidebarWidth = null);
                      widget.onSetPaneCollapsed(true);
                      return;
                    }
                    final clamped = current.clamp(
                      kiteonSidebarMinWidth,
                      maxSidebarDragWidth,
                    );
                    setState(() => _draggingSidebarWidth = null);
                    widget.onSidebarWidthSaved(clamped);
                  },
                  onDragCancel: () {
                    _dividerDragOriginX = null;
                    _dividerDragOriginWidth = null;
                    if (_draggingSidebarWidth != null) {
                      setState(() => _draggingSidebarWidth = null);
                    }
                  },
                  onDoubleTapReset: () {
                    unawaited(HapticFeedback.selectionClick()
                        .catchError((Object _) {}));
                    setState(() => _draggingSidebarWidth = null);
                    widget.onSidebarWidthSaved(null);
                  },
                ),
              ] else
                CollapsedSidebarHandle(
                  tooltip: s.swipeExpandSidebarTooltip,
                  onExpand: widget.onTogglePaneCollapsed,
                ),
              Expanded(
                child: Builder(
                  builder: (context) {
                    if (widget.multiPaneGridActive) {
                      return MultiPaneCockpitWorkspace(
                        controller: ctrl,
                        promptController: widget.promptController,
                        strings: s,
                        mode: widget.multiPaneMode,
                        paneSlots: widget.paneSlots,
                        focusedPaneIndex: widget.focusedPaneIndex,
                        replyExpanded: widget.multiPaneReplyExpanded,
                        imeBottomInset: widget.multiPaneImeBottomInset,
                        onReplyExpandedChanged:
                            widget.onMultiPaneReplyExpandedChanged,
                        leftOffsetPx: leftUsedWidth,
                        onFocusPane: widget.onFocusPane,
                        onToggleMaximize: widget.onToggleMaximizePane,
                        onClosePane: widget.onClosePane,
                        onSwapPaneThread: widget.onSwapPaneThread,
                        onCreateThreadForPane: widget.onCreateThreadForPane,
                        onInspectDiff: (tid, diffs, {initialPath}) {
                          widget.onInspectFromMultiPane(
                            tid,
                            CompanionInspectorState(
                              threadId: tid,
                              tab: CompanionInspectorTab.diff,
                              selectedDiffPath: initialPath,
                            ),
                          );
                        },
                        onInspectSubagent: (tid, entry) {
                          widget.onInspectFromMultiPane(
                            tid,
                            CompanionInspectorState(
                              threadId: tid,
                              tab: CompanionInspectorTab.subagent,
                              selectedSubagentEntryId: entry.id,
                            ),
                          );
                        },
                        onInspectPlan: (tid, title, markdown) {
                          widget.onInspectFromMultiPane(
                            tid,
                            CompanionInspectorState(
                              threadId: tid,
                              tab: CompanionInspectorTab.plan,
                              planTitle: title,
                              planMarkdown: markdown,
                            ),
                          );
                        },
                        hostLabel: widget.hostLabel,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                        followStreamingOutput: widget.followStreamingOutput,
                        toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
                        groupConsecutiveTools: widget.groupConsecutiveTools,
                        groupFailedTools: widget.groupFailedTools,
                        autoDrainQueue: widget.autoDrainQueue,
                        onToggleAutoDrain: widget.onToggleAutoDrain,
                        onPickImage: widget.onPickImage,
                        onRenameThread: widget.onRenameThread,
                        onDeleteThread: widget.onDeleteThread,
                        now: widget.homeNow,
                      );
                    }
                    return _buildSingleOrInspectorArea(
                      context,
                      ctrl: ctrl,
                      s: s,
                      width: width,
                      leftUsedWidth: leftUsedWidth,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        if (widget.multiPaneOverlaySidebarOpen &&
            widget.multiPaneGridActive &&
            width < 1080.0) ...[
          Positioned.fill(
            child: ExcludeSemantics(
              child: GestureDetector(
                key: const Key('multi_pane_sidebar_overlay_scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: widget.onDismissOverlaySidebar,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.24),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: math.min(
              280.0,
              math.max(220.0, width * 0.72),
            ),
            child: _SidebarSwipeLeftDetector(
              enabled: widget.multiPaneOverlaySidebarOpen,
              onSwipeCollapse: widget.onDismissOverlaySidebar,
              child: Material(
                key: const Key('multi_pane_sidebar_overlay_drawer'),
                elevation: 10,
                color: c.sidebar,
                shape: Border(right: BorderSide(color: c.border)),
                child: widget.sidebarBuilder(context),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSingleOrInspectorArea(
    BuildContext context, {
    required SessionController ctrl,
    required KiteonStrings s,
    required double width,
    required double leftUsedWidth,
  }) {
    final mainAreaWidth = math.max(320.0, width - leftUsedWidth);
    final hinge = resolveVerticalHinge(context);
    final useHingeSnap = widget.inspectorActive &&
        hinge != null &&
        widget.paneCollapsed &&
        _draggingInspectorWidth == null &&
        widget.inspectorFraction == null &&
        (hinge.leftPaneWidth - leftUsedWidth) >= 260.0 &&
        (width - hinge.rightPaneStart) >= 260.0;
    final maxInspectorW = math.max(
      240.0,
      math.min(mainAreaWidth - 280.0 - 12.0, 540.0),
    );
    final defaultInspectorW =
        (mainAreaWidth * (widget.inspectorFraction ?? 0.48))
            .clamp(240.0, maxInspectorW);
    final effectiveInspectorW = (_draggingInspectorWidth ?? defaultInspectorW)
        .clamp(240.0, maxInspectorW);

    final convWidget = GestureDetector(
      key: const Key('wide_conversation_swipe_region'),
      behavior: HitTestBehavior.translucent,
      onHorizontalDragDown: (d) {
        _convDragDownX = d.globalPosition.dx;
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragStart: (d) {
        _convDragDownX ??= d.globalPosition.dx;
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragUpdate: (d) {
        _convDragLastX = d.globalPosition.dx;
      },
      onHorizontalDragEnd: (d) {
        final vx = d.primaryVelocity ?? 0.0;
        final totalDx =
            _convDragDownX != null ? (_convDragLastX - _convDragDownX!) : 0.0;
        if (widget.paneCollapsed &&
            !widget.tabDropdownOpen &&
            (vx > 240.0 || totalDx > 60.0)) {
          unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
          widget.onSetPaneCollapsed(false);
        } else if (widget.canQuickOpenInspector &&
            !widget.tabDropdownOpen &&
            widget.activeThreadIdForInspector != null &&
            widget.activeInspectables != null &&
            (vx < -240.0 || totalDx < -60.0)) {
          unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
          widget.onOpenInspector(
            CompanionInspectorState(
              threadId: widget.activeThreadIdForInspector!,
              tab: widget.activeInspectables!.defaultTab,
            ),
          );
        }
        _convDragDownX = null;
        _convDragLastX = 0.0;
      },
      onHorizontalDragCancel: () {
        _convDragDownX = null;
        _convDragLastX = 0.0;
      },
      child: !ctrl.hasOpenConversationOrWorkspace
          ? DualPaneEmptyView(
              strings: s,
              collapsed: widget.paneCollapsed,
              canCreate: ctrl.isConnected && !ctrl.isBusy,
              onExpand:
                  widget.paneCollapsed ? widget.onTogglePaneCollapsed : null,
              onCreateThread: widget.onCreateThread,
            )
          : ConversationPane(
              key: widget.conversationPaneKey,
              controller: ctrl,
              promptController: widget.promptController,
              strings: s,
              showBackButton: false,
              hostLabel: widget.hostLabel,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              followStreamingOutput: widget.followStreamingOutput,
              toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
              groupConsecutiveTools: widget.groupConsecutiveTools,
              groupFailedTools: widget.groupFailedTools,
              autoDrainQueue: widget.autoDrainQueue,
              onToggleAutoDrain: widget.onToggleAutoDrain,
              onPickImage: widget.onPickImage,
              onRenameThread: widget.onRenameThread,
              onDeleteThread: widget.onDeleteThread,
              onCreateTabInWorkspace: widget.onCreateTabInWorkspace,
              onRenameWorkspace: widget.onRenameWorkspace,
              onArchiveWorkspace: widget.onArchiveWorkspace,
              tabDropdownOpen: widget.tabDropdownOpen,
              onTabDropdownOpenChanged: widget.onTabDropdownOpenChanged,
              onInspectDiff: (diffs, {initialPath}) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                widget.onOpenInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.diff,
                    selectedDiffPath: initialPath,
                  ),
                );
              },
              onInspectSubagent: (entry) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                widget.onOpenInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.subagent,
                    selectedSubagentEntryId: entry.id,
                  ),
                );
              },
              onInspectPlan: (title, markdown) {
                final tid = ctrl.selectedThreadId;
                if (tid == null) return;
                widget.onOpenInspector(
                  CompanionInspectorState(
                    threadId: tid,
                    tab: CompanionInspectorTab.plan,
                    planTitle: title,
                    planMarkdown: markdown,
                  ),
                );
              },
              onInPaneOverlayChanged: widget.onInPaneOverlayChanged,
              showRestoreGridButton: widget.multiPaneMode.isMultiPane &&
                  widget.maximizedPaneIndex != null,
              onToggleMaximize: (widget.multiPaneMode.isMultiPane &&
                      widget.maximizedPaneIndex != null)
                  ? widget.onRestoreMaximizedGrid
                  : null,
              now: widget.homeNow,
            ),
    );

    if (!widget.inspectorActive) {
      if (!widget.canQuickOpenInspector ||
          widget.activeThreadIdForInspector == null ||
          widget.activeInspectables == null) {
        return convWidget;
      }
      return Stack(
        children: [
          Positioned.fill(child: convWidget),
          Align(
            alignment: const Alignment(1.0, 0.22),
            child: CollapsedInspectorHandle(
              tooltip: s.inspectorOpenTooltip,
              onOpen: () => widget.onOpenInspector(
                CompanionInspectorState(
                  threadId: widget.activeThreadIdForInspector!,
                  tab: widget.activeInspectables!.defaultTab,
                ),
              ),
            ),
          ),
        ],
      );
    }

    final inspectorWidget = CompanionInspectorPane(
      controller: ctrl,
      state: widget.inspector!,
      strings: s,
      codeHighlightEnabled: widget.codeHighlightEnabled,
      onStateChanged: widget.onInspectorStateChanged,
      onClose: () {
        setState(() => _draggingInspectorWidth = null);
        widget.onCloseInspector();
      },
    );

    final hingeDividerW =
        useHingeSnap ? math.max(12.0, hinge.gapWidth) : 12.0;
    final hingeLeftConvW = useHingeSnap
        ? math.max(260.0, hinge.leftPaneWidth - leftUsedWidth)
        : 0.0;
    final actualHingeInspectorW = useHingeSnap
        ? math.max(
            240.0,
            mainAreaWidth - hingeLeftConvW - hingeDividerW,
          )
        : effectiveInspectorW;

    final dividerWidget = DraggableInspectorDivider(
      key: useHingeSnap
          ? const Key('hinge_aligned_inspector_divider')
          : const Key('wide_inspector_resize_divider'),
      tooltip: s.resizeInspectorTooltip,
      width: hingeDividerW,
      dragging: _draggingInspectorWidth != null,
      onDragStart: () {
        setState(() {
          _draggingInspectorWidth = actualHingeInspectorW;
        });
      },
      onDragUpdate: (deltaDx) {
        setState(() {
          final base = _draggingInspectorWidth ?? effectiveInspectorW;
          _draggingInspectorWidth =
              (base - deltaDx).clamp(120.0, maxInspectorW);
        });
      },
      onDragEnd: (velocityX) {
        final current = _draggingInspectorWidth ?? effectiveInspectorW;
        if (velocityX > 450.0 || current < 190.0) {
          unawaited(HapticFeedback.lightImpact().catchError((Object _) {}));
          setState(() => _draggingInspectorWidth = null);
          widget.onCloseInspector();
          return;
        }
        final clamped = current.clamp(240.0, maxInspectorW);
        setState(() => _draggingInspectorWidth = null);
        widget.onInspectorFractionChanged(
          (clamped / mainAreaWidth).clamp(0.32, 0.64),
        );
      },
      onDragCancel: () {
        if (_draggingInspectorWidth != null) {
          setState(() => _draggingInspectorWidth = null);
        }
      },
      onDoubleTapReset: () {
        unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
        setState(() => _draggingInspectorWidth = null);
        widget.onInspectorFractionChanged(null);
      },
    );

    if (useHingeSnap) {
      return Row(
        key: const Key('hinge_aligned_inspector_split'),
        children: [
          SizedBox(width: hingeLeftConvW, child: convWidget),
          dividerWidget,
          Expanded(child: inspectorWidget),
        ],
      );
    }

    return Row(
      key: const Key('wide_inspector_split'),
      children: [
        Expanded(child: convWidget),
        dividerWidget,
        SizedBox(
          width: effectiveInspectorW,
          child: inspectorWidget,
        ),
      ],
    );
  }
}

class _SidebarSwipeLeftDetector extends StatefulWidget {
  const _SidebarSwipeLeftDetector({
    this.gestureKey,
    required this.enabled,
    this.haptic = false,
    required this.onSwipeCollapse,
    required this.child,
  });

  final Key? gestureKey;
  final bool enabled;
  final bool haptic;
  final VoidCallback onSwipeCollapse;
  final Widget child;

  @override
  State<_SidebarSwipeLeftDetector> createState() =>
      _SidebarSwipeLeftDetectorState();
}

class _SidebarSwipeLeftDetectorState extends State<_SidebarSwipeLeftDetector> {
  final Map<int, Offset> _pointerDown = {};
  double? _dragDownX;
  double _dragLastX = 0.0;
  bool _triggered = false;

  @override
  void didUpdateWidget(covariant _SidebarSwipeLeftDetector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _triggered) {
      _triggered = false;
    }
  }

  void _trigger() {
    if (_triggered || !widget.enabled) return;
    _triggered = true;
    if (widget.haptic) {
      unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    }
    widget.onSwipeCollapse();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (ev) {
        if (_pointerDown.isEmpty) {
          _triggered = false;
        }
        _pointerDown[ev.pointer] = ev.position;
      },
      onPointerUp: (ev) {
        final start = _pointerDown.remove(ev.pointer);
        if (start == null || !widget.enabled) return;
        final dx = ev.position.dx - start.dx;
        final dy = ev.position.dy - start.dy;
        if (dx < -56.0 && dx.abs() > dy.abs() * 1.4) {
          _trigger();
        }
      },
      onPointerCancel: (ev) {
        _pointerDown.remove(ev.pointer);
      },
      child: GestureDetector(
        key: widget.gestureKey,
        behavior: HitTestBehavior.translucent,
        onHorizontalDragDown: (d) {
          _dragDownX = d.globalPosition.dx;
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragStart: (d) {
          _dragDownX ??= d.globalPosition.dx;
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragUpdate: (d) {
          _dragLastX = d.globalPosition.dx;
        },
        onHorizontalDragEnd: (d) {
          final vx = d.primaryVelocity ?? 0.0;
          final totalDx =
              _dragDownX != null ? (_dragLastX - _dragDownX!) : 0.0;
          if (widget.enabled && (vx < -220.0 || totalDx < -52.0)) {
            _trigger();
          }
          _dragDownX = null;
          _dragLastX = 0.0;
        },
        onHorizontalDragCancel: () {
          _dragDownX = null;
          _dragLastX = 0.0;
        },
        child: widget.child,
      ),
    );
  }
}
