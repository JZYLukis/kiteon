import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

const int kMaxWorkspaceLineageDepth = 2;

@immutable
class OrderedWorkspaceEntry {
  const OrderedWorkspaceEntry({
    required this.workspace,
    required this.lineageDepth,
  });

  final WorkspaceDescriptor workspace;
  final int lineageDepth; // clamped 0..2
}

/// Orders workspaces inside a single project bucket using parent-child lineage
/// (`parentWorkspaceId`). Preserves caller sibling order, breaks cycles safely,
/// treats missing parents as roots, and clamps visual indentation depth to 0..2.
List<OrderedWorkspaceEntry> orderWorkspacesWithLineage(
  List<WorkspaceDescriptor> workspaces,
) {
  if (workspaces.length <= 1) {
    return workspaces
        .map((w) => OrderedWorkspaceEntry(workspace: w, lineageDepth: 0))
        .toList(growable: false);
  }

  final byId = <String, WorkspaceDescriptor>{
    for (final ws in workspaces) ws.workspaceId: ws,
  };
  final childrenByParent = <String, List<WorkspaceDescriptor>>{};
  final roots = <WorkspaceDescriptor>[];

  for (final ws in workspaces) {
    final parentId = ws.parentWorkspaceId?.trim();
    if (parentId != null &&
        parentId.isNotEmpty &&
        parentId != ws.workspaceId &&
        byId.containsKey(parentId)) {
      childrenByParent.putIfAbsent(parentId, () => []).add(ws);
    } else {
      roots.add(ws);
    }
  }

  final visited = <String>{};
  final out = <OrderedWorkspaceEntry>[];

  void visit(WorkspaceDescriptor ws, int depth) {
    if (!visited.add(ws.workspaceId)) return;
    final clampedDepth = depth > kMaxWorkspaceLineageDepth
        ? kMaxWorkspaceLineageDepth
        : (depth < 0 ? 0 : depth);
    out.add(OrderedWorkspaceEntry(workspace: ws, lineageDepth: clampedDepth));
    final children = childrenByParent[ws.workspaceId];
    if (children != null) {
      for (final child in children) {
        visit(child, depth + 1);
      }
    }
  }

  for (final root in roots) {
    visit(root, 0);
  }
  // Safety pass for pure cycle components (e.g. A -> B -> A with no external root).
  for (final ws in workspaces) {
    if (!visited.contains(ws.workspaceId)) {
      visit(ws, 0);
    }
  }
  return List.unmodifiable(out);
}
