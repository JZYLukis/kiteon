# Build stage (context: repository root)
FROM node:22-alpine AS builder
WORKDIR /app

COPY package.json package-lock.json tsconfig.base.json ./
COPY packages/protocol/package.json packages/protocol/tsconfig.json ./packages/protocol/
COPY packages/adapter-sdk/package.json ./packages/adapter-sdk/
COPY packages/bridge-sdk/package.json ./packages/bridge-sdk/
COPY packages/adapters/zcode-acp/package.json ./packages/adapters/zcode-acp/
COPY packages/bridges/paseo/package.json ./packages/bridges/paseo/
COPY packages/bridges/opencode/package.json ./packages/bridges/opencode/
COPY packages/bridges/qwen/package.json ./packages/bridges/qwen/
COPY packages/bridges/orca/package.json ./packages/bridges/orca/
COPY packages/daemon/package.json ./packages/daemon/
COPY packages/relay/package.json packages/relay/tsconfig.json ./packages/relay/

RUN npm ci --ignore-scripts --workspace=@kiteon/protocol --workspace=@kiteon/relay --include-workspace-root

COPY packages/protocol/src ./packages/protocol/src
COPY packages/relay/src ./packages/relay/src

RUN npm --workspace=@kiteon/protocol run build && npm --workspace=@kiteon/relay run build

# Minimal runtime stage
FROM node:22-alpine AS runtime
WORKDIR /app
ENV NODE_ENV=production
ENV HOST=0.0.0.0
ENV PORT=8787
ENV RELAY_BASE_PATH=""

COPY package.json package-lock.json ./
COPY packages/protocol/package.json ./packages/protocol/
COPY packages/adapter-sdk/package.json ./packages/adapter-sdk/
COPY packages/bridge-sdk/package.json ./packages/bridge-sdk/
COPY packages/adapters/zcode-acp/package.json ./packages/adapters/zcode-acp/
COPY packages/bridges/paseo/package.json ./packages/bridges/paseo/
COPY packages/bridges/opencode/package.json ./packages/bridges/opencode/
COPY packages/bridges/qwen/package.json ./packages/bridges/qwen/
COPY packages/bridges/orca/package.json ./packages/bridges/orca/
COPY packages/daemon/package.json ./packages/daemon/
COPY packages/relay/package.json ./packages/relay/

RUN npm ci --omit=dev --ignore-scripts --workspace=@kiteon/protocol --workspace=@kiteon/relay --include-workspace-root \
  && npm cache clean --force

COPY --from=builder /app/packages/protocol/dist/src ./packages/protocol/dist/src
COPY --from=builder /app/packages/relay/dist/src ./packages/relay/dist/src

USER node
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD node -e "const raw=(process.env.RELAY_BASE_PATH||'').trim().replace(/\/+$/,'');const bp=raw&&raw!=='/'?(raw.startsWith('/')?raw:'/'+raw):'';fetch('http://127.0.0.1:'+(process.env.PORT||8787)+bp+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "packages/relay/dist/src/cli.js"]
