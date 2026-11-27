# Kiteon Mobile (`apps/mobile`)

Native Flutter client for **Kiteon** — an open-source (Apache-2.0), local-first, zero-telemetry cross-device AI coding agent controller built on the open **ACP (Agent Client Protocol)** standard.

## Structure

- `packages/kiteon_client/` — Pure-Dart, UI-agnostic `kiteon-e2ee-v1` E2EE protocol client, handshake, WebSocket transport, multimodal image attachment types, and monotonic `seq` timeline reducer (reusable across any Dart/Flutter project).
- `lib/core/` — Dual light/dark `AppThemeSpec` design tokens (`theme.dart`), responsive `600dp` breakpoint (`breakpoints.dart`), bounded LRU syntax highlighting + LCS unified diff engine (`code_highlight.dart`), optional salted iterated HMAC-SHA256 PIN app lock (`app_lock.dart`), and English / Simplified Chinese localization (`l10n.dart`).
- `lib/state/` — Secure host/identity storage (`host_store.dart`, OS cloud & D2D backup excluded), atomic file-backed blob store (`file_kv_store.dart`), SWR local snapshot cache (`local_cache.dart`), per-thread draft store (`draft_store.dart`), offline/busy send queue (`send_queue_store.dart`), persisted UI preferences (`ui_prefs.dart`), mobile foreground/background lifecycle manager (`lifecycle_manager.dart`), and session controller (`session_controller.dart`).
- `lib/notify/` — Local background notification service (`notification_service.dart`) with foreground suppression, host-scoped tap routing, and cross-restart ID deduplication.
- `lib/demo/` — Offline Demo Mode (`demo_client.dart`) for zero-network UI previews and deterministic behavioral/visual regression testing.
- `lib/ui/` — Task Home shell (`task_home_shell.dart` + `task_home_model.dart`), host switcher (`host_switcher_sheet.dart`), QR/URI pairing flow (`pairing_page.dart`, `qr_scan_page.dart`), rich Markdown + AST syntax-highlighted code blocks (`markdown_view.dart`), inline & full-screen Diff viewers (`inline_diff_preview.dart`, `diff_viewer_page.dart`), ReDoS-safe search (`conversation_search.dart`), on-device screenshot annotator (`image_annotator_page.dart`), queued prompts strip (`queue_strip.dart`), Settings & Third-Party Licenses (`settings_page.dart`), root-level PIN lock gate (`app_lock_gate.dart`), modular conversation pane (`conversation_pane.dart`), motion primitives (`motion.dart`), and status badges (`status_badge.dart`).

## Verification

```bash
# Pure-Dart client static check + parity + cross-language Node daemon E2E tests
cd packages/kiteon_client
dart analyze --fatal-infos
dart test -r expanded

# Flutter app static check + unit/widget tests
cd ../..
flutter analyze --fatal-infos
flutter test -r expanded
```
