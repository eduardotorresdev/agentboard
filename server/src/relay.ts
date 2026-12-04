import { DurableObject } from "cloudflare:workers";

const SEEN_INTERVAL_MS = 60_000;
const OPEN = 1;

type Attachment = { role: "listen"; host: string };

/** One host's line: its `listen` socket, which tickets are told on, and its presence. */
export class HostRelay extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // Answered by the runtime without waking the object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  /** The Worker has already authenticated the host and checked its owner. Only `listen` gets here. */
  async fetch(request: Request): Promise<Response> {
    const [, host] = new URL(request.url).pathname.split("/");
    const { 0: client, 1: server } = new WebSocketPair();
    for (const old of this.ctx.getWebSockets("listen")) if (old.readyState === OPEN) old.close(4409, "replaced");
    this.ctx.acceptWebSocket(server, ["listen"]);
    server.serializeAttachment({ role: "listen", host } satisfies Attachment);
    await this.seen(host, true, true);
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket): Promise<void> {
    const a = ws.deserializeAttachment() as Attachment;
    await this.seen(a.host, true, false);
  }

  async webSocketClose(ws: WebSocket): Promise<void> {
    const a = ws.deserializeAttachment() as Attachment;
    // Completes the closing handshake; throws when the runtime already did, or after an error.
    try {
      ws.close(1000);
    } catch {}
    // A replaced socket closes after its successor opened: the host is still online.
    if (!this.listener()) await this.seen(a.host, false, true);
  }

  webSocketError(ws: WebSocket): Promise<void> {
    return this.webSocketClose(ws);
  }

  /**
   * A pass for one connection to the host, told to it on its `listen` socket; undefined when
   * the host is offline. The server keeps no copy: the host checks it.
   */
  async ticket(): Promise<string | undefined> {
    const listener = this.listener();
    if (!listener) return undefined;
    const bytes = crypto.getRandomValues(new Uint8Array(32));
    const ticket = btoa(String.fromCharCode(...bytes));
    listener.send(JSON.stringify({ ticket }));
    return ticket;
  }

  /** The host was deleted: drop its line. */
  async forget(): Promise<void> {
    for (const ws of this.ctx.getWebSockets()) if (ws.readyState === OPEN) ws.close(4404, "host forgotten");
  }

  /** An alarm the board relay set before it was removed: nothing left to do. */
  async alarm(): Promise<void> {}

  private listener(): WebSocket | undefined {
    return this.ctx.getWebSockets("listen").find((ws) => ws.readyState === OPEN);
  }

  /** Writes the host's presence to D1: always when `force`, else at most once a minute. */
  private async seen(host: string, online: boolean, force: boolean): Promise<void> {
    const now = Date.now();
    if (!force && now - (this.ctx.storage.kv.get<number>("seen") ?? 0) < SEEN_INTERVAL_MS) return;
    this.ctx.storage.kv.put("seen", now);
    await this.env.DB.prepare("UPDATE hosts SET online = ?, last_seen = ? WHERE id = ?")
      .bind(online ? 1 : 0, Math.floor(now / 1000), host)
      .run();
  }
}
