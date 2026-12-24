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
// Waking the phone (P3.3, P3.6), same Bearer token and Ferry-Side header as the room:
//   POST   /v1/push/<room id>  body {"fcm": "<FCM token>"} or {"up": "<https UnifiedPush endpoint>"}: store the phone's
//                              push target (FCM wins if both; neither clears it). 204, or 400 with the reason.
//   DELETE /v1/push/<room id>  forget it. 204.
//   POST   /v1/wake/<room id>  send the phone {t: "wake"} by FCM (HTTP v1, high priority; secret FCM_SA_JSON) or by
//                              a POST to its UnifiedPush endpoint. 202 sent; 404 no target; 429 busy (body = the busy
//                              reason); 425 too soon (WAKE_MIN_GAP_MS, retry in seconds); 502 the push service refused (target forgotten if
//                              it said the token/endpoint is gone); 501 FCM not configured. Counted as a "wake" request.
//
// Tested 12-13 on a free Cloudflare account (SQLite-backed Durable Objects). See README.md.

import {
  BUSY_CODE, BUSY_REASON, PEER_LEFT_CODE, PEER_LEFT_REASON, CLASS_MAILBOX, CLASS_WAKE, CLASS_NAMES, CONNECT_UNITS, SAVE_EVERY,
  LEVEL_TTL_MS, accountEstimate, decide, freshCounters, meterEstimate, roll, seeLevel, shouldReport, utcDay,
} from "./policy.js";
import { holdKey, nextPosition, onConnect, otherSide } from "./hold.js";
import { WAKE_MIN_GAP_MS, parsePushTarget, parseServiceAccount, sendWake, tokenCache } from "./push.js";

export interface Env {
  ROOMS: DurableObjectNamespace;
  METER: DurableObjectNamespace;
  FCM_SA_JSON?: string; // secret: Google service-account key for FCM (relay/README.md); absent = FCM wakes off
}

type PushTarget = { kind: "fcm"; token: string } | { kind: "up"; url: string };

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
    const m = /^\/v1\/(room|push|wake)\/([^/]+)$/.exec(url.pathname);
    if (!m) return new Response("ferry relay\n", { status: url.pathname === "/" ? 200 : 404 });
    const [, what, room] = m;
    if (!ROOM_RE.test(room)) return new Response("bad room", { status: 400 });
    if (what === "room" && req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return new Response("websocket only", { status: 426 });
    if (what === "push" && req.method !== "POST" && req.method !== "DELETE") return new Response("POST or DELETE", { status: 405 });
    if (what === "wake" && req.method !== "POST") return new Response("POST only", { status: 405 });
    const fwd = new Request(req);
    fwd.headers.set("Ferry-Account", String(await accountLevel(env)));
    const sa = what === "wake" ? serviceAccount(env) : null;
    if (what === "wake") fwd.headers.set("Ferry-Has-Fcm", sa ? "1" : "0");
    const stub = env.ROOMS.get(env.ROOMS.idFromName(room));
    if (what !== "wake") return stub.fetch(fwd);
    // The room checks the token and the free tier and hands back the target; the send happens here so the OAuth
    // token is cached once per isolate, not once per room.
    const r = await stub.fetch(fwd);
    if (r.status !== 200) return r;
    const target = (await r.json()) as PushTarget;
    let sent: { ok: boolean; status: number; gone: boolean };
    try {
      sent = await sendWake(target, { fetch: (u: string, i: RequestInit) => fetch(u, i), cache: fcmToken, sa, store: tokenStore(env) });
    } catch (e) {
      console.log(`relay: wake failed (${target.kind}): ${(e as Error).message}`);
      return new Response("push failed", { status: 502 });
    }
    console.log(`relay: wake ${target.kind} ${sent.status}`);
    if (sent.gone) {
      // Internal cleanup: don't bill CONNECT_UNITS/frame or fail with 429 when deleting a dead push token.
      const del = new Request(`https://relay/internal/push-gone/${room}`, { method: "DELETE", headers: req.headers });
      await stub.fetch(del);
    }
    if (sent.ok) return new Response(null, { status: 202 });
    return new Response(sent.gone ? "push target gone" : "push failed", { status: sent.status === 501 ? 501 : 502 });
  },
};

// FCM: the service-account key (parsed once per isolate) and its OAuth token (cached ~55 min, src/push.js).
const fcmToken = tokenCache({ fetch: (u: string, i: RequestInit) => fetch(u, i), subtle: crypto.subtle, now: () => Date.now() });
let sa: { raw: string; parsed: ReturnType<typeof parseServiceAccount> | null } = { raw: "", parsed: null };
function serviceAccount(env: Env): ReturnType<typeof parseServiceAccount> | null {
  if (!env.FCM_SA_JSON) return null;
  if (sa.raw !== env.FCM_SA_JSON) {
    try { sa = { raw: env.FCM_SA_JSON, parsed: parseServiceAccount(env.FCM_SA_JSON) }; }
    catch (e) { console.log(`relay: ${(e as Error).message}`); sa = { raw: env.FCM_SA_JSON, parsed: null }; }
  }
  return sa.parsed;
}

// The OAuth token kept in the Meter's storage, so a fresh isolate reuses it (the Meter is not reachable from outside).
function tokenStore(env: Env) {
  const m = () => env.METER.get(env.METER.idFromName("meter"));
  return {
    load: async () => { const r = await m().fetch("https://meter/token"); return r.ok ? await r.json() : null; },
    save: async (v: unknown) => { await m().fetch("https://meter/token", { method: "PUT", body: JSON.stringify(v) }); },
  };
}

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

    const path = new URL(req.url).pathname;
    if (path.startsWith("/internal/push-gone/") && req.method === "DELETE") {
      await this.ctx.storage.delete("push");
      console.log("relay: gone push target cleared");
      return new Response(null, { status: 204 });
    }
    if (path.startsWith("/v1/push/")) return this.push(req);
    if (path.startsWith("/v1/wake/")) return this.wake(req);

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

  /** Stores, replaces or clears the phone's push target ("push" key). Costs a request like any other. */
  private async push(req: Request): Promise<Response> {
    const c = seeLevel(await this.count(CONNECT_UNITS), Number(req.headers.get("Ferry-Account")), Date.now());
    if (decide(CLASS_WAKE, accountEstimate(c), c.frames).action !== "pass") return new Response(BUSY_REASON, { status: 429 });
    c.frames += 1;
    if (req.method === "DELETE") { await this.ctx.storage.delete("push"); return new Response(null, { status: 204 }); }
    const text = await req.text();
    if (text.length > 8192) return new Response("body too big", { status: 413 });
    let body: unknown;
    try { body = JSON.parse(text); } catch { return new Response("body must be JSON", { status: 400 }); }
    const p = parsePushTarget(body) as { target?: PushTarget | null; error?: string };
    if (p.error) return new Response(p.error, { status: 400 });
    if (p.target) await this.ctx.storage.put("push", p.target);
    else await this.ctx.storage.delete("push");
    console.log(`relay: push target ${p.target ? p.target.kind : "cleared"}`);
    return new Response(null, { status: 204 });
  }

  /** Checks the free tier (a wake is the "wake" class) and the per-room gap, and returns the target to the Worker. */
  private async wake(req: Request): Promise<Response> {
    const c = seeLevel(await this.count(CONNECT_UNITS), Number(req.headers.get("Ferry-Account")), Date.now());
    const d = decide(CLASS_WAKE, accountEstimate(c), c.frames);
    if (d.action !== "pass") return new Response(BUSY_REASON, { status: 429 });
    const target = await this.ctx.storage.get<PushTarget>("push");
    if (!target) return new Response("no push target", { status: 404 });
    // Avoid burning WAKE_MIN_GAP_MS or room frame count when FCM isn't configured on this Worker.
    if (target.kind === "fcm" && req.headers.get("Ferry-Has-Fcm") === "0") return new Response("fcm not configured", { status: 501 });
    const now = Date.now();
    const last = (await this.ctx.storage.get<number>("lastWake")) ?? 0;
    if (now - last < WAKE_MIN_GAP_MS) return new Response("too soon", { status: 425 }); // not "busy": retry in a few seconds
    await this.ctx.storage.put("lastWake", now);
    c.frames += 1;
    return Response.json(target);
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    if (typeof msg === "string") { ws.close(1003, "binary frames only"); return; }
    if (msg.byteLength > MAX_FRAME) { ws.close(1009, "frame too big"); return; }
    if (msg.byteLength < 2) { ws.close(1003, "frame too short"); return; }
    const cls = new Uint8Array(msg)[0];
    const c = await this.count(1); // every incoming message is billed, even one we refuse
    const d = decide(cls, accountEstimate(c), c.frames);
    if (d.action === "close") {
      if (d.reason !== BUSY_REASON) { ws.close(1003, d.reason ?? ""); return; }
      // Bench 12-14: the room is done for today, so both sides are told. Closing only the sender left the other side
      // showing a live link until its next keepalive (up to 5 minutes on the Mac) while the phone already said busy.
      for (const s of this.ctx.getWebSockets()) { try { s.close(BUSY_CODE, BUSY_REASON); } catch { /* closed */ } }
      console.log("relay: room closed for today (busy)");
      return;
    }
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
    const prevDay = this.ctr.day;
    const c = (this.ctr = roll(this.ctr, now));
    let mustSave = c.day !== prevDay;
    c.unreported += units;
    if (shouldReport(c)) {
      const add = c.unreported + CONNECT_UNITS; // the Meter request itself is a request
      try {
        const r = await this.env.METER.get(this.env.METER.idFromName("meter"))
          .fetch("https://meter/add", { method: "POST", body: JSON.stringify({ day: c.day, add, newRoom: !c.registered }) });
        const j = (await r.json()) as { day: number; estimate: number };
        if (j.day === c.day) { c.account = j.estimate; c.unreported = 0; c.accountAt = now; c.registered = true; mustSave = true; }
      } catch {
        /* Meter unreachable: keep counting locally; the batch goes with the next report */
      }
    }
    if (mustSave || ++this.sinceSave >= SAVE_EVERY) { this.sinceSave = 0; await this.ctx.storage.put("ctr", c); }
    return c;
  }

  async webSocketClose(ws: WebSocket, code: number, _reason: string, _clean: boolean): Promise<void> {
    const safeCode = (code === 1000 || (code >= 1001 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code <= 4999))
      ? code : 1000;
    try { ws.close(safeCode, "bye"); } catch { /* already closed */ }
    // 12-12: a side that left with frames still held for the other (its hello to a room nobody had opened) must not
    // have them delivered later: fed ahead of its next hello they broke the handshake ("phone auth failed"). Sealed
    // with that ended session's keys, they are useless anyway. Skip if a newer socket of this side is open (it may
    // already have held its own fresh frames).
    const side = this.ctx.getTags(ws)[0] as Side | undefined;
    if (!side || this.ctx.getWebSockets(side).some((o) => o !== ws && o.readyState === WebSocket.OPEN)) return;
    // Bench 12-14: the session through this room is over, so the other side is told at once. Before, a phone whose
    // Mac quit, slept or moved to Wi-Fi kept showing a live relay link for minutes (the relay's pongs kept its reads
    // alive), and a Mac whose phone left kept its session until its 5-minute ping.
    for (const peer of this.ctx.getWebSockets(otherSide(side))) {
      try { peer.close(PEER_LEFT_CODE, PEER_LEFT_REASON); console.log(`relay: ${side} left, ${otherSide(side)} told`); } catch { /* closed */ }
    }
    const stale = [...(await this.ctx.storage.list({ prefix: `q:${otherSide(side)}:` })).keys()];
    if (stale.length) { await this.ctx.storage.delete(stale); console.log(`relay: ${stale.length} held frame(s) of a closed ${side} socket dropped`); }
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
    if (this.ctr !== null && this.sinceSave > 0) { this.sinceSave = 0; await this.ctx.storage.put("ctr", this.ctr); }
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
    // Keys sort in arrival order (time, then monotonic position in the queue), so held frames are flushed in order without collisions.
    const key = holdKey(to, now, nextPosition(to, now, held.keys()));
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
    if (new URL(req.url).pathname === "/token") {
      if (req.method === "PUT") { await this.ctx.storage.put("tok", await req.json()); return new Response(null, { status: 204 }); }
      const t = await this.ctx.storage.get("tok");
      return t ? Response.json(t) : new Response("none", { status: 404 });
    }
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
