import http from "node:http";
import os from "node:os";
import { RawData, WebSocket, WebSocketServer } from "ws";
import { PROTOCOL_VERSION } from "@kiteon/protocol";
import { KiteonSessionBackend } from "../core/backend.js";
import { rankLanAddresses } from "./lan-network.js";
import { KiteonSessionRouter, KiteonSessionRouterOptions, KiteonTransportSocket } from "./session-router.js";

export interface KiteonWsServerOptions extends KiteonSessionRouterOptions {
  host?: string;
  port?: number;
  maxPayloadBytes?: number;
  router?: KiteonSessionRouter;
}

function normalizeRemoteIp(raw: string | undefined): string {
  if (!raw) return "unknown";
  return raw.startsWith("::ffff:") ? raw.slice("::ffff:".length) : raw;
}

function rawDataToUtf8(data: RawData): string {
  if (typeof data === "string") return data;
  if (Buffer.isBuffer(data)) return data.toString("utf8");
  if (Array.isArray(data)) return Buffer.concat(data).toString("utf8");
  return Buffer.from(data).toString("utf8");
}

function wrapWebSocketTransport(ws: WebSocket): KiteonTransportSocket {
  // Always absorb socket errors immediately so connections rejected before
  // session-router attaches its listener never crash Node on TCP RST.
  ws.on("error", () => {});
  return {
    get isOpen(): boolean {
      return ws.readyState === WebSocket.OPEN;
    },
    get isClosed(): boolean {
      return ws.readyState === WebSocket.CLOSED;
    },
    get bufferedAmount(): number {
      return ws.bufferedAmount;
    },
    sendText(data: string): void {
      ws.send(data);
    },
    close(code?: number, reason?: string): void {
      ws.close(code, reason);
    },
    terminate(): void {
      ws.terminate();
    },
    onMessage(handler: (text: string) => void): void {
      ws.on("message", (rawData, isBinary) => {
        if (ws.readyState !== WebSocket.OPEN) return;
        if (isBinary) {
          try {
            ws.close(1003, "Binary frames are not supported");
          } catch {
            // ignore
          }
          return;
        }
        handler(rawDataToUtf8(rawData));
      });
    },
    onClose(handler: () => void): void {
      ws.on("close", handler);
    },
    onError(handler: () => void): void {
      ws.on("error", handler);
    },
  };
}

export class KiteonWsServer {
  private readonly host: string;
  private readonly requestedPort: number;
  private readonly maxPayloadBytes: number;
  private readonly router: KiteonSessionRouter;
  private httpServer: http.Server | null = null;
  private wss: WebSocketServer | null = null;

  constructor(core: KiteonSessionBackend, options: KiteonWsServerOptions = {}) {
    this.host = options.host ?? "127.0.0.1";
    this.requestedPort = options.port ?? 8765;
    this.maxPayloadBytes = options.maxPayloadBytes ?? 12 * 1024 * 1024;
    this.router = options.router ?? new KiteonSessionRouter(core, options);
  }

  get sessionRouter(): KiteonSessionRouter {
    return this.router;
  }

  async start(): Promise<{ host: string; port: number; wsPath: string }> {
    if (this.httpServer) {
      return this.addressInfo();
    }

    const httpServer = http.createServer((req, res) => {
      if (req.url === "/health") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true, protocolVersion: PROTOCOL_VERSION }));
        return;
      }
      res.writeHead(404);
      res.end();
    });

    const wss = new WebSocketServer({
      server: httpServer,
      path: "/ws",
      maxPayload: this.maxPayloadBytes,
    });

    wss.on("connection", (ws, req) => {
      req.socket?.setNoDelay?.(true);
      const remoteIp = normalizeRemoteIp(req.socket.remoteAddress);
      this.router.handleConnection(wrapWebSocketTransport(ws), remoteIp);
    });

    await new Promise<void>((resolve, reject) => {
      let settled = false;
      const onError = (err: Error) => {
        if (settled) return;
        settled = true;
        httpServer.off("error", onError);
        wss.off("error", onError);
        try {
          wss.close();
        } catch {
          // ignore
        }
        try {
          httpServer.close();
        } catch {
          // ignore
        }
        reject(err);
      };
      // Attach BOTH httpServer and wss error listeners BEFORE listen():
      // `ws` forwards httpServer EADDRINUSE onto `wss`, which otherwise throws an uncaught EventEmitter crash.
      httpServer.once("error", onError);
      wss.once("error", onError);
      httpServer.listen(this.requestedPort, this.host, () => {
        if (settled) return;
        settled = true;
        httpServer.off("error", onError);
        wss.off("error", onError);
        resolve();
      });
    });

    // Attach persistent post-listen error listeners so transient socket/server errors never crash the daemon
    httpServer.on("error", () => {});
    wss.on("error", () => {});

    this.httpServer = httpServer;
    this.wss = wss;
    return this.addressInfo();
  }

  addressInfo(): { host: string; port: number; wsPath: string } {
    const addr = this.httpServer?.address();
    if (!addr || typeof addr === "string") {
      throw new Error("Server is not listening");
    }
    return { host: addr.address, port: addr.port, wsPath: "/ws" };
  }

  getLanWsEndpoints(): { url: string; interfaceName: string; isVirtual: boolean }[] {
    const { host, port, wsPath } = this.addressInfo();
    if (host === "127.0.0.1" || host === "::1" || host === "localhost") {
      return [{ url: `ws://127.0.0.1:${port}${wsPath}`, interfaceName: "loopback", isVirtual: false }];
    }
    if (host !== "0.0.0.0" && host !== "::") {
      const hostPart = host.includes(":") && !host.startsWith("[") ? `[${host}]` : host;
      return [{ url: `ws://${hostPart}:${port}${wsPath}`, interfaceName: "bound", isVirtual: false }];
    }
    const ranked = rankLanAddresses(os.networkInterfaces());
    if (ranked.length === 0) {
      return [{ url: `ws://127.0.0.1:${port}${wsPath}`, interfaceName: "loopback", isVirtual: false }];
    }
    return ranked.map((item) => ({
      url: `ws://${item.address}:${port}${wsPath}`,
      interfaceName: item.interfaceName,
      isVirtual: item.isVirtual,
    }));
  }

  getLanWsUrls(): string[] {
    return this.getLanWsEndpoints().map((e) => e.url);
  }

  async close(): Promise<void> {
    if (this.wss) {
      for (const client of this.wss.clients) {
        try {
          client.close(1001, "Daemon shutting down");
        } catch {
          // ignore
        }
        const timer = setTimeout(() => {
          if (client.readyState !== WebSocket.CLOSED) {
            try {
              client.terminate();
            } catch {
              // ignore
            }
          }
        }, 500);
        timer.unref();
        client.once("close", () => clearTimeout(timer));
      }
      await new Promise<void>((resolve) => this.wss!.close(() => resolve()));
      this.wss = null;
    }
    if (this.httpServer) {
      await new Promise<void>((resolve) => this.httpServer!.close(() => resolve()));
      this.httpServer = null;
    }
  }
}
