# Kiteon Mobile (`apps/mobile`)

Native Flutter client for **Kiteon** — an open-source (Apache-2.0), local-first, zero-telemetry cross-device AI coding agent controller built on the open **ACP (Agent Client Protocol)** standard.

## Structure

- `packages/kiteon_client/` — Pure-Dart, UI-agnostic `kiteon-e2ee-v1` E2EE protocol client, handshake, WebSocket transport, and monotonic `seq` timeline reducer (reusable across any Dart/Flutter project).
- `lib/core/` — Light-first monochrome theme (`theme.dart`), responsive `600dp` breakpoint (`breakpoints.dart`), and English / Simplified Chinese localization (`l10n.dart`).
- `lib/state/` — Secure host/identity storage (`host_store.dart`, OS cloud backup disabled, never persists one-time pairing tokens) and session controller (`session_controller.dart`).
- `lib/ui/` — Minimal LAN E2EE mobile shell (`kiteon_app.dart`) supporting both narrow single-pane (`< 600dp`) and wide dual-pane (`>= 600dp`) layouts.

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
