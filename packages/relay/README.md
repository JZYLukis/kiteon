# `@kiteon/relay` — Self-Hosted Zero-Knowledge Blind E2EE Relay

English | [简体中文](README.zh-CN.md)

Stateless WebSocket relay for connecting **Kiteon Mobile** to your home/office **Kiteon Daemon** over cellular (4G/5G) or external Wi-Fi — with **zero developer-operated servers** and **zero plaintext exposure**.

For full protocol & cryptographic details, see [ADR 0003](../../docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md).

---

## 1. Security Model

- **Zero knowledge**: All application frames remain end-to-end encrypted with `kiteon-e2ee-v1` (pinned Ed25519 identity + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM) between your daemon and your mobile device. The relay forwards opaque ciphertext strings without parsing, logging, or persisting traffic.
- **Stateless Ed25519 slot authentication**: Your daemon connects to `/d/<channelId>` where `channelId = base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))` and proves ownership of `daemonIdentityPub` via a fresh server-issued challenge signature.
- **Optional owner access token (`RELAY_ACCESS_TOKEN`)**: Strongly recommended on public endpoints so only your own daemon(s) can claim channels. The token is transmitted inside the post-upgrade `relay_auth` frame (never in URL query strings) and verified in constant time.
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

Place a TLS-terminating reverse proxy in front of `127.0.0.1:8787`:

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
| `RELAY_ACCESS_TOKEN` | `""` | Optional shared owner secret checked post-upgrade in constant time |
| `RELAY_MAX_CHANNELS` | `64` | Maximum concurrent active daemon channels |
| `RELAY_MAX_CLIENTS_PER_CHANNEL` | `16` | Maximum concurrent mobile clients per daemon channel |

---

## 5. Endpoints & Troubleshooting

| Path | Protocol | Purpose |
| :--- | :--- | :--- |
| `GET /health` | HTTP | Health probe (`{"ok":true,"service":"kiteon-relay","v":1}`) |
| `WS /d/<channelId>` | WebSocket | Authenticated daemon uplink (multiplexed opaque frames) |
| `WS /c/<channelId>` | WebSocket | Transparent `kiteon-e2ee-v1` client endpoint |

### Common Issues

- **`Blind Relay auth failed`**: Check that `KITEON_RELAY_TOKEN` (or `--relay-token`) matches `RELAY_ACCESS_TOKEN` on the relay server with no trailing whitespace.
- **`DAEMON_OFFLINE` on mobile**: The relay is reachable, but your local Kiteon Daemon is not currently attached to `/d/<channelId>`. Confirm the daemon process is running and logs `[kiteon-daemon] Blind Relay connected`.
- **Adding a relay to an already-paired mobile host**: Open **Hosts → Edit** in Kiteon Mobile and paste the `Relay URL` printed by the daemon (`wss://.../c/<channelId>`). Editing the relay URL never modifies the pinned Ed25519 daemon identity key.
