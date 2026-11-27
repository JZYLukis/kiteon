# Kiteon Mobile (`apps/mobile`)

Native Flutter client for **Kiteon** — an open-source (Apache-2.0), local-first, zero-telemetry cross-device AI coding agent controller built on the open **ACP (Agent Client Protocol)** standard.

## Structure

- `packages/kiteon_client/` — Pure-Dart, UI-agnostic `kiteon-e2ee-v1` E2EE protocol client, handshake, WebSocket transport, and monotonic `seq` timeline reducer (reusable across any Dart/Flutter project).
- `lib/core/` — Dual light/dark `AppThemeSpec` design tokens (`theme.dart`), responsive `600dp` breakpoint (`breakpoints.dart`), and English / Simplified Chinese localization (`l10n.dart`).
- `lib/state/` — Secure host/identity storage (`host_store.dart`, OS cloud & D2D backup excluded, never persists one-time pairing tokens) and session controller (`session_controller.dart`).
- `lib/demo/` — Offline Demo Mode (`demo_client.dart`) for zero-network UI previews and deterministic behavioral/visual regression testing.
- `lib/ui/` — Task Home shell (`task_home_shell.dart` + pure view model `task_home_model.dart`), host switcher (`host_switcher_sheet.dart`), QR/URI pairing flow (`pairing_page.dart`, `qr_scan_page.dart`), modular conversation pane (`conversation_pane.dart`), state-only motion primitives (`motion.dart`), and unified status badges (`status_badge.dart`).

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
