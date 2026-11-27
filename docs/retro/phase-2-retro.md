# Phase 2 Retrospective — Native Mobile UX, Rich Rendering & Daily-Driver Polish

> **Status**: Complete  
> **Scope**: `apps/mobile` (`kiteon_mobile` + `packages/kiteon_client`) and multimodal ACP image attachment support in `@kiteon/protocol` & `@kiteon/daemon`.

---

## 1. Delivery Summary (3 Sequential Batches)

Phase 2 transformed the minimal Phase 1 Flutter verification shell into a daily-driver, local-first, bilingual (English / Simplified Chinese) mobile ACP client without introducing any telemetry, vendor lock-in, or legacy non-ACP transport dependencies.

### Batch 1 — Design System, Task Home, QR Pairing & Demo Mode (`70ab5c1`)
- **Theme & Accessibility (`lib/core/theme.dart`)**: Dual light/dark `AppThemeSpec` design tokens with monochrome structure, single brand accent (`#134CFF` light / `#4099FF` dark), and automated WCAG AA (`>= 4.5:1`) alpha-composited contrast verification across all three foreground tiers in both themes.
- **Task Home & Navigation (`lib/ui/task_home_shell.dart`, `task_home_model.dart`, `host_switcher_sheet.dart`)**: Opens directly into Task Home (`Recent` / `Workspaces` grouping + search + `600dp` narrow single-pane / wide dual-pane breakpoint) whenever `>= 1` paired host exists or Demo Mode is active; top-bar Host Switcher pill handles multi-host switching, removal, and modal QR/URI pairing.
- **QR Pairing & Demo Mode (`lib/ui/qr_scan_page.dart`, `pairing_page.dart`, `lib/demo/demo_client.dart`)**: Camera QR scanning (`mobile_scanner`) with one-time pairing token hygiene (never echoed back into text fields or persisted) and a zero-network offline Demo Mode for instant UI preview and deterministic tests.

### Batch 2 — Rich Conversation Rendering, Diffs, A2 Collapse & Search (`94a2b47`)
- **Markdown & Syntax Highlighting (`lib/ui/markdown_view.dart`, `lib/core/code_highlight.dart`)**: CommonMark AST-based language extraction (`builders['pre']` reading child `<code>` `language-*` classes), bounded LRU syntax highlight cache (64 entries / 512K chars), streaming bypass to keep frame times smooth, one-tap copy bar free of font-scale overlap, and safe local file-path link encoding.
- **Inline & Full-Screen Diffs (`lib/ui/inline_diff_preview.dart`, `diff_viewer_page.dart`)**: LCS unified diff engine with CRLF sanitization, 24-line collapsible syntax-highlighted inline diff cards, and a full-screen directory-grouped Diff Viewer supporting Windows/POSIX path normalization, sequential multi-edit hunk merging, and large-file line caps.
- **A2 Restrained Collapse, ReDoS-Safe Search & Mode Switcher (`lib/ui/conversation_pane.dart`, `conversation_search.dart`)**: Streaming reasoning renders in a fixed 2-line `ShimmerText` and collapses to a 1-line summary when complete; regular tool calls default to compact 1-line rows while file-edit tools expand inline diffs; in-session search guards against catastrophic backtracking (`ReDoS`), respects `disableAnimations`, and pairs with anchored anti-jump auto-scroll and an interactive ACP mode picker.

### Batch 3 — Daily-Driver Mobile Reliability, Multimodal Attachments & Security
- **SWR Local Cache (`lib/state/local_cache.dart`, `file_kv_store.dart`)**: Atomic `.tmp` + rename persistence with startup `.tmp` sweep, traversal-proof key hashing, and per-host SWR snapshots so cold launches paint Task Home and recent conversations on Frame 1 (sanitizing transient `running`/`waiting_permission` states to `idle` until live E2EE `afterSeq: 0` sync authoritatively replaces the preview).
- **Per-Thread Drafts & Offline/Busy Send Queue (`lib/state/draft_store.dart`, `send_queue_store.dart`, `lib/ui/queue_strip.dart`)**: Keyed by `(hostKey, threadId)`, LRU-bounded draft persistence, explicit offline/busy queueing with Edit/Remove/Auto-Send controls, and strict pre-execution requeue semantics (`TURN_IN_PROGRESS` / pre-write `NOT_CONNECTED`) without ever silently duplicating an in-flight wire send.
- **Multimodal ACP Image Attachments & On-Device Screenshot Annotation (`@kiteon/protocol`, `@kiteon/daemon`, `kiteon_client`, `lib/ui/image_annotator_page.dart`)**: End-to-end encrypted image attachment support (`image/png`, `image/jpeg`, `image/webp` strictly validated by canonical base64 decoding and header magic bytes, capped at 4 images / 1.5 MiB each / 4.5 MiB total), forwarded as standard ACP `image` content blocks while storing only lightweight attachment metadata in the event journal, paired with a pure-Flutter aspect-preserving pen/arrow/rectangle screenshot annotator.
- **Settings, Optional PIN App Lock, Lifecycle & Local Notifications (`lib/ui/settings_page.dart`, `app_lock_gate.dart`, `lib/core/app_lock.dart`, `lib/state/lifecycle_manager.dart`, `lib/notify/notification_service.dart`)**: Persisted theme/language/highlight/queue/notification preferences, in-app Third-Party Licenses view, salted 10,000-round HMAC-SHA256 PIN lock stored in OS Keychain/Keystore with persisted 5-attempt 30-second cooldown and full root-`Navigator` route occlusion (`MaterialApp.builder`), 75-second background disconnect grace window preserving open thread state, and foreground-suppressed, host-scoped, deduplicated local notifications.

---

## 2. Adversarial Review Lessons (3 Independent `flash` Audits)

Running an independent `flash` adversarial review after every batch caught subtle, high-impact defects before they compounded:

1. **Navigator Route-Stack Occlusion (`P0`)**: Placing an app-lock gate on `MaterialApp.home` leaves pushed routes (`DiffViewerPage`, `SettingsPage`, `ImageAnnotatorPage`, modal sheets) exposed above the lock screen. Wrapping the entire `Navigator` via `MaterialApp.builder` with a local `Overlay` closes the bypass completely.
2. **Cold-Boot Fault Tolerance (`P0`)**: Uncaught `PlatformException`s from OS Keychain/Keystore reads during startup can stall boot indefinitely on a spinner. Wrapping every bootstrap store load independently and gating UI reveal on `appLock.isLoaded && controller.isInitialized` prevents both hangs and unlocked startup flashes.
3. **Sync Deduplication & Pre-Execution Queue Safety (`P1`)**: Applying a `SyncBatch` from both a stream listener and the awaiting `Future` causes the second application to overwrite live state changes triggered by auto-drain. Deduplicating batch application and checking both live timeline and thread summary status prevents silent prompt drops and status regressions.
4. **AST vs. Regex Parsing (`P1`)**: Extracting Markdown code fence languages via AST (`builders['pre']` inspecting child `<code class="language-*">`) eliminates regex fragility on duplicate code blocks, 4-backtick fences, tilde fences, and empty blocks.
5. **Server-Side Magic-Byte Verification (`P1`)**: Validating image attachments with canonical base64 decoding + binary magic-byte inspection on both mobile and daemon ensures malformed or spoofed MIME types never reach ACP subprocesses.
6. **Cross-Phase 4-Track Parallel Audit Hardening**: After Batch 3, a full Phase 1–2 four-track parallel `flash` audit confirmed **0 cryptographic P0 defects** and surfaced **2 build/CI P0 defects** (Android Gradle `coreLibraryDesugaring` for `flutter_local_notifications` v22 and root npm workspace build order `@kiteon/protocol` -> `@kiteon/daemon`) alongside platform security, lifecycle, ReDoS, and UI edge cases — all fixed and covered by behavioral regression tests:
   - **Android/iOS Platform Security**: Tightened Android `network_security_config.xml` (`base-config cleartextTrafficPermitted="false"`), removed insecure debug release-signing fallback, added Android `FLAG_SECURE` + iOS `SceneDelegate` privacy veil wired to `AppLockController`, set iOS `UNUserNotificationCenter.delegate` and `isExcludedFromBackup = true` on `kiteon_state`, and scanned full commit ranges in `pre-push` / `privacy-guard.py`.
   - **Daemon & Protocol**: Narrowed `%3A` decoding to leading drive colon only, enforced `Number.isFinite` on `ping.ts` and non-control `cwd` on `create_thread`, added per-IP pending handshake caps + `ws.terminate()` fallback + persistent HTTP/WS error listeners + 16 MiB backpressure margin, prevented `shutdown()` from leaking in-flight ACP spawns or marking active threads `"error"`, serialized per-thread config RPCs, and added `fsyncSync` + tail-offset indexing to `EventJournal`.
   - **Mobile Client & UI**: Re-applied authoritative `SyncBatch.thread` status/permissions after event replay, guarded against live events arriving on cached previews, made `AppLockController` fail-closed on unreadable previously-configured locks, blocked Android Back (`didPopRoute`) and hidden-tree focus (`ExcludeFocus`) while locked, closed fixed-quantifier ReDoS patterns (`(a|aa){30}!`), normalized `AnnotationStroke` points to `[0..1]`, fixed `ImageAnnotatorPage` `360dp @ 1.4x` toolbar overflow, and fixed pre-init `NotificationService.setEnabled(true)` permission prompting.

> **Deferred Scope Notes**: System speech input relies on native OS keyboard dictation (no extra microphone permission surface added in Phase 2); active Wi-Fi ↔ cellular network-change socket rebuild listeners are deferred to Phase 4 alongside LAN-vs-relay transport racing.

---

## 3. Dependency & License Audit Summary

- All direct TypeScript and Flutter/Dart dependencies are permissive open-source (**MIT / BSD-3-Clause / Apache-2.0**); zero **GPL / AGPL / LGPL** packages exist anywhere in the workspace.
- **Transparency Note**: `flutter_local_notifications` (BSD-3-Clause) declares a Linux-platform transitive dependency on `dbus` (`0.8.1`, **MPL-2.0**, weak file-level copyleft, unmodified dependency compatible with Apache-2.0). `dbus` is not compiled or linked into Android or iOS mobile builds, and all third-party licenses are surfaced inside the app via Settings -> Open-Source Licenses & Notices.

---

## 4. Verification Snapshot at Phase 2 Exit

- TypeScript `@kiteon/protocol` + `@kiteon/daemon`: build + all unit/integration tests passing (including multimodal ACP image E2E and magic-byte/filename security guards).
- Pure-Dart `apps/mobile/packages/kiteon_client`: `dart analyze --fatal-infos` (0 issues) + 10/10 tests passing (including live cross-language Dart <-> Node daemon E2EE + multimodal image attachment E2E).
- Flutter `apps/mobile`: `flutter analyze --fatal-infos` (0 issues) + all unit & widget tests passing across narrow (`360dp` at `1.4x` text scale), standard portrait, and wide (`>= 600dp`) dual-pane layouts in both English and Simplified Chinese.
- Privacy guard: `python tools/privacy-guard.py --full` passing cleanly.

---

## 5. Phase 3 Handoff

With the mobile client feature-complete for daily-driver ACP usage, Phase 3 can now focus cleanly on:
1. **`packages/adapter-sdk`**: Reusable stdio ACP server SDK (JSON-RPC framing, Windows path normalization, lifecycle supervision).
2. **`packages/adapters/zcode-acp`**: Standalone, pluggable stdio ACP server bridging local `zcode app-server` (usable in Kiteon or any standard ACP client).
3. **Multi-Engine Handoff & Context Carryover**: Seamless engine switching inside a single Kiteon Thread (`EngineSegments`) with user-controlled context summarization.
4. **`apps/desktop` & Optional Blind Relay (`packages/relay`)**: Desktop workbench and zero-knowledge E2EE blind relay for off-LAN mobile connectivity.
