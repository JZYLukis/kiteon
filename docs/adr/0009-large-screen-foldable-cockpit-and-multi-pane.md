# ADR 0009: Large-Screen & Foldable Adaptive Cockpit, Companion Inspector & Multi-Pane Sessions

- **Status**: Accepted
- **Date**: 2026-12-03
- **Deciders**: Maintainer
- **Related**:
  - [ADR 0004: Conversation Turn-Grouped Document Flow & Progressive Disclosure](0004-conversation-turn-flow-and-progressive-disclosure.md)
  - [ADR 0006: Optional Project/Workspace Hierarchy & Collapsible Tab Switcher](0006-optional-workspace-hierarchy-and-tab-switcher.md)
  - [ADR 0007: Universal Mobile Cockpit Positioning, Desktop Daemon Hub & Mobile Restraint](0007-universal-mobile-cockpit-and-capability-contract.md)
  - [Project Development Blueprint & Roadmap](../PROJECT_PLAN.md)

---

## 1. Context

Kiteon Mobile already switches between `< 600dp` single-pane and `>= 600dp` dual-pane layouts while preserving active conversation state across fold/unfold transitions. However, real-world usage on **unfolded book-style foldables** (near-square canvases around `~680–840dp` wide) and **tablets / wide screens** differs fundamentally from narrow slab phones in five ways:

1. **Near-square geometry**: Unfolding doubles horizontal width (making wide Markdown tables, code blocks, Diffs, and dense dialogs readable without constant horizontal scrolling), while vertical height becomes tight once an on-screen keyboard appears.
2. **Two-handed edge thumb reach**: When holding an unfolded screen with both hands, thumbs naturally rest along the lower-left and lower-right edges; the center and top-center become hard-to-reach dead zones.
3. **Physical fold / hinge line**: Content or single stretched cards centered across the display straddle the fold crease; splitting panes or guttered two-column grids cleanly along the center/hinge turns the fold into a natural visual boundary.
4. **Dual-cadence cover-to-inner workflow**: Users glance/approve quickly on the narrow outer screen and unfold mid-conversation specifically to see more content (tables, code, diffs, modals) or orchestrate parallel agent sessions.
5. **Existing gaps**:
   - Unfolding mid-conversation currently keeps the left sidebar open (`34%` width), shrinking the conversation pane to `~450–500dp` so wide tables still scroll horizontally.
   - Modals and dropdowns stretch single-column rows across the center crease instead of utilizing width via two-column grids.
   - Opening full Diffs, Subagent details, or long Plans pushes full-screen pages or obscures the conversation + composer, preventing side-by-side review and reply.
   - Workspace Tabs remain hidden behind a collapsed dropdown even when Row 2 of the wide header has ample width for one-tap desktop-style Tab chips.
   - Monitoring 2–4 concurrent desktop agents currently forces repeated switching instead of leveraging the Daemon's native concurrent multi-thread subscription support.

All enhancements strictly preserve [ADR 0007](0007-universal-mobile-cockpit-and-capability-contract.md)'s mobile restraint red lines: **no mobile code editor, no repository file-tree IDE, no PTY/xterm terminal, and zero third-party native dependencies**.

---

## 2. Decisions

### 2.1 Smart Unfold Entry, Preserved Two-Tier Header & Inline Workspace Tab Strip
1. **Intent-aware sidebar default on narrow → wide transition**:
   - Unfolding while **inside an active conversation** automatically collapses the left task sidebar so the conversation immediately receives the full `700dp+` width for wide tables, code, and prose.
   - Unfolding from **Task Home** (no open conversation) shows the dual-pane shell (`left task list + right empty/selected conversation`).
   - Users can always expand/collapse or drag-resize the sidebar manually at any time.
2. **Preserved two-tier top bar + wide inline Workspace Tab strip**:
   - Retain the clear two-tier top header (`TaskHomeShell` global host bar + `ConversationPane` header).
   - When `activeWorkspace != null` (capability-gated per [ADR 0006](0006-optional-workspace-hierarchy-and-tab-switcher.md)) and the conversation header has wide room (`>= 520dp`), render **inline clickable Workspace Tab chips** (`[Tab 1] [Tab 2] [+]`) directly on Row 2 for one-tap tab switching while keeping overflow/workspace actions accessible via the dropdown trigger.

### 2.2 Touch-First Wide-Screen Gesture Architecture
1. **Official Android Edge Gesture Exclusion (`MainActivity.kt`)**:
   - Use Android 10+ `View.setSystemGestureExclusionRects` via a minimal zero-dependency `MethodChannel` strictly within Android's documented `<= 200dp` per-edge ceiling (~160dp vertical strip aligned with natural lower-middle thumb rest zones on the left and right edges, active only on wide layouts).
   - Subtle visual edge handles sit inside those exclusion zones: pulling inward from the left thumb handle opens/pins the Left Task Sidebar; pulling inward from the right thumb handle opens the Right Companion Inspector (when inspectable content exists). The rest of each screen edge retains normal OS Back navigation.
2. **Safe In-Body Horizontal Swipe & Draggable Pane Divider**:
   - Horizontal swipe gestures in non-scrolling conversation space cleanly reveal/dismiss the left sidebar or right inspector while yielding to horizontally scrollable code blocks, Markdown tables, and text selection.
   - Draggable vertical split divider supports finger resizing (persisted in `UiPrefsController`) and flick-to-collapse.

### 2.3 Tiered Wide Reading Width & Two-Column Guttered Modals
1. **Tiered content width inside full-width conversations**:
   - Ordinary prose paragraphs and the composer apply a comfortable centered max width only on ultra-wide displays (`> 820dp`), while remaining near full-width on `~700–820dp` unfolded foldables for maximum vertical information density.
   - **Markdown tables, fenced code blocks, and inline diffs always span 100% of available pane width**, with clean horizontal scroll affordances when ultra-wide tables still exceed viewport width.
2. **Two-column guttered bottom/top sheets (`>= 600dp`)**:
   - Preserve familiar bottom-sheet and top-dropdown navigation mental models across outer and inner screens.
   - Widen sheet bounds appropriately on wide screens and lay out repetitive items/cards in **two balanced columns separated by a clean center gutter** (`UsageQuickSheet` quota cards, `SessionControlsSheet` mode/model options, `BackendCapabilitiesSheet` items, `HostSwitcherSheet` host cards, `WorkspaceTabDropdown` tabs, `_EngineHandoffSheet` engines) — naturally avoiding the center fold line while doubling glanceable density.

### 2.4 Right Companion Inspector (`Diff + Subagent + Plan`) & Two-Column Full-Screen Diff Viewer
1. **Docked Right Companion Inspector**:
   - On wide screens (`>= 600dp`), tapping full Diff, Subagent details, or a full Plan opens a **docked Right Companion Inspector pane** beside the Conversation + Composer (auto-collapsing the Left Task Sidebar on `< 1080dp` so both halves stay roomy and snap cleanly to any vertical physical fold/hinge via `MediaQuery.displayFeaturesOf`).
   - **Bottom-aligned thumb control bar**: Inspector mode tabs (`Diff` / `Subagent` / `Plan`), file selector, full-screen expand, and close actions live along the **bottom edge of the Right Inspector**, right under the user's right thumb and visually balanced with the left pane's composer bar.
2. **Two-Column Full-Screen `DiffViewerPage` on Wide Screens**:
   - Expanding to full-screen Diff on wide screens renders a **left directory-grouped changed-files sidebar** + **right code diff viewer** with a **Unified / Side-by-Side (Split)** toggle (automatically falling back to single-column accordion on `< 600dp`).

### 2.5 Multi-Pane Concurrent Agent Cockpit (`1 / 2 / 3 [2+1, 1+2] / 4 [2×2]`)
1. **Zero-daemon-change concurrent subscriptions (`SessionController`)**:
   - Kiteon Daemon and `kiteon-e2ee-v1` already support multiple concurrent `subscribe_thread` subscriptions per client. Generalize `SessionController` to track `openPaneThreadIds` + `focusedThreadId` and accept optional explicit `threadId` on thread-scoped mutations (`sendPrompt`, `cancelTurn`, `replyPermission`, `setMode`, `setConfigOption`, `enqueuePrompt`, `loadOlderHistory`), preserving full backward compatibility.
2. **Supported Grid Topologies & Focus Mechanics**:
   - `1` (single), `2` (left + right), `3-top` (2 top + 1 wide bottom), `3-bottom` (1 wide top + 2 bottom), and `4` (2×2 quad grid), selectable via a clean top-bar layout grid picker or one-tap "Add to split" from the task sidebar.
   - Every multi-pane cell uses a compact header (`~36dp`) with title, live status indicator, thread swap, temporary **Maximize / Restore**, and close actions. Urgent permission approval cards remain directly actionable inside their own cell without switching focus.
   - Opening Diff / Subagent / Plan from any cell in `2/3/4`-pane temporarily transitions into the roomy `Focused Conversation | Right Companion Inspector` split; closing the inspector restores the exact prior `2/3/4` grid untouched.
3. **Global Bottom Reply Strip with Spatial Keyboard Avoidance (Multi-Pane Mode)**:
   - While monitoring `2/3/4` panes, individual cells hide their embedded composers so 100% of vertical cell area shows conversation and approvals.
   - A single slim one-line reply bar anchors at the bottom (`→ [Focused Thread] · Tap to reply…`), switching target and persisted draft automatically whenever the user taps any pane (indicated by a crisp Teal focus outline).
   - Tapping the reply strip expands the full Composer + soft keyboard with **row-aware spatial behavior**:
     - **Focused pane in top row**: Composer + keyboard overlay the bottom row cleanly while the top focused pane stays stationary and fully visible.
     - **Focused pane in bottom row** (or full-height 2-pane): the focused bottom row glides upward directly above the expanded Composer + keyboard (temporarily tucking the top row away) so the user always sees the exact conversation they are replying to. Sending or dismissing the keyboard smoothly restores the multi-pane grid.

### 2.6 Physical Hinge Alignment, Fold Continuity & Keyboard Shortcuts
1. **Native `DisplayFeature` Hinge Alignment**: Vertical 2-pane and 2×2 splits snap to vertical `fold`/`hinge` bounds reported by `MediaQuery.displayFeaturesOf(context)` with clean crease clearance (zero external plugins). Tabletop/Flex half-folded mode is intentionally deferred until standard flat unfolded ergonomics are field-validated.
2. **Seamless Fold ↔ Unfold Continuity**: Folding back to `< 600dp` transitions directly into the currently focused pane's thread while preserving the multi-pane layout in memory so unfolding again restores all open panes seamlessly.
3. **Lightweight External Keyboard Shortcuts**: `Ctrl/Cmd+Enter` to send, `Esc` to close search/inspector/reply overlay, and `Alt+1..4` to focus panes 1–4.

---

## 3. Sequential Rollout Plan

Delivered in three sequential, independently verified batches *(landed on `main`; targeting the upcoming `v1.1` release, not included in the `v1.0.0` / `v1.0.1` release tags)*, each gated by automated unit/widget tests, `quality_gate.sh`, and an independent adversarial review per Rule 6:

1. **Batch 1 — Wide Foundation, Gestures, Inline Tabs, Tiered Tables & Two-Column Modals**
2. **Batch 2 — Bottom-Tabbed Right Companion Inspector (`Diff` / `Subagent` / `Plan`), Hinge Alignment & Two-Column Split `DiffViewerPage`**
3. **Batch 3 — Multi-Pane Concurrent Cockpit (`1 / 2 / 3 / 4`), Global Focus-Aware Bottom Reply Overlay, Fold Continuity & Keyboard Shortcuts**

---

## 4. Consequences

- **Positive**: Turns unfolded foldables and tablets into a genuinely differentiated mobile AI coding cockpit — wide tables and multi-column sheets eliminate tedious horizontal scrolling, side-by-side Diff/Subagent/Plan review removes screen-flipping, and 2–4 concurrent agent panes unlock parallel supervision with zero daemon/protocol changes.
- **Trade-offs**: Increases Flutter layout and `SessionController` state surface; mitigated via strict sequential batching, deterministic widget tests across narrow (`390dp`), unfolded foldable (`720–800dp` with simulated `DisplayFeature` hinge), and ultra-wide (`1100dp`) viewports, and zero changes to `< 600dp` single-pane simplicity.
