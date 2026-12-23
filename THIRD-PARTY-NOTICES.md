# Third-Party Open-Source Notices

Kiteon is licensed under the [Apache License, Version 2.0](LICENSE).
This file lists the audited third-party open-source components used across Kiteon's Node.js workspaces, Dart/Flutter mobile client, and Android native layer, together with required upstream notices.

Every dependency is continuously audited by [`tools/license-audit.py`](tools/license-audit.py) as part of [`tools/quality_gate.sh`](tools/quality_gate.sh). **Zero copyleft-propagating GPL, AGPL, or LGPL dependencies** are included in Kiteon (see the two explicitly audited, non-propagating exceptions in Section 4).

---

## 1. Node.js Workspaces (`package-lock.json`)

### Production Dependencies

| Package | Version | License | Used By |
| :--- | :--- | :--- | :--- |
| `@getpaseo/client` | `0.18.1` | Apache-2.0 | `@kiteon/bridge-paseo` (optional `--backend paseo`) |
| `@getpaseo/protocol` | `0.18.1` | Apache-2.0 | Transitive via `@getpaseo/client` |
| `@getpaseo/relay` | `0.18.1` | Apache-2.0 | Transitive via `@getpaseo/client` |
| `@noble/ciphers` | `2.4.0` | MIT | Transitive via `@getpaseo/relay` |
| `@noble/curves` | `2.4.0` | MIT | Transitive via `@getpaseo/relay` |
| `@noble/hashes` | `2.4.0` | MIT | Transitive via `@getpaseo/relay` |
| `base64-js` | `1.5.1` | MIT | Transitive via `@getpaseo/relay` |
| `semver` | `7.8.6` | ISC | Transitive via `@getpaseo/client` |
| `tweetnacl` | `1.0.3` | Unlicense | `@kiteon/bridge-orca`; transitive via `@getpaseo/relay` |
| `uqr` | `0.1.3` | MIT | `@kiteon/daemon` (terminal pairing QR rendering) |
| `ws` | `8.23.0` | MIT | `@kiteon/daemon`, `@kiteon/relay`, `@kiteon/bridge-paseo`, `@kiteon/bridge-orca` |
| `zod` | `4.6.7` | MIT | Transitive via `@getpaseo/protocol` |

*(Note: `@kiteon/protocol`, `@kiteon/adapter-sdk`, `@kiteon/adapter-zcode`, `@kiteon/bridge-opencode`, and `@kiteon/bridge-qwen` have zero third-party runtime dependencies.)*

### Development & Build Dependencies

| Package | Version | License | Purpose |
| :--- | :--- | :--- | :--- |
| `typescript` | `5.9.3` | Apache-2.0 | TypeScript compiler & typechecking |
| `@types/node` | `22.20.7` | MIT | Node.js type definitions |
| `@types/ws` | `8.18.2` | MIT | `ws` type definitions |
| `undici-types` | `6.21.0` | MIT | Transitive via `@types/node` |

---

## 2. Dart & Flutter Packages (`apps/mobile` & `kiteon_client`)

Full license texts for every bundled Dart and Flutter package are also embedded directly inside Kiteon Mobile under **Settings → Open-Source Licenses & Notices** (powered by Flutter's `LicenseRegistry`).

### Direct Runtime Dependencies

| Package | Version | License | Used By |
| :--- | :--- | :--- | :--- |
| `flutter` / `flutter_localizations` | SDK | BSD-3-Clause | `kiteon_mobile` |
| `cryptography` | `2.9.0` | Apache-2.0 | `kiteon_client` (Ed25519, X25519, HKDF-SHA256, AES-256-GCM) |
| `cryptography_flutter` | `2.3.4` | Apache-2.0 | `kiteon_mobile` (native platform crypto acceleration) |
| `crypto` | `3.0.8` | BSD-3-Clause | `kiteon_mobile` |
| `flutter_local_notifications` | `22.3.3` | BSD-3-Clause | `kiteon_mobile` (local approval & turn-complete alerts) |
| `flutter_markdown_plus` | `1.0.12` | BSD-3-Clause | `kiteon_mobile` (Markdown rendering) |
| `flutter_secure_storage` | `10.3.4` | BSD-3-Clause | `kiteon_mobile` (OS Keystore / Keychain secret storage) |
| `flutter_svg` | `2.5.1` | MIT | `kiteon_mobile` (vector logos & icons) |
| `highlight` | `0.7.0` | MIT | `kiteon_mobile` (code syntax highlighting) |
| `image_picker` | `1.2.4` | BSD-3-Clause / Apache-2.0 | `kiteon_mobile` (local image attachments) |
| `markdown` | `7.3.1` | BSD-3-Clause | `kiteon_mobile` (Markdown AST parsing) |
| `meta` | `1.19.0` | BSD-3-Clause | `kiteon_client` |
| `path_provider` | `2.1.6` | BSD-3-Clause | `kiteon_mobile` (local cache & draft storage directories) |
| `web_socket_channel` | `3.0.3` | BSD-3-Clause | `kiteon_client` (WebSocket transport) |

### Direct Development & Test Dependencies

| Package | Version | License | Used By |
| :--- | :--- | :--- | :--- |
| `flutter_lints` | `6.0.0` | BSD-3-Clause | `kiteon_mobile` |
| `flutter_test` | SDK | BSD-3-Clause | `kiteon_mobile` |
| `lints` | `5.1.1` | BSD-3-Clause | `kiteon_client` |
| `test` | `1.33.0` | BSD-3-Clause | `kiteon_client` |

All remaining transitive Dart/Flutter packages resolved in `pubspec.lock` are licensed under **BSD-3-Clause**, **BSD-2-Clause**, **Apache-2.0**, or **MIT** (with the single Linux-only exception documented in Section 4).

---

## 3. Android Native Dependencies (`apps/mobile/android/app/build.gradle.kts`)

| Artifact | Version | License | Purpose |
| :--- | :--- | :--- | :--- |
| `androidx.camera:camera-core` | `1.4.2` | Apache-2.0 | On-device QR scanner camera pipeline |
| `androidx.camera:camera-camera2` | `1.4.2` | Apache-2.0 | Camera2 backend for CameraX |
| `androidx.camera:camera-lifecycle` | `1.4.2` | Apache-2.0 | Lifecycle-aware camera binding |
| `androidx.camera:camera-view` | `1.4.2` | Apache-2.0 | Camera preview view |
| `com.google.zxing:core` | `3.5.3` | Apache-2.0 | Pure Apache-2.0 QR code decoding (zero telemetry) |
| `com.google.crypto.tink:tink-android` | Transitive (`flutter_secure_storage`) | Apache-2.0 | Android Keystore-backed encryption |
| `com.google.code.gson:gson` | Transitive (`flutter_local_notifications`) | Apache-2.0 | Local notification payload serialization |

### Upstream Attribution Notices

- **AndroidX CameraX**: Copyright The Android Open Source Project. Licensed under the Apache License, Version 2.0.
- **ZXing ("Zebra Crossing") Core**: Copyright 2007–2024 ZXing authors. Licensed under the Apache License, Version 2.0.
- **Google Tink Android**: Copyright Google LLC. Licensed under the Apache License, Version 2.0.
- **Gson**: Copyright Google Inc. Licensed under the Apache License, Version 2.0.

---

## 4. Audited Non-Default Exceptions (Pinned in `tools/license-audit.py`)

Only two explicitly reviewed, non-propagating exceptions are permitted:

1. **`com.android.tools:desugar_jdk_libs` (`2.1.4`) — `GPL-2.0-only WITH Classpath-exception-2.0`**
   - Standard Android Gradle Plugin core library desugaring runtime providing `java.time` / Java 8+ APIs on older Android API levels. The Classpath Exception explicitly permits linking with Apache-2.0 applications without copyleft propagation.
2. **`dbus` (`0.8.1`, Dart) — `MPL-2.0`**
   - Weak file-level copyleft (Apache-2.0 compatible) pulled in transitively solely by `flutter_local_notifications_linux` for Linux desktop notification support. It is never compiled or linked into Android or iOS mobile builds, and Kiteon does not modify any `dbus` source files.

---

## 5. Regenerating or Verifying This Inventory

Run the automated license audit at any time:

```bash
python tools/license-audit.py --verbose
```
