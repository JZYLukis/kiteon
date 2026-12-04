# `@kiteon/relay` — Self-Hosted Zero-Knowledge Blind E2EE Relay

English | [简体中文](README.zh-CN.md)

E2EE WebSocket relay with **stateless auth and zero persistent storage** for connecting **Kiteon Mobile** to your home/office **Kiteon Daemon** over cellular (4G/5G) or external Wi-Fi — with **zero developer-operated servers** and **zero plaintext exposure**.

For full protocol & cryptographic details, see [ADR 0003](../../docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md).

---

## 1. Security & Routing Model

- **Zero knowledge & zero persistent storage**: All application frames remain end-to-end encrypted with `kiteon-e2ee-v1` (pinned Ed25519 identity + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM) between your daemon and your mobile device. Neither the Node server nor the Cloudflare Worker persists messages, session logs, or channel credentials to disk or database.
- **Stateless Ed25519 slot authentication**: Your daemon connects to `/d/<channelId>` where `channelId = base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))` and proves ownership of `daemonIdentityPub` via a fresh server-issued challenge signature.
- **In-memory routing (Node) vs. stateful room routing (Cloudflare Workers)**:
  - **Node / Docker (`KiteonRelayServer`)**: Holds active channel and client maps in process memory on a single instance (horizontal multi-instance clustering without sticky per-channel routing is not supported because `/d/<channelId>` and `/c/<channelId>` must meet in the same process).
  - **Cloudflare Workers (`KiteonRelayRoom`)**: Deterministically routes `/d/<channelId>` and `/c/<channelId>` to a stateful per-channel Durable Object room (`idFromName(channelId)`) that coordinates that channel's live WebSockets in memory. (`wrangler.toml` uses `new_sqlite_classes` only for Free/Paid tier Durable Object compatibility; no SQLite rows are written.)
- **Optional owner access token (`RELAY_ACCESS_TOKEN`)**: Strongly recommended on public endpoints so only your own daemon(s) can claim channels. The token is transmitted inside the post-upgrade `relay_auth` frame (never in URL query strings) and verified in constant time (or pre-checked via `x-kiteon-relay-token` on upgrade).
- **Transparent client sockets**: Mobile clients connect to `/c/<channelId>` speaking unmodified `kiteon-e2ee-v1`. If the daemon is offline, the relay returns a standard `DAEMON_OFFLINE` `handshake_error` frame and closes with WebSocket code `1013`.
- **Happy-Eyeballs LAN racing**: When you return home on Wi-Fi, Kiteon Mobile gives LAN a `150 ms` head start before racing the relay — fast LAN skips the relay completely while cellular automatically fails over to the relay.

---

## 2. Option A — Cloudflare Workers (Durable Objects)

Works on both **Cloudflare Workers Free** and **Paid** tiers (`wrangler.toml` uses SQLite-backed Durable Object migrations via `new_sqlite_classes`).

```bash
cd packages/relay

# 1. Authenticate Wrangler with your personal Cloudflare account
npx wrangler login

# 2. Set a strong random access token (recommended)
npx wrangler secret put RELAY_ACCESS_TOKEN

# 3. Deploy the Worker + KiteonRelayRoom Durable Object
npx wrangler deploy
```

Verify deployment:

```bash
curl https://<your-worker>.workers.dev/health
# -> {"ok":true,"service":"kiteon-relay","v":1}
```

Start your local Kiteon Daemon with the relay uplink enabled:

```bash
# Linux / macOS
KITEON_RELAY_TOKEN="<your-token>" node packages/daemon/dist/src/cli.js \
  --relay wss://<your-worker>.workers.dev

# Windows PowerShell
$env:KITEON_RELAY_TOKEN = "<your-token>"
node packages/daemon/dist/src/cli.js --relay wss://<your-worker>.workers.dev
```

The printed pairing QR code and URI automatically embed `&relay=wss://<your-worker>.workers.dev/c/<channelId>`.

---

## 3. Option B — Self-Hosted Docker / VPS (Behind TLS Reverse Proxy)

```bash
cd packages/relay

# Start the non-root node:22-alpine container on port 8787
RELAY_ACCESS_TOKEN="replace-with-strong-random-secret" docker compose up -d --build
```

### TLS Termination (`wss://` Required for Remote Mobile Connections)

`kiteon-relay` does **not** terminate TLS itself:

- **Cloudflare Workers**: TLS (`wss://`) is terminated at the Cloudflare edge before reaching your Worker.
- **Node / Docker**: `KiteonRelayServer` serves plain HTTP/WebSocket (`http://` / `ws://`) and relies on your TLS-terminating reverse proxy (such as Caddy, Nginx, or Cloudflare Tunnel) in front of `127.0.0.1:8787`.

#### Caddy Example

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

#### Nginx Example (Sub-path Deployment with `RELAY_BASE_PATH=/kiteon-relay`)

Set `RELAY_BASE_PATH="/kiteon-relay"` in Docker Compose, then proxy:

```nginx
location /kiteon-relay/ {
    proxy_pass http://127.0.0.1:8787/kiteon-relay/;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 3600s;
}
```

Then pass `--relay wss://relay.example.com/kiteon-relay` to `kiteon-daemon`.

*(You can also expose `http://127.0.0.1:8787` via Cloudflare Tunnel if your VPS has no public ingress port.)*

---

## 4. Configuration Reference (Node / Docker Server)

| Variable | Default | Description |
| :--- | :--- | :--- |
| `HOST` | `0.0.0.0` (CLI & Docker; `127.0.0.1` in `KiteonRelayServer` API) | Bind interface |
| `PORT` | `8787` | Listening TCP port |
| `RELAY_BASE_PATH` | `""` | Optional URL prefix (e.g., `/kiteon-relay`) |
| `RELAY_ACCESS_TOKEN` | `""` | Shared owner secret required when binding non-loopback hosts (checked in constant time; optional `x-kiteon-relay-token` upgrade pre-check supported) |
| `RELAY_ALLOW_PUBLIC_OPEN` | `""` | Set to `1` to explicitly allow binding non-loopback without `RELAY_ACCESS_TOKEN` |
| `RELAY_MAX_CHANNELS` | `64` | Maximum concurrent active daemon channels |
| `RELAY_MAX_CLIENTS_PER_CHANNEL` | `16` | Maximum concurrent mobile clients per daemon channel |
| `RELAY_MAX_PAYLOAD_BYTES` | `12582912` | Maximum forwarded client payload size in bytes (12 MiB default) |
| `RELAY_TRUST_PROXY` | `""` | Set to `1` to trust `X-Forwarded-For` for per-IP quotas behind a reverse proxy |
| `RELAY_ALLOWED_CHANNELS` | `""` | *(Cloudflare Workers)* Optional comma-separated allowlist of 43-char channel IDs checked before Durable Object creation |

---

## 5. Platform Differences (Node / Docker vs. Cloudflare Workers)

| Capability | Node / Docker (`KiteonRelayServer`) | Cloudflare Workers (`KiteonRelayRoom`) |
| :--- | :--- | :--- |
| **Routing scope** | Single-instance in-memory `channels` map | Per-`channelId` Durable Object room (`idFromName`) |
| **Channel admission** | Enforces global `RELAY_MAX_CHANNELS` (`64`) + per-IP & global pending/client caps | No cross-room `maxChannels` or per-IP counters; use `RELAY_ALLOWED_CHANNELS` allowlist before `idFromName()` |
| **Daemon auth concurrency** | Synchronous `node:crypto` Ed25519 verification per frame | Asynchronous WebCrypto Ed25519 verification guarded by `authInFlight` (pipelined extra frames are rejected with `1008`) |
| **Send backpressure** | Explicit `bufferedAmount > maxBufferedBytes` (`16 MiB` default) check closes slow/stalled sockets with `1013` | `WebSocket.bufferedAmount` is unavailable in Workers; relies on runtime `send()` error & disconnect handling |
| **`GET /health` payload** | `{"ok":true,"service":"kiteon-relay","v":1,"channels":...,"maxChannels":...,"pendingDaemonAuth":...,"maxPendingDaemonAuth":...,"totalClients":...,"maxTotalClients":...,"degraded":...}` | `{"ok":true,"service":"kiteon-relay","v":1}` (no global cross-room counts) |
| **TLS termination** | User's reverse proxy (Caddy / Nginx / Cloudflare Tunnel) | Cloudflare edge |

---

## 6. Endpoints & Troubleshooting

| Path | Protocol | Purpose |
| :--- | :--- | :--- |
| `GET /health` | HTTP | Health & capacity readiness probe (`{"ok":true,"service":"kiteon-relay","v":1,...}`) |
| `WS /d/<channelId>` | WebSocket | Authenticated daemon uplink (multiplexed opaque frames) |
| `WS /c/<channelId>` | WebSocket | Transparent `kiteon-e2ee-v1` client endpoint |

### Common Issues

- **`Blind Relay auth failed`**: Check that `KITEON_RELAY_TOKEN` (or `--relay-token`) matches `RELAY_ACCESS_TOKEN` on the relay server with no trailing whitespace.
- **`DAEMON_OFFLINE` on mobile**: The relay is reachable, but your local Kiteon Daemon is not currently attached to `/d/<channelId>`. Confirm the daemon process is running and logs `[kiteon-daemon] Blind Relay connected`.
- **Adding a relay to an already-paired mobile host**: Open **Hosts → Edit** in Kiteon Mobile and paste the `Relay URL` printed by the daemon (`wss://.../c/<channelId>`). Editing the relay URL never modifies the pinned Ed25519 daemon identity key.
