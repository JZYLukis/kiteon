# ADR 0006: Optional Project/Workspace Hierarchy, Workspace Management & Collapsible Tab Switcher

- **Status**: Accepted
- **Date**: 2026-11-29
- **Related**:
  - [ADR 0001: Architecture & Modular Boundaries](0001-architecture-and-modular-boundaries.md)
  - [ADR 0002: Protocol & E2EE Design](0002-protocol-and-e2ee-design.md)
  - [ADR 0005: Pluggable Daemon Backend & Paseo Bridge](0005-pluggable-daemon-backend-and-paseo-bridge.md)

---

## 1. Context

External desktop agent hosts such as **Paseo** (`--backend paseo`) organize sessions in a three-level hierarchy:

```text
Project (repository / root folder)
  └── Workspace (local directory or isolated Git worktree, with title/branch/pin state)
        └── Tabs (one or more Agent conversations, terminals, etc.)
```

Previously, Kiteon flattened all Paseo agents into a single `ThreadSummary` list grouped solely by `cwd` string, losing:
- Project grouping (parallel Git worktrees of the same repository split into unrelated folders);
- Logical workspace identity, custom workspace titles, branch badges, and empty workspaces;
- In-workspace Tab switching and workspace-scoped Tab creation (`workspaceId`).

At the same time, Kiteon's future native desktop workbench (`apps/desktop`) has **not yet committed** to a fixed three-level project/workspace/tab model, and the default native ACP backend (`--backend acp`) operates directly on `cwd`-scoped threads.

We therefore need an architecture that delivers a first-class `Project → Workspace → Tab` experience for workspace-capable backends (starting with `--backend paseo`) **without coupling core protocol semantics or constraining Kiteon's future native desktop design**.

---

## 2. Decisions

### 2.1 Optional, Capability-Negotiated Protocol Extension (`@kiteon/protocol`)

All workspace hierarchy features are strictly **additive and optional**:

1. **Optional hierarchy metadata on `ThreadSummary`**:
   - `projectId?: string`, `projectName?: string`, `workspaceId?: string`, `workspaceTitle?: string`, `workspaceKind?: "directory" | "worktree"`, `branch?: string`.
   - Native ACP omits these fields; older clients ignore unknown optional fields cleanly.
2. **Optional `workspaceId` on `create_thread`**:
   - Allows creating a new conversation Tab directly inside a target workspace (including empty workspaces), while keeping `cwd` present for backward compatibility.
3. **Optional Workspace Directory & Management RPCs**:
   - `list_workspaces` → `{ supported: boolean, projects: ProjectDescriptor[], workspaces: WorkspaceDescriptor[] }`.
   - `workspaces_updated` push event (`DaemonMessage`) → live `{ projects, workspaces }` snapshots on workspace/project create, rename, archive, or status metadata updates.
   - `create_workspace` (local `directory` or Git `worktree` with `branch-off` / `checkout` mode, optional `branchName` / `baseBranch` / `title`).
   - `rename_workspace` (`workspaceId`, `title`).
   - `archive_workspace` (`workspaceId`, mapped to reversible `archiveWorkspace` in Paseo).
4. **Graceful Degradation**:
   - `DaemonCore` (`--backend acp`) does not implement workspace methods; `KiteonSessionRouter` returns `{ supported: false, projects: [], workspaces: [] }` for `list_workspaces` and `UNSUPPORTED_BY_BACKEND` for mutations.
   - Mobile clients call `list_workspaces` best-effort after `list_threads`. Against native ACP or older daemons, `workspaceHierarchySupported` stays `false` and Task Home retains its exact legacy `cwd` grouping.

### 2.2 Paseo Bridge Integration (`@kiteon/bridge-paseo`)

- Hydrates and observes live projects (`listProjects` + `project.update` event) and active non-internal, non-background workspaces (`fetchWorkspaces` + `observeWorkspaces`).
- Enriches every translated `ThreadSummary` with `workspaceId`, `workspaceTitle`, `workspaceKind`, `branch`, `projectId`, and `projectName`.
- Maps `create_thread(..., workspaceId)` directly to `client.createAgent({ ..., workspaceId })`.
- Maps `create_workspace`, `rename_workspace`, and `archive_workspace` directly to Paseo's official `@getpaseo/client` SDK (`createWorkspace`, `setWorkspaceTitle`, `archiveWorkspace`).

### 2.3 Mobile UI & Navigation Semantics (Aligned User Scenarios)

1. **Task Home (`Workspaces` view — 2 levels max on Home)**:
   - `Recent` tab remains a flat chronological feed (`Today` / `Yesterday` / `This Week` / `Earlier`) for instant attention triage.
   - `Workspaces` tab switches dynamically:
     - When `workspaceHierarchySupported == false`: unchanged `cwd` grouping.
     - When `workspaceHierarchySupported == true`: collapsible **Project** headers → **Workspace** cards (showing title, directory vs. worktree icon, branch pill, tab count / empty state, and aggregated running/waiting indicators). Tapping a Workspace opens its conversation view directly on the highest-priority Tab (waiting permission → running → most recent), or an Empty Workspace view with 1-tap `+ New Tab`.
2. **In-Conversation Collapsible Drop-Down Tab Switcher**:
   - **Default collapsed** (zero vertical space overhead during normal reading/chatting).
   - The conversation header surfaces a compact workspace/tab affordance (with tab count + subtle indicator if any sibling tab in the same workspace is running or waiting for permission).
   - Tapping the header affordance smoothly drops down an inline compact panel directly below the header listing all Tabs in the active Workspace (with status, engine, rename/delete actions, and a `+ New Tab` button pre-bound to the current Workspace), plus quick Workspace actions (`Rename`, `Archive`). Selecting a Tab or tapping the backdrop auto-collapses the drop-down.
3. **Mobile Workspace Management (Capability-Gated)**:
   - Visible only when `workspaceHierarchySupported == true`:
     - Create Workspace (choose Project or custom path; `Local Directory` or `Git Worktree` `branch-off` / `checkout`);
     - Rename Workspace;
     - Reversible Archive Workspace (with confirmation explaining local directories remain untouched).

---

## 3. Consequences

- **Positive**: Seamless alignment with Paseo Desktop's `Project → Workspace → Tab` workflow while keeping mobile vertical density crisp and single-tap fast; zero breaking changes for `--backend acp` or older daemons; zero lock-in for Kiteon's future native desktop client.
- **Trade-offs**: Non-chat Paseo tabs (interactive terminals, browser previews) remain out of scope for this ADR and may be added later as independent optional capabilities if needed.
