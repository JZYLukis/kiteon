# `@kiteon/relay` — Zero-Knowledge Blind E2EE Relay

Stateless WebSocket relay for Kiteon remote access over cellular or external Wi-Fi.

## Security Model

- **Zero knowledge**: All application frames use `kiteon-e2ee-v1` (pinned Ed25519 identity + ephemeral X25519 + AES-256-GCM) end-to-end between the host daemon and client device. The relay forwards client payloads strictly as opaque strings without parsing or persisting traffic.
- **Stateless daemon slot auth**: Daemon uplinks connect to `/d/<channelId>` where `channelId = base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))` and prove ownership via a fresh Ed25519 challenge-response signature.
- **Optional owner access token**: Set `RELAY_ACCESS_TOKEN` to restrict which daemons may attach to your relay. The token is transmitted inside the post-upgrade `relay_auth` frame (never in URL query strings) and verified in constant time.
- **Transparent client sockets**: Clients connect to `/c/<channelId>` speaking unmodified `kiteon-e2ee-v1`. If the daemon is offline, the relay returns a standard `DAEMON_OFFLINE` `handshake_error` frame and closes with code `1013`.

## Self-Hosting Options

### 1. Cloudflare Workers (Durable Objects)

```bash
cd packages/relay
npx wrangler secret put RELAY_ACCESS_TOKEN   # optional, recommended
npx wrangler deploy
```

Then start your local daemon with `--relay wss://<your-worker-subdomain>.workers.dev` and `KITEON_RELAY_TOKEN=<your-token>`.

### 2. Docker / VPS (behind TLS reverse proxy)

```bash
cd packages/relay
RELAY_ACCESS_TOKEN="replace-with-strong-random-secret" docker compose up -d --build
```

Terminate TLS (`wss://`) in front of port `8787` using Caddy, Nginx, or Cloudflare Tunnel.

## Endpoints

| Path | Protocol | Purpose |
| --- | --- | --- |
| `GET /health` | HTTP | Health probe (`{"ok":true,"service":"kiteon-relay","v":1}`) |
| `WS /d/<channelId>` | WebSocket | Authenticated daemon uplink (multiplexed opaque frames) |
| `WS /c/<channelId>` | WebSocket | Transparent `kiteon-e2ee-v1` client endpoint |
