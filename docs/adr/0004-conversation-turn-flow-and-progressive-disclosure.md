# ADR 0004 — Conversation Turn-Grouped Document Flow & Progressive Disclosure

- **Status**: Accepted
- **Date**: 2026-11-28
- **Deciders**: Maintainer

---

## Context

Real-world coding agent turns frequently interleave multiple reasoning blocks, file reads, shell commands, file edits, and intermediate status notes before producing a final response. Rendering each `assistantTurn` and `toolCall` as an independent bordered `Card` (with nested grey containers for reasoning) creates severe visual fragmentation on mobile screens:

1. A single 5-step turn explodes into 6–8 stacked bordered cards ("card fatigue"), pushing earlier context off-screen and making multi-turn threads hard to scan.
2. Wrapping assistant prose in bordered cards wastes ~24 dp of horizontal reading width on narrow portrait screens where Markdown tables and code blocks need space.
3. Heavy solid-fill dark user bubbles dominate the viewport on long prompts, whereas light-first monochrome UI benefits from restrained anchor styling.
4. Completed tool calls repeatedly display redundant `"Completed"` status badges and separate cards for consecutive read-only or shell steps.

---

## Decision

Adopt a **Turn-Grouped Document Flow** with progressive disclosure in `apps/mobile`:

1. **Turn Grouping & Collapsible Work Header (`TurnWorkSection`)**:
   - Group all contiguous agent work (`assistantTurn`, `toolCall`, `error`) following a user prompt (or segment boundary) into a single turn group.
   - When a turn contains collapsible work (reasoning, tool calls, or multiple segments), render a borderless turn header with a subtle bottom hairline (`border` at 50% alpha):
     - **Running**: Amber `running` color showing live elapsed seconds (`Working · Ns`) and **default expanded** so real-time progress streams visibly in strict chronological order.
     - **Completed**: Automatically collapses intermediate steps via a `300 ms` `easeInOutCubic` `AnimatedSize` transition (respecting `MediaQuery.disableAnimationsOf`), leaving a quiet `foregroundSubtlest` summary header (`Worked Ns` with right-aligned `HH:mm` clock and chevron), the **borderless final assistant reply**, and any **file-edit inline diffs** visible outside the fold.
     - **Exceptions**: Error/interrupted turns and tool-only turns without a visible assistant reply default **expanded** so failures and standalone actions are never hidden. If the user manually collapses a running turn, completion respects that explicit choice. In-session search temporarily reveals any collapsed turn, group, reasoning, or tool containing the active match without mutating user collapse preferences.
   - Plain direct Q&A turns (single text-only reply with no reasoning or tool calls) omit the turn bar and render prose directly.

2. **Borderless Document-Flow Assistant Prose**:
   - Remove outer `Card` chrome from assistant responses so Markdown prose flows directly on the background canvas. Preserve physical surfaces strictly where boundaries convey meaning (code blocks, tables, inline diffs, permission banners, and modals).
   - Anchor the subtle reply-copy action once at the tail of each completed turn rather than repeating it under intermediate fragments.

3. **Single-Line Reasoning with Left Guide Bar (`ReasoningRow`)**:
   - Default both streaming and completed reasoning blocks to a compact borderless row:
     - **Streaming**: Amber `ShimmerText` `"Thinking"` + latest trailing line preview (head-clipped safely across surrogate pairs so live output never freezes on the opening sentence).
     - **Completed**: Freezes measured duration (`Thought for Ns` / `思考 · 持续了 Ns`) in `foregroundSubtlest`.
   - Expanding reveals a `240 dp` max-height scrollable pane with a **2 px left guide line** (a visual cue reserved exclusively for reasoning).

4. **Quiet Tool Rows, Consecutive Grouping & Failure Auto-Expand**:
   - Render tool calls as compact borderless `14 px` sans-serif rows (`vertical: 5 dp`) rather than cards. Running tools use amber icon + `ShimmerText`; completed tools step down to `foregroundSubtlest` and hide redundant `"Completed"` labels (showing status text only for running, pending, failed, or cancelled states).
   - Group **≥ 2 consecutive** successful read/search tools into a single collapsible `"Explored · N items"` row and **≥ 2 consecutive** successful shell/command tools into `"Terminal · N commands"`. Never merge file-edit tools (with diffs) or failed tools.
   - Auto-expand failed or cancelled tool calls by default (unless manually collapsed) so errors remain immediately readable on touch devices without hover tooltips.

5. **Light-Surface User Anchor Bubble**:
   - Replace heavy solid-fill user bubbles with a restrained light-mode surface (`brand` 6% fill + `foreground` 15% border) paired with an independent **3 px `brandAccent` left anchor bar** (built via `IntrinsicHeight` + `Row`, never non-uniform `Border` + `borderRadius`). In dark mode, elevate the bubble slightly above cards using `secondary` fill + `border`.
   - Note: `brandAccent` currently retains a temporary blue placeholder palette; Kiteon's final project/app logo mark and brand accent palette will be decided in a dedicated pre-release Visual Identity step (tracked in [PROJECT_PLAN.md](../PROJECT_PLAN.md)).

6. **Inline Handoff & Segment Dividers**:
   - Render `segmentDivider` and cross-engine `handoff` markers as lightweight centered hairline dividers (`─ ⇄ engineA → engineB · Context attached ─`) matching the borderless timeline aesthetic.

---

## Consequences

- **Positive**: Dramatically higher information density and visual calm on mobile screens; multi-step turns read like a coherent engineering log while running and condense cleanly to results + diffs once done; zero daemon or wire-protocol breaking changes (derived cleanly from existing `EventRecord.ts` and ACP `tool_call.kind`).
- **Trade-off**: `TimelineEntry` in `kiteon_client` gains optional nullable metadata (`ts`, `thoughtEndedAt`, `completedAt`, `toolKind`) that remains fully backward-compatible with older cached snapshots.

---

## Amendment (2026-11-29) — Inline Subagent Visibility & Cross-Category Tool Merging

Real-world multi-agent sessions exposed two streaming density gaps:
1. Subagent tool calls (`Agent` / `Task` / `sub_agent` / Paseo `provider_subagents`) rendered as opaque single-line wrench rows with no visibility into role, live progress, nested steps, prompt, or output.
2. Grouping only strictly same-kind consecutive tools fragmented alternating shell/web/file/search/todo runs into 10+ rows.

Updated rules:
1. **Cross-category quiet tool merging**: Contiguous runs of ≥ 2 non-diff, non-failed, non-subagent tools merge into one collapsible activity row summarizing fine-grained action buckets (e.g., `查阅 6 网页 · 2 文件 · 搜索 3 次 · 运行 14 命令` / `6 pages · 2 files · 3 searches · 14 cmds`), keyed stably by the first entry's `id@seq` so streaming growth preserves manual expansion state. Individual tool rows also support tap-to-expand for structured inputs, todo checklists, and bounded outputs.
2. **Dedicated inline subagent rows (`SubagentRow` + `SubagentDetailSheet`)**: Subagent calls are never swallowed into generic tool groups. Each renders with a left status rail, role badge, headline, live step count, and 1-line live activity preview; tapping expands an inline scrollable drawer (steps, summarized sub-tools, prompt, output) with a one-tap full-height modal sheet for inspecting long timelines. On Paseo hosts, `PaseoBridgeBackend` hydrates and subscribes to `provider_subagents` timelines automatically and merges them onto the corresponding `toolCallId`.

---

## Amendment (2026-11-29) — Smart Tool Details & Bottom-Following Preferences

Three concrete usage scenarios drive this refinement:
1. A reader already at the latest entry follows streaming output continuously; an upward drag immediately pauses following so historical reading is never yanked back to the bottom.
2. A turn containing many successful file edits opens as compact one-line summaries with diff totals, not a screen full of code. Failed/denied tools still auto-expand in the default smart mode.
3. Search matches and explicit per-entry expansion choices take priority over global defaults and are never collapsed by a preference rebuild.

Updated rules:
1. **Persisted conversation display controls**: `UiPrefsController` stores follow-streaming (default on), tool-details mode (`smart` / `collapsed` / `expanded`, default `smart`), and consecutive-tool grouping (default on). Grouping eligibility is unchanged: edits, failures, and subagents remain standalone. Per-entry expansion maps remain owned by `ConversationPane` for the current thread/view session.
2. **Expansion precedence**: temporary search reveal > explicit per-entry manual choice > selected global mode. Smart mode expands only failed/denied tool details; successful edit/diff rows remain visible outside a collapsed turn as compact headers with `+N/-N`, revealing code only on demand. Collapse-all and expand-all do not erase manual choices.
3. **Bottom-following contract**: initial hydrated-thread alignment and explicit send/reply/jump-to-latest actions always target the latest entry, even when automatic following is disabled. Streaming follow uses post-frame non-animated alignment plus bounded settling across the `300 ms` height-animation window and scroll-metrics corrections, avoiding overlapping `animateTo` calls. Direct user scrolling cancels pending programmatic alignment; when follow is disabled, actual post-layout distance controls jump-to-latest visibility.

---

## Amendment (2026-11-29) — Unified Edit & Optional Failure Grouping + Collapsed-Turn Change Summaries

Real-world multi-edit turns showed two remaining density bottlenecks:
1. Excluding every `Edit` / `Write` call from tool grouping left long edit runs and interleaved `Read -> Edit -> Command` workflows fragmented into dozens of unmerged rows.
2. In collapsed completed turns, hoisting every diff-bearing tool individually outside the turn header spilled repeated per-edit rows above the final reply even when multiple edits targeted the same file.

Updated rules:
1. **Edits merge into contiguous tool-activity groups**: `ToolActionBucket.fileEdit` joins cross-category grouping in `buildTurnWorkUnits` alongside read/search/web/terminal/todo calls, displaying combined `+N -M` diff totals inline (`Edited N files (M edits)` for pure edit runs, `M edits` in mixed runs). **Subagents always remain standalone.**
2. **Failed calls merge by default (configurable in Settings)**: `UiPrefsController.groupFailedTools` (default `true`, toggled under Settings when consecutive grouping is enabled) folds failed/denied/cancelled calls into contiguous runs with a visible destructive failure count badge (`N failed`) while keeping failed child details auto-expanded in `smart` mode once the group opens. Disabling `groupFailedTools` restores standalone failed tool rows.
3. **Collapsed-turn change summary (`TurnDiffSummaryGroupRow`)**: Outside a collapsed completed turn, a single diff-bearing edit remains a compact 1-line `QuietToolRow`; `>= 2` diff-bearing edits (when consecutive grouping is enabled) merge into one collapsible summary row showing distinct file count, edit count, failure badge (if any), and total `+N -M`. When all edits target a single file, one tap expands its merged `InlineDiffPreview`; across multiple files, expanding reveals one per-file row that opens its merged inline diff on demand. In-session search auto-reveals matching summaries and files without mutating manual collapse state.
