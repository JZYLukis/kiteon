# Build stage (context: repository root)
FROM node:22-alpine AS builder
WORKDIR /app

COPY package.json package-lock.json tsconfig.base.json ./
COPY packages/protocol/package.json packages/protocol/tsconfig.json ./packages/protocol/
COPY packages/adapter-sdk/package.json ./packages/adapter-sdk/
COPY packages/adapters/zcode-acp/package.json ./packages/adapters/zcode-acp/
COPY packages/daemon/package.json ./packages/daemon/
COPY packages/relay/package.json packages/relay/tsconfig.json ./packages/relay/

RUN npm ci --workspace=@kiteon/protocol --workspace=@kiteon/relay --include-workspace-root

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
COPY packages/adapters/zcode-acp/package.json ./packages/adapters/zcode-acp/
COPY packages/daemon/package.json ./packages/daemon/
COPY packages/relay/package.json ./packages/relay/

RUN npm ci --omit=dev --workspace=@kiteon/protocol --workspace=@kiteon/relay --include-workspace-root \
  && npm cache clean --force

COPY --from=builder /app/packages/protocol/dist ./packages/protocol/dist
COPY --from=builder /app/packages/relay/dist ./packages/relay/dist

USER node
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD node -e "const raw=(process.env.RELAY_BASE_PATH||'').trim().replace(/\/+$/,'');const bp=raw&&raw!=='/'?(raw.startsWith('/')?raw:'/'+raw):'';fetch('http://127.0.0.1:'+(process.env.PORT||8787)+bp+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "packages/relay/dist/src/cli.js"]
