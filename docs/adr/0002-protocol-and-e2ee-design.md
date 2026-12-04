# ADR 0002 — Host Stack, Wire Protocol v1 & Application-Layer E2EE Design

- **Status**: Accepted (Hardened after Phase 1 Batch 1 Adversarial Review)
- **Date**: 2026-11-27
- **Deciders**: Maintainer (Phase 1 kickoff)

---

## Context

Phase 1 delivers the vertical slice connecting `Kiteon Daemon` (hosting standard stdio ACP servers such as `agy acp`) and `Kiteon Mobile` (native Flutter client) over a LAN WebSocket with mandatory application-layer End-to-End Encryption (E2EE) and lossless `seq`-ordered reconnect sync.

We need a stack and cryptographic wire protocol that:
1. Minimizes language proliferation across host daemon, reusable ACP adapters, protocol schemas, and the Cloudflare Workers / Docker blind relay (initially scoped around a minimal ~200-line core, later hardened to ~2,200 lines across both runtimes while remaining strictly zero-business-logic).
2. Uses zero proprietary or GPL/AGPL dependencies and avoids brittle native C++ bindings on Windows.
3. Guarantees mutual authentication (MITM & pairing-token-theft prevention on both untrusted LAN and untrusted blind relays), forward secrecy, replay/reorder protection, and byte-for-byte parity between TypeScript (Node 22+) and Dart (Flutter).

---

## Decision

### 1. Programming Language Stack
- **Host, protocol, adapters & relay (`packages/*`)**: **TypeScript on Node.js 22+ (ESM, npm workspaces)**.
  - Uses Node 22 built-in `node:crypto` (Ed25519, X25519, HKDF-SHA256, HMAC-SHA256, AES-256-GCM) and `node:test`.
  - Runtime dependencies are kept minimal and permissive (`packages/protocol`: **zero** runtime dependencies; `packages/daemon`: `ws` [MIT] + `uqr` [MIT] for terminal pairing QR; `packages/relay` Node entrypoint: `ws` [MIT] only; Cloudflare Workers relay entrypoint: **zero** runtime dependencies).
- **Mobile client (`apps/mobile` & `apps/mobile/packages/kiteon_client`)**: **Dart / Flutter**, using `cryptography` (Apache-2.0) for byte-identical cryptographic parity.
- **Repository governance tooling (`tools/`)**: **Python 3**.

### 2. Application-Layer E2EE Handshake & Framing (`kiteon-e2ee-v1`)

Every client-to-daemon connection performs an authenticated ephemeral key exchange before any application frame is accepted:

1. **Long-Term Identity Keys**:
   - The daemon owns a persistent **Ed25519** identity keypair (`daemonIdentityPub`, 32 raw bytes).
   - Each mobile/desktop client generates its own persistent **Ed25519** identity keypair (`clientIdentityPub`, 32 raw bytes) stored in local secure storage.
2. **Out-of-Band Pairing (QR Code) Without Plaintext Token Exposure**:
   - Pairing URI format:
     `kiteon://pair?v=1&url=<ws-url>&dpk=<base64url-daemon-ed25519-pub>&tok=<base64url-32B-token>&name=<optional-label>`
   - Pairing tokens are single-use, cryptographically random (32 bytes), and expire after a short TTL (default 5 minutes).
   - **Critical Security Rule**: Raw `pairingToken` is **NEVER** transmitted on the wire. Instead:
     - Lookup ID: `pairingTokenId = SHA-256("kiteon-pair-id" || pairingTokenBytes)` (32 B).
     - Possession proof bound to handshake transcript: `pairingProof = HMAC-SHA256(key=pairingTokenBytes, data="kiteon-pair-auth" || H)` (32 B).
     - Even an active observer on `ws://` LAN or an untrusted blind relay seeing `pairingTokenId` cannot forge `pairingProof` for an attacker's `clientIdentityPub` or replay it across transcripts.
3. **3-Step Authenticated Ephemeral Handshake**:
   - **Step 1 (`client_hello`)**: Client sends fresh ephemeral X25519 public key `cEphPub` (32 B), random `cNonce` (32 B), `clientId`, `clientIdentityPub`, optional `clientLabel`, and optional `pairingTokenId` (never raw `pairingToken`).
   - **Step 2 (`server_hello`)**: Daemon checks that either `clientIdentityPub` is already paired (and `clientId` matches the stored authoritative record) OR `pairingTokenId` matches an active unexpired pairing token. Daemon generates fresh ephemeral X25519 keypair `(dEphPriv, dEphPub)` and random `dNonce` (32 B), computes transcript hash binding all handshake identities and metadata:
     ```text
     H = SHA-256(
       "kiteon-e2ee-v1-transcript" ||
       u16be(1) ||
       clientIdentityPub (32B) ||
       daemonIdentityPub (32B) ||
       cEphPub (32B) ||
       dEphPub (32B) ||
       cNonce (32B) ||
       dNonce (32B) ||
       u16be(len(utf8(clientId))) || utf8(clientId) ||
       u16be(len(utf8(clientLabel ?? ""))) || utf8(clientLabel ?? "")
     )
     ```
     Daemon signs `"kiteon-server-auth" || H` with `daemonIdentityPriv` → `serverSig`, and sends `server_hello` (`daemonIdentityPub`, `dEphPub`, `dNonce`, `serverSig`).
   - **Step 3 (`client_auth` + Optional Pipelined Fast-Start)**: Client verifies `daemonIdentityPub === pinnedDaemonIdentityPub` and verifies `serverSig`. Client then signs `"kiteon-client-auth" || H` with `clientIdentityPriv` → `clientSig`, computes `pairingProof` (if pairing), derives forward-secret session keys, and sends `client_auth` (`clientSig`, optional `pairingProof`).
     - *Pipelined Fast-Start*: Because server authentication (`serverSig`) is already verified and ephemeral X25519 session keys are already derived, clients may immediately pipeline initial read-only encrypted bootstrap RPCs (`list_threads`, `list_engines`, `list_workspaces`, and active-thread `subscribe_thread`) as standard `enc` records (`n = 1, 2, ...`) directly behind `client_auth` without waiting an extra RTT for `server_ready`.
     - Daemon verifies `clientSig` (and atomically verifies/consumes `pairingProof` if pairing) **synchronously** before transitioning the session to `established` and sending `server_ready`. If `client_auth` fails, the daemon sends `handshake_error`, marks the connection `closed`, and ignores/drops all subsequent pipelined frames without decrypting or executing them. On success, `server_ready` is always emitted ahead of the first `d2c` encrypted response (`n = 1`).
     - *Protocol v1 note*: In v1, `server_ready` carries `daemonId`, `daemonName`, and `paired` as the final handshake frame before encrypted framing begins (while all threads, prompts, diffs, and tool outputs are strictly encrypted inside `enc` frames). Moving `server_ready` metadata inside encrypted record #1 is tracked for a future v2 protocol revision.
   - On reconnects, `subscriber.clientId` is always sourced from the persisted `PairedClientRecord` (never trusted blindly from the wire).
4. **Key Schedule (Forward Secret, Directional)**:
   - Shared secret: `ss = X25519(myEphPriv, peerEphPub)` (32 B; all-zero/low-order points MUST be rejected).
   - Output key material: `okm = HKDF-SHA256(ikm=ss, salt=H, info="kiteon-e2ee-v1-keys", len=72)`:
     - `c2dKey = okm[0..32]` (AES-256-GCM key, client → daemon)
     - `d2cKey = okm[32..64]` (AES-256-GCM key, daemon → client)
     - `c2dNoncePrefix = okm[64..68]` (4 B)
     - `d2cNoncePrefix = okm[68..72]` (4 B)
5. **Encrypted Record Framing (Replay & Reorder Proof)**:
   - Each direction maintains a strictly monotonic counter `n` starting at `1` (`uint64`, must never reach `2^53 - 1` before rekey/reconnect).
   - 12-byte GCM nonce: `noncePrefix (4 B) || uint64be(n) (8 B)`.
   - Associated Data (AAD): UTF-8 bytes of `"kiteon-v1|" + dir + "|" + n`, where `dir` is `"c2d"` or `"d2c"`.
   - Wire JSON frame: `{"type":"enc","v":1,"n":<integer>,"ct":"<base64(ciphertext || 16B tag)>"}` (strict canonical base64 with `length % 4 === 0`).
   - Receiver enforces `n === expectedRecvCounter`; any mismatch, duplicate, or GCM tag failure immediately transitions the connection to `closed` and terminates the socket.

### 3. Monotonic Event Journal & Wire Contract (`packages/protocol`)
- Each logical conversation is a `Thread` (`threadId`) backed by one or more ordered `EngineSegment`s (`1 Thread : N ACP Sessions`), enabling both crash/restart recovery (`session/load` or seamless new segment) and Phase 3 cross-engine handoff.
- Every daemon-emitted event in a thread is assigned a strictly monotonic integer `seq` (`1, 2, 3, ...`) persisted to append-only JSONL storage before broadcast.
- Clients subscribe with `afterSeq` and receive an ordered `sync_batch` of missed events plus current `pendingPermissions` and persisted/live `config` snapshot, ensuring zero dropped or duplicated events across reconnects.
- A `sync_batch` remains byte-bounded. When its trailing event window omits older records, `hasOlder` and an opaque `historyCursor` require the client to fetch `get_thread_history` pages until the origin is reached. Only the sorted, deduplicated complete batch enters the timeline reducer; paging failures preserve the previous state, and live events arriving during recovery are buffered and replayed afterward.
- Mobile cache blobs record `historyComplete`. Entry-capped or size-reduced blobs are preview-only and must restart at `afterSeq = 0`; only complete, idle, epoch-matched caches may resume incrementally. Paseo cursors use the official SDK `before` / `startCursor` / `hasOlder` contract rather than undocumented host behavior.
- Cross-language golden test vectors (`packages/protocol/test-vectors/e2ee-v1.json`) verify identical transcript hashing, `pairingTokenId`, `pairingProof`, HKDF output, Ed25519 signatures, and AES-256-GCM ciphertext across TypeScript and Dart.

### 4. Multimodal Prompt Attachments (Phase 2 Extension)
- `send_prompt` accepts an optional `attachments` array of `PromptImageAttachment` (`{ kind: "image", mimeType, dataBase64, name?, width?, height? }`) inside the E2EE channel.
- Allowlist and caps enforced symmetrically on both client and daemon: `mimeType` in `image/png`, `image/jpeg`, or `image/webp`; canonical base64 decoding + binary magic-byte header verification; max 4 images per prompt, max 1.5 MiB decoded bytes per image, max 4.5 MiB total decoded bytes per prompt; `name` sanitized to a single path segment without control characters.
- `packages/daemon` forwards validated attachments as standard ACP `image` content blocks (`{ type: "image", mimeType, data }`) to the active ACP engine while persisting only lightweight `PromptAttachmentSummary` metadata (`kind`, `mimeType`, `byteLength`, optional `name`/`width`/`height`) in the NDJSON event journal to keep replay logs compact.

---

## Consequences

- **Positive**: Zero native crypto compilation overhead on Windows; strong forward secrecy + MITM resistance + passive/active pairing-token-theft resistance on LAN and untrusted relays alike; clean byte-level parity tests between TypeScript and Dart.
- **Trade-off**: Strict counter matching (`n === expectedRecvCounter`) requires an ordered transport (WebSocket over TCP/TLS), which holds for all planned Kiteon transports (LAN WS, CF Workers WSS, Docker WSS, tsnet WS).
