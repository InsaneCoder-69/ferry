// Ferry relay (P3.2): a Cloudflare Worker plus one Durable Object per paired Mac and phone ("room").
// The relay passes opaque frames, already sealed with the link's session keys, between the two sides of a room.
// It never sees the pairing secret or the link's keys. See README.md and docs/LINK-PROTOCOL.md, "Relay auth".
//
// Connect:  GET /v1/room/<room id: 32 lowercase hex>   (WebSocket upgrade)
//           Authorization: Bearer <auth token: 64 lowercase hex>
//           Ferry-Side: mac | phone                     (routing tag only, not authenticated)
// Then send binary frames (each at most MAX_FRAME bytes). A frame goes to the other side's socket at once,
// or is held up to HOLD_MS for a side that is waking; held frames are deleted on delivery or expiry.
// Text "ping" is answered with "pong" without waking the room (hibernation auto-response).
//
// Untested: needs an account (owner decision D1). Written against @cloudflare/workers-types, no runtime dependencies.

export interface Env {
  ROOMS: DurableObjectNamespace;
}

const ROOM_RE = /^[0-9a-f]{32}$/;
const TOKEN_RE = /^[0-9a-f]{64}$/;
const SIDES = ["mac", "phone"] as const;
type Side = (typeof SIDES)[number];

const MAX_FRAME = 64 * 1024; // files and Phone Screen never use the relay
const HOLD_MS = 60_000; // how long a frame waits for a side that is waking
const MAX_HELD_FRAMES = 32; // per waiting side
const MAX_HELD_BYTES = 256 * 1024; // per waiting side

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const m = /^\/v1\/room\/([^/]+)$/.exec(url.pathname);
    if (!m) return new Response("ferry relay\n", { status: url.pathname === "/" ? 200 : 404 });
    if (req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return new Response("websocket only", { status: 426 });
    const room = m[1];
    if (!ROOM_RE.test(room)) return new Response("bad room", { status: 400 });
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(req);
  },
};

function hex(buf: ArrayBuffer): string {
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function unhex(s: string): Uint8Array {
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(i * 2, i * 2 + 2), 16);
  return out;
}

/** Constant-time comparison of two equal-length byte strings. */
function equal(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i] ^ b[i];
  return d === 0;
}

interface Held {
  exp: number; // epoch ms after which the frame is dropped
  data: ArrayBuffer;
}

/**
 * One room = one paired Mac and phone. Stored state: "auth" (SHA-256 of the room's token, pinned on first use) and,
 * only while a side is away, its held frames under "q:<side>:…" (deleted on delivery or after HOLD_MS).
 */
export class Room {
  private ctx: DurableObjectState;

  constructor(ctx: DurableObjectState, _env: Env) {
    this.ctx = ctx;
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(req: Request): Promise<Response> {
    const auth = req.headers.get("Authorization") ?? "";
    const token = auth.startsWith("Bearer ") ? auth.slice(7) : "";
    const side = req.headers.get("Ferry-Side") as Side | null;
    if (!TOKEN_RE.test(token) || side === null || !SIDES.includes(side)) return new Response("bad request", { status: 400 });

    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", unhex(token)));
    const pinned = await this.ctx.storage.get<string>("auth");
    if (pinned === undefined) {
      await this.ctx.storage.put("auth", hex(hash.buffer)); // trust on first use
    } else if (!equal(unhex(pinned), hash)) {
      console.log("relay: auth refused");
      return new Response("unauthorized", { status: 401 });
    }

    // One socket per side: a new connection replaces the old one (the side reconnected).
    for (const old of this.ctx.getWebSockets(side)) {
      try { old.close(1000, "replaced"); } catch { /* already closed */ }
    }
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.ctx.acceptWebSocket(server, [side]);
    await this.flush(side, server);
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    if (typeof msg === "string") { ws.close(1003, "binary frames only"); return; }
    if (msg.byteLength > MAX_FRAME) { ws.close(1009, "frame too big"); return; }
    const from = this.ctx.getTags(ws)[0] as Side;
    const to: Side = from === "mac" ? "phone" : "mac";
    // A replaced socket can still be listed for a moment; try each and hold only if none takes the frame.
    for (const peer of this.ctx.getWebSockets(to)) {
      try { peer.send(msg); console.log(`relay: ${msg.byteLength} B delivered`); return; } catch { /* next */ }
    }
    await this.hold(to, msg);
  }

  async webSocketClose(ws: WebSocket, code: number, _reason: string, _clean: boolean): Promise<void> {
    try { ws.close(code === 1005 || code === 1006 ? 1000 : code, "bye"); } catch { /* already closed */ }
  }

  async webSocketError(ws: WebSocket, _err: unknown): Promise<void> {
    try { ws.close(1011, "error"); } catch { /* already closed */ }
  }

  /** Deletes held frames past their time; reschedules for the next one. */
  async alarm(): Promise<void> {
    const now = Date.now();
    const held = await this.ctx.storage.list<Held>({ prefix: "q:" });
    const gone: string[] = [];
    let next = Infinity;
    for (const [k, v] of held) {
      if (v.exp <= now) { gone.push(k); console.log(`relay: ${v.data.byteLength} B expired`); }
      else next = Math.min(next, v.exp);
    }
    if (gone.length) await this.ctx.storage.delete(gone);
    if (next !== Infinity) await this.ctx.storage.setAlarm(next);
  }

  private async hold(to: Side, data: ArrayBuffer): Promise<void> {
    const held = await this.ctx.storage.list<Held>({ prefix: `q:${to}:` });
    let bytes = 0;
    for (const v of held.values()) bytes += v.data.byteLength;
    if (held.size >= MAX_HELD_FRAMES || bytes + data.byteLength > MAX_HELD_BYTES) {
      console.log(`relay: ${data.byteLength} B dropped (hold full)`);
      return;
    }
    const now = Date.now();
    const exp = now + HOLD_MS;
    // Keys sort in arrival order (time, then position in the queue), so held frames are flushed in order.
    const key = `q:${to}:${String(now).padStart(15, "0")}:${String(held.size).padStart(4, "0")}`;
    await this.ctx.storage.put(key, { exp, data } satisfies Held);
    const alarm = await this.ctx.storage.getAlarm();
    if (alarm === null || alarm > exp) await this.ctx.storage.setAlarm(exp);
    console.log(`relay: ${data.byteLength} B held`);
  }

  /** Sends a side the frames held for it (oldest first) and deletes them. */
  private async flush(side: Side, ws: WebSocket): Promise<void> {
    const held = await this.ctx.storage.list<Held>({ prefix: `q:${side}:` });
    if (held.size === 0) return;
    const now = Date.now();
    for (const v of held.values()) {
      if (v.exp > now) { ws.send(v.data); console.log(`relay: ${v.data.byteLength} B delivered (held)`); }
    }
    await this.ctx.storage.delete([...held.keys()]);
  }
}
