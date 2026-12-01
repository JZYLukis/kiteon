# `@kiteon/bridge-paseo`

Optional, zero-core-coupling **Paseo bridge backend** implementing `KiteonSessionBackend` via Paseo's official Apache-2.0 SDK (`@getpaseo/client`).

Enables **Kiteon Mobile** to connect over `kiteon-e2ee-v1` (LAN direct or self-hosted blind relay) to a local **Paseo Desktop** daemon — including live `Project → Workspace → Tab` hierarchy, workspace CRUD, shared permission arbitration, and provider usage snapshots — without altering any Kiteon core packages.

See [ADR 0005](../../../docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md) and [ADR 0006](../../../docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md) for full architecture details.

## Usage

```bash
# Build workspace packages from repo root
npm run build

# Start Kiteon Daemon backed by local Paseo (defaults to loopback ws://127.0.0.1:6767/ws)
node packages/daemon/dist/src/cli.js --backend paseo

# Optional: custom Paseo URL, password, and Blind Relay remote access
PASEO_PASSWORD="<optional-password>" \
KITEON_RELAY_TOKEN="<optional-relay-token>" \
node packages/daemon/dist/src/cli.js \
  --backend paseo \
  --paseo-url ws://127.0.0.1:6767/ws \
  --relay wss://<your-relay>
```

## Security & Semantic Notes

- **Loopback enforcement**: Plaintext `ws://` targets are restricted to loopback addresses by default (`127.0.0.1`, `::1`, `localhost`). Remote connections require `wss://` (or explicit `--allow-insecure-remote-paseo`).
- **Identity continuity**: Switching between `--backend acp` and `--backend paseo` against the same `--data-dir` preserves the daemon's Ed25519 identity, paired mobile clients, and relay `channelId`.
- **Reversible deletes**: Deleting a thread or archiving a workspace from Kiteon Mobile maps to Paseo's soft-delete `archiveAgent` / `archiveWorkspace` so local directories remain untouched.
- **Cross-engine switching**: Same-engine model switching works in place; switching across different providers returns `UNSUPPORTED_IN_BRIDGE` (Paseo binds one agent to one provider).
