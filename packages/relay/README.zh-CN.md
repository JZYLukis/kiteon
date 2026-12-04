# `@kiteon/relay` — 自部署零知识 E2EE 盲中继指南

[English](README.md) | 简体中文

采用**无状态鉴权与零持久化存储**设计的 WebSocket 盲中继服务，用于让 **Kiteon Mobile** 在 4G/5G 蜂窝网络或外部 Wi-Fi 下无缝连接家中/办公室的 **Kiteon Daemon** —— **零开发者公共服务器**、**零明文泄露**。

完整协议与密码学设计请参阅 [ADR 0003](../../docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)。

---

## 1. 安全与路由模型

- **零知识与零持久化存储**：所有业务帧均在 Daemon 与移动端之间端到端加密（`kiteon-e2ee-v1`：固定 Ed25519 身份公钥 + 临时 X25519 + HKDF-SHA256 + AES-256-GCM）。无论 Node 服务端还是 Cloudflare Workers，都不会将消息、会话日志或通道凭据写入磁盘或数据库。
- **无状态 Ed25519 通道鉴权**：Daemon 连接 `/d/<channelId>`（其中 `channelId = base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))`），并通过服务端随机下发的挑战签名证明自己持有对应的 Ed25519 私钥。
- **单实例内存路由（Node）与有状态 Durable Object 房间路由（Cloudflare Workers）**：
  - **Node / Docker（`KiteonRelayServer`）**：在单实例进程内存中维护活跃通道与客户端映射（不支持无粘性路由的多实例水平扩展，因为同一 `channelId` 的 `/d/` 与 `/c/` 必须落到同一实例）。
  - **Cloudflare Workers（`KiteonRelayRoom`）**：按 `channelId` 确定性路由（`idFromName(channelId)`）到各自的有状态 Durable Object 房间实例，在房间内存中协调该通道的在线 Socket。（`wrangler.toml` 中的 `new_sqlite_classes` 仅为兼容 Cloudflare 免费/付费版 Durable Object 存储层声明，实际不会写入任何 SQLite 数据。）
- **可选拥有者访问令牌（`RELAY_ACCESS_TOKEN`）**：强烈建议在公网实例上配置，确保只有你自己的 Daemon 可以接入。令牌在 WebSocket 握手升级后的 `relay_auth` 帧内传递（绝不出现在 URL Query 中），并采用恒定时间比对（同时支持升级请求头 `x-kiteon-relay-token` 预检）。
- **透明客户端入口**：移动端直连 `/c/<channelId>`，协议与局域网直连完全一致。当本机 Daemon 离线时，中继返回标准 `DAEMON_OFFLINE` 错误帧并以状态码 `1013` 关闭连接。
- **局域网优先竞速（Happy-Eyeballs）**：回到家连上 Wi-Fi 时，Kiteon Mobile 会优先给局域网 `150 ms` 抢跑窗口，局域网可用时完全跳过中继；在外部网络或蜂窝网络下自动切至盲中继。

---

## 2. 方案一：Cloudflare Workers（Durable Objects）

同时兼容 **Cloudflare Workers 免费版与付费版**（`wrangler.toml` 已使用 `new_sqlite_classes` SQLite 持久化对象迁移）。

```bash
cd packages/relay

# 1. 登录你的个人 Cloudflare 账号
npx wrangler login

# 2. 设置强随机访问令牌（推荐）
npx wrangler secret put RELAY_ACCESS_TOKEN

# 3. 部署 Worker 与 KiteonRelayRoom Durable Object
npx wrangler deploy
```

验证健康检查接口：

```bash
curl https://<your-worker>.workers.dev/health
# -> {"ok":true,"service":"kiteon-relay","v":1}
```

启动本机 Kiteon Daemon 并开启中继上行：

```bash
# Linux / macOS
KITEON_RELAY_TOKEN="<your-token>" node packages/daemon/dist/src/cli.js \
  --relay wss://<your-worker>.workers.dev

# Windows PowerShell
$env:KITEON_RELAY_TOKEN = "<your-token>"
node packages/daemon/dist/src/cli.js --relay wss://<your-worker>.workers.dev
```

终端打印的配对二维码与 URI 会自动携带 `&relay=wss://<your-worker>.workers.dev/c/<channelId>`。

---

## 3. 方案二：自建 Docker / VPS（配合 TLS 反向代理）

```bash
cd packages/relay

# 以非 root node:22-alpine 容器启动中继，默认监听 8787 端口
RELAY_ACCESS_TOKEN="replace-with-strong-random-secret" docker compose up -d --build
```

### 配置 TLS（`wss://`）

`kiteon-relay` 本身**不直接终结 TLS**：

- **Cloudflare Workers**：由 Cloudflare 边缘节点完成 `wss://` TLS 终结后再进入 Worker。
- **Node / Docker**：`KiteonRelayServer` 仅监听明文 HTTP/WebSocket（`http://` / `ws://`），需在 `127.0.0.1:8787` 前挂载你的 TLS 反向代理（Caddy、Nginx 或 Cloudflare Tunnel）：

#### Caddy 示例

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

#### Nginx 子路径示例（配合 `RELAY_BASE_PATH=/kiteon-relay`）

在 Docker Compose 中设置 `RELAY_BASE_PATH="/kiteon-relay"`，随后配置代理：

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

启动 Daemon 时传入 `--relay wss://relay.example.com/kiteon-relay` 即可。

*（如果你的 VPS 没有公网入站端口，也可以通过 Cloudflare Tunnel 将 `http://127.0.0.1:8787` 暴露为 `wss://` 域名。）*

---

## 4. 环境变量说明（Node / Docker 模式）

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `HOST` | `0.0.0.0`（CLI 与 Docker 模式；`KiteonRelayServer` API 默认 `127.0.0.1`） | 监听网卡地址 |
| `PORT` | `8787` | 监听端口 |
| `RELAY_BASE_PATH` | `""` | 可选子路径前缀（如 `/kiteon-relay`） |
| `RELAY_ACCESS_TOKEN` | `""` | 拥有者访问令牌（绑定非回环地址时默认必填；支持升级阶段 `x-kiteon-relay-token` 预检与恒定时间校验） |
| `RELAY_ALLOW_PUBLIC_OPEN` | `""` | 设为 `1` 以显式允许在未配置 `RELAY_ACCESS_TOKEN` 时绑定非回环地址 |
| `RELAY_MAX_CHANNELS` | `64` | 最大并发活跃 Daemon 通道数 |
| `RELAY_MAX_CLIENTS_PER_CHANNEL` | `16` | 单通道最大并发移动端连接数 |
| `RELAY_MAX_PAYLOAD_BYTES` | `12582912` | 单条客户端密文负载上限（字节，默认 12 MiB） |
| `RELAY_TRUST_PROXY` | `""` | 设为 `1` 时信任反向代理传入的 `X-Forwarded-For` 用于单 IP 配额统计 |
| `RELAY_ALLOWED_CHANNELS` | `""` | *（Cloudflare Workers）* 可选逗号分隔的 43 字符通道白名单，在实例化 Durable Object 前校验 |

---

## 5. 平台差异说明（Node / Docker 与 Cloudflare Workers）

| 能力维度 | Node / Docker（`KiteonRelayServer`） | Cloudflare Workers（`KiteonRelayRoom`） |
| :--- | :--- | :--- |
| **路由范围** | 单实例进程内 `channels` 内存映射 | 按 `channelId` 路由到独立的 Durable Object 房间（`idFromName`） |
| **通道准入控制** | 强制全局 `RELAY_MAX_CHANNELS`（默认 `64`）及单 IP / 全局并发与速率配额 | 无跨房间 `maxChannels` 或跨房间单 IP 计数；通过 `RELAY_ALLOWED_CHANNELS` 白名单在创建 Durable Object 前拦截 |
| **Daemon 鉴权并发** | 使用 `node:crypto` 在单次消息处理中同步校验 Ed25519 签名 | 使用异步 WebCrypto 校验并通过 `authInFlight` 状态位保护（鉴权未完成前管线化额外帧将被 `1008` 拒绝） |
| **发送背压（Backpressure）** | 显式检查 `bufferedAmount > maxBufferedBytes`（默认 `16 MiB`），超限时以 `1013` 断开阻塞端 | Workers `WebSocket` API 不提供 `bufferedAmount`，依赖运行时 `send()` 异常与断连回调清理 |
| **`GET /health` 返回** | 返回容量指标与 `degraded` 状态（`channels`、`pendingDaemonAuth`、`totalClients` 等） | 仅返回 `{"ok":true,"service":"kiteon-relay","v":1}`（不汇总跨房间计数） |
| **TLS 终结** | 由用户自备反向代理（Caddy / Nginx / Cloudflare Tunnel）负责 | 由 Cloudflare 边缘节点负责 |

---

## 6. 接口清单与常见问题排查

| 路径 | 协议 | 用途 |
| :--- | :--- | :--- |
| `GET /health` | HTTP | 健康与容量就绪探针（`{"ok":true,"service":"kiteon-relay","v":1,...}`） |
| `WS /d/<channelId>` | WebSocket | 已鉴权 Daemon 上行通道（多路复用不透明密文帧） |
| `WS /c/<channelId>` | WebSocket | 透明 `kiteon-e2ee-v1` 客户端入口 |

### 常见问题

- **`Blind Relay auth failed`**：确认 Daemon 的 `KITEON_RELAY_TOKEN`（或 `--relay-token`）与中继服务端的 `RELAY_ACCESS_TOKEN` 完全一致且无多余空格。
- **移动端提示 `DAEMON_OFFLINE`（主机离线）**：中继可达，但本机 Daemon 未连接 `/d/<channelId>`。请确认 Daemon 正在运行并输出 `[kiteon-daemon] Blind Relay connected`。
- **为已配对主机补充中继地址**：在 Kiteon Mobile 的**主机列表 → 编辑**中填入 Daemon 打印的 `Relay URL`（`wss://.../c/<channelId>`）；编辑中继地址不会改变已固定的 Ed25519 主机身份公钥。
