// Ferry relay (P3.2): a Cloudflare Worker plus one Durable Object per paired Mac and phone ("room").
// The relay passes opaque frames, already sealed with the link's session keys, between the two sides of a room.
// It never sees the pairing secret or the link's keys. See README.md and docs/LINK-PROTOCOL.md, "Relay auth" and "Relay frames and the free tier".
//
// Connect:  GET /v1/room/<room id: 32 lowercase hex>   (WebSocket upgrade)
//           Authorization: Bearer <auth token: 64 lowercase hex>
//           Ferry-Side: mac | phone                     (routing tag only, not authenticated)
// Then send binary frames (each at most MAX_FRAME bytes). A frame goes to the other side's socket at once,
// or is held up to HOLD_MS for a side that is waking; held frames are deleted on delivery or expiry.
// Text "ping" is answered with "pong" without waking the room (hibernation auto-response).
//
// Each frame starts with one cleartext class byte (0 = wake/control, 1 = address exchange, 2 = mailbox item), then
// the sealed bytes; the relay forwards the whole frame unchanged. The class is what the free-tier policy sheds by
// (P3.7, src/policy.js): past 70 % of the account's daily requests mailbox items are refused first, then address
// exchanges at 85 %, wakes last at 97 %; each room may send ROOM_DAILY_FRAMES a day. A refused frame gets a text
// answer "busy:<class>"; a room past its quota (or the account at its last margin) is closed with code 4429 and the
// reason "far apart is busy today; nearby works", which the Mac shows as it is.
//
// Untested: needs an account (owner decision D1). Written against @cloudflare/workers-types, no runtime dependencies.

import {
  BUSY_CODE, BUSY_REASON, CLASS_MAILBOX, CLASS_NAMES, CONNECT_UNITS, SAVE_EVERY,
  LEVEL_TTL_MS, accountEstimate, decide, freshCounters, meterEstimate, roll, seeLevel, shouldReport, utcDay,
} from "./policy.js";
import { holdKey, onConnect } from "./hold.js";

export interface Env {
  ROOMS: DurableObjectNamespace;
  METER: DurableObjectNamespace;
}

interface Counters {
  day: number; // UTC day number
  frames: number; // frames this room sent today
  unreported: number; // units not yet added to the account Meter
  account: number; // the Meter's last answer: units the whole account used today
  accountAt: number; // when that answer came (epoch ms)
  registered: boolean; // this room told the Meter it is active today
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
    const fwd = new Request(req);
    fwd.headers.set("Ferry-Account", String(await accountLevel(env)));
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(fwd);
  },
};

// The Meter's figure, kept in this isolate's memory for LEVEL_TTL_MS (P3.7: reads stay rare and cheap).
let level = { day: -1, units: 0, at: 0 };
async function accountLevel(env: Env): Promise<number> {
  const now = Date.now();
  if (level.day === utcDay(now) && now - level.at < LEVEL_TTL_MS) return level.units;
  try {
    const r = await env.METER.get(env.METER.idFromName("meter")).fetch("https://meter/level");
    const j = (await r.json()) as { day: number; estimate: number };
    level = { day: j.day, units: j.estimate, at: now };
  } catch {
    level = { day: utcDay(now), units: level.day === utcDay(now) ? level.units : 0, at: now }; // try again later
  }
  return level.units;
}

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
  private env: Env;
  private ctr: Counters | null = null; // loaded lazily; memory is lost when the room hibernates
  private sinceSave = 0;

  constructor(ctx: DurableObjectState, env: Env) {
    this.ctx = ctx;
    this.env = env;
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
    // A connection costs a whole request. Over quota, accept and close at once so the Mac can read the reason.
    const c = seeLevel(await this.count(CONNECT_UNITS), Number(req.headers.get("Ferry-Account")), Date.now());
    if (decide(0, accountEstimate(c), c.frames).action === "close") {
      server.close(BUSY_CODE, BUSY_REASON);
      console.log("relay: connection refused (busy)");
    } else {
      await this.flush(side, server);
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    if (typeof msg === "string") { ws.close(1003, "binary frames only"); return; }
    if (msg.byteLength > MAX_FRAME) { ws.close(1009, "frame too big"); return; }
    if (msg.byteLength < 2) { ws.close(1003, "frame too short"); return; }
    const cls = new Uint8Array(msg)[0];
    const c = await this.count(1); // every incoming message is billed, even one we refuse
    const d = decide(cls, accountEstimate(c), c.frames);
    if (d.action === "close") { ws.close(d.reason === BUSY_REASON ? BUSY_CODE : 1003, d.reason ?? ""); return; }
    if (d.action === "shed") {
      try { ws.send(`busy:${CLASS_NAMES[cls]}`); } catch { /* closed */ }
      console.log(`relay: ${msg.byteLength} B ${CLASS_NAMES[cls]} shed`);
      return;
    }
    c.frames += 1;
    const from = this.ctx.getTags(ws)[0] as Side;
    const to: Side = from === "mac" ? "phone" : "mac";
    // A replaced socket can still be listed for a moment; try each and hold only if none takes the frame.
    for (const peer of this.ctx.getWebSockets(to)) {
      try { peer.send(msg); console.log(`relay: ${msg.byteLength} B delivered`); return; } catch { /* next */ }
    }
    if (cls === CLASS_MAILBOX || cls === 0) await this.hold(to, msg); // address exchanges are only useful live
    else console.log(`relay: ${msg.byteLength} B address dropped (peer away)`);
  }

  /**
   * Adds units to today's counters, saves them every SAVE_EVERY calls, and reports to the account Meter in batches
   * (src/policy.js, shouldReport: at most ~10 % on top), so the account check costs almost nothing.
   */
  private async count(units: number): Promise<Counters> {
    const now = Date.now();
    if (this.ctr === null) this.ctr = (await this.ctx.storage.get<Counters>("ctr")) ?? freshCounters(utcDay(now));
    const c = (this.ctr = roll(this.ctr, now));
    c.unreported += units;
    if (shouldReport(c)) {
      const add = c.unreported + CONNECT_UNITS; // the Meter request itself is a request
      try {
        const r = await this.env.METER.get(this.env.METER.idFromName("meter"))
          .fetch("https://meter/add", { method: "POST", body: JSON.stringify({ day: c.day, add, newRoom: !c.registered }) });
        const j = (await r.json()) as { day: number; estimate: number };
        if (j.day === c.day) { c.account = j.estimate; c.unreported = 0; c.accountAt = now; c.registered = true; }
      } catch {
        /* Meter unreachable: keep counting locally; the batch goes with the next report */
      }
    }
    if (++this.sinceSave >= SAVE_EVERY) { this.sinceSave = 0; await this.ctx.storage.put("ctr", c); }
    return c;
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
    const key = holdKey(to, now, held.size);
    await this.ctx.storage.put(key, { exp, data } satisfies Held);
    const alarm = await this.ctx.storage.getAlarm();
    if (alarm === null || alarm > exp) await this.ctx.storage.setAlarm(exp);
    console.log(`relay: ${data.byteLength} B held`);
  }

  /**
   * A side opened a new socket: drop what it sent on its old one that is still held (stale bytes of an ended
   * session), then send it the frames held for it (oldest first) and delete them. See src/hold.js.
   */
  private async flush(side: Side, ws: WebSocket): Promise<void> {
    const held = await this.ctx.storage.list<Held>({ prefix: "q:" });
    if (held.size === 0) return;
    const { drop, flush } = onConnect(side, [...held.keys()]);
    if (drop.length) {
      await this.ctx.storage.delete(drop);
      console.log(`relay: ${drop.length} stale held frames dropped (sender reconnected)`);
    }
    const now = Date.now();
    for (const k of flush) {
      const v = held.get(k)!;
      if (v.exp > now) { ws.send(v.data); console.log(`relay: ${v.data.byteLength} B delivered (held)`); }
    }
    if (flush.length) await this.ctx.storage.delete(flush);
  }

}

interface MeterDay {
  day: number;
  units: number; // reported units today (1/20 request each)
  rooms: number; // rooms that registered today
}

/**
 * The account's daily request meter (P3.7): one object for the whole Worker. Rooms add their usage in batches; the
 * answer is today's total in units (1/20 request). One storage write per report.
 */
export class Meter {
  private ctx: DurableObjectState;

  constructor(ctx: DurableObjectState, _env: Env) {
    this.ctx = ctx;
  }

  async fetch(req: Request): Promise<Response> {
    if (req.method === "GET") {
      const today = utcDay(Date.now());
      let m = (await this.ctx.storage.get<MeterDay>("m")) ?? { day: today, units: 0, rooms: 0 };
      if (m.day !== today) m = { day: today, units: 0, rooms: 0 };
      return Response.json({ ...m, estimate: meterEstimate(m) });
    }
    if (req.method !== "POST") return new Response("meter", { status: 405 });
    const { day, add, newRoom } = (await req.json()) as { day: number; add: number; newRoom?: boolean };
    const today = utcDay(Date.now());
    let m = (await this.ctx.storage.get<MeterDay>("m")) ?? { day: today, units: 0, rooms: 0 };
    if (m.day !== today) m = { day: today, units: 0, rooms: 0 };
    if (day === today && Number.isFinite(add) && add > 0 && add < 1_000_000) {
      m.units += add;
      if (newRoom) m.rooms += 1;
    }
    await this.ctx.storage.put("m", m);
    if (m.units > 0 && m.units % 100_000 < add) console.log(`relay: account at ${(m.units / 20).toFixed(0)} requests today`);
    return Response.json({ ...m, estimate: meterEstimate(m) });
  }
}
