# `@kiteon/bridge-orca`

Optional, zero-core-coupling **Orca desktop bridge backend** implementing `KiteonSessionBackend` over Orca's official **E2EE v2 paired WebSocket** (`agentSession.*` structured RPC, zero PTY scraping, zero private file reads, zero port scans).

Enables **Kiteon Mobile** to connect over `kiteon-e2ee-v1` (direct Wi-Fi LAN or self-hosted blind relay) to a local **Orca** desktop host with live structured conversations, tool outputs, diffs, approvals, structured questions, dual-axis `plan` / `permission` controls, read-only workspace Git diffs, server-side pending queue, non-blocking async questions, **Wave 1 Work Items / `Needs you` decisions & read-only item attachment previews**, and **Wave 2 In-Chat Activity Cards (`"N updates"` grouping), list inline quick-reply chips, and unified Home `Needs you` attention strip** — without modifying any Kiteon core packages.

See [docs/backend-capability-matrix.md](../../../docs/backend-capability-matrix.md) for the honest capability breakdown (`contract_verified`) and [docs/adr/0008-single-daemon-multi-backend-aggregation.md](../../../docs/adr/0008-single-daemon-multi-backend-aggregation.md) for multi-connector hosting.

## Prerequisites

- Node.js **22+** (or the standalone Kiteon Desktop bundle)
- **Orca** desktop app installed and running locally
- Local Mobile Pairing enabled in Orca: **`Settings > Mobile`** (`local-only`)

## Quick Start: One-Click Local Orca Pairing (Recommended)

Kiteon never probes local ports or reads Orca's private credential files. For a local Orca Desktop instance on the same machine:

1. Start **Orca Desktop** locally (with `Settings > Mobile` `local-only` enabled).
2. Start Kiteon Daemon and open the Local Console URL printed at startup.
3. In the **Guided Setup Wizard** (select **Orca**) or under **Backend & Engines → Orca Desktop Bridge** (or the top Auto-Discovery row), click **One-Click Connect Local Orca**.
4. Kiteon invokes the official `orca pair --mobile --address 127.0.0.1 --environment local --json` CLI (`shell: false`, strict loopback check), registers an Ed25519 `device-key` credential (`0600` `orca-pairing.json`), enables `orca`, hot-reloads the daemon, and jumps straight to the **mobile QR code**.

## Fallback: Manual Two-Step Fingerprint Verification (Remote / LAN / No CLI)

When connecting to a remote or LAN Orca host, or if the `orca` CLI is not on `PATH`:

1. In Orca desktop, open **`Settings > Mobile`** (`local-only`) and copy the generated **`orca://pair?code=...`** pairing URI (or raw pairing code).
2. Open the Kiteon Local Console → **Backend & Engines** (`#backend`) → **Orca Desktop Bridge**, and expand **Advanced: Manual pairing code (for remote or LAN Orca)**.
3. Paste the `orca://pair` code into the pairing input. **Pasting never auto-connects.**
4. Click **Preview Pairing Code**, verify the displayed **endpoint**, **installation ID**, and **8-byte host key fingerprint**, then click **Confirm Trust & Connect**.

Once confirmed, Kiteon registers an Ed25519 `device-key` credential (discarding the one-time pairing `deviceToken`) and stores it locally with `0600` permissions in `orca-pairing.json` inside your daemon `--data-dir`.

## Usage Examples

```bash
# Build workspace packages from repo root
npm run build

# Single connector: Orca only
node packages/daemon/dist/src/cli.js --backend orca

# Multi-connector hub: ACP + Orca sharing one Ed25519 identity and QR code
node packages/daemon/dist/src/cli.js --backends acp,orca

# Optional: override Orca WebSocket endpoint and add Blind Relay remote access
KITEON_RELAY_TOKEN="<optional-relay-token>" \
node packages/daemon/dist/src/cli.js \
  --backend orca \
  --orca-url ws://127.0.0.1:6768 \
  --relay wss://<your-relay>
```

> **Note**: Pairing requires the Local Console. Passing `--backend orca --no-console` before pairing starts without an interactive pairing surface.

## Capabilities & Read-Only / Zero-PTY Red Lines

- **Structured RPC only (zero PTY)**: Talks exclusively to Orca's structured `agentSession.*`, `project.*`, `worktree.*`, `session.tabs.*`, `agentSessionAttachment.*` (`upload*`, `readTextChunk`, `read`), `bots.list`, `bots.items.owner.*` (`list`, `show`, `comment`, `opened`), `botsChanged` on `runtime.clientEvents.subscribe`, and read-only `git.*` / `files.readChunk` / `files.readPreview` endpoints over E2EE v2.
- **Strictly read-only workspace diffs & attachments**: Exposes `git.status`, `git.diff`, `git.show`, `files.readChunk`, and `files.readPreview` inspection only — zero `stage`, `commit`, `push`, `discard`, or file-write operations are ever exposed on mobile.
- **Reversible archive semantics**: Deleting a thread from Kiteon Mobile calls Orca's reversible `agentSession.close` (`deleteSemantics: "archive"`).
- **Loopback enforcement**: Plaintext `ws://` endpoints are restricted to loopback addresses (`127.0.0.1`, `::1`, `localhost`) unless you explicitly enable `--allow-insecure-remote-orca` (or check the confirmation box in the console). Orca's E2EE v2 encryption and pinned host public key remain enforced either way.
- **Cross-engine switching**: Not supported inside Orca structured sessions (`UNSUPPORTED_IN_BRIDGE`).

## Troubleshooting

- **Pairing code expired (10 minutes)**: Orca pairing codes are short-lived. Generate a fresh `orca://pair` code in Orca **`Settings > Mobile`** (`local-only`) and run **Preview Pairing Code** again.
- **Orca changed its local port**: You do **not** need to re-pair. Open **Backend & Engines → Orca Desktop Bridge**, enter the new endpoint (default `ws://127.0.0.1:6768`), and click **Update Endpoint**. Kiteon verifies the new endpoint against the pinned host key before saving and rolls back automatically if verification fails.
- **Brief disconnects / reconnect grace window**: Short interruptions are absorbed inside a **15-second reconnect grace window** (`ORCA_RECONNECTING` while re-syncing) without falsely dropping the session offline; longer outages honestly downgrade `liveDesktopContinuity` until Orca returns and resyncs via full `epoch` snapshot.
- **Host key fingerprint mismatch**: If you reinstalled or reset Orca, Kiteon refuses to silently trust a new host key. Review the mismatch warning in the console preview and re-confirm only if you expect a new host identity.
