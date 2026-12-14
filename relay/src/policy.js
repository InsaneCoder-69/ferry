// Ferry relay free-tier policy (P3.7). Pure functions only: no Cloudflare APIs, so relay/test/load.mjs runs it with
// plain `node`. Used by src/index.ts.
//
// Units: Cloudflare counts an incoming WebSocket message as 1/20 of a request and a new connection as 1 request
// (outgoing messages are free). We count in twentieths so everything is an integer: a frame = 1 unit, a connection
// = 20 units. Free plan: 100,000 requests a day per account = 2,000,000 units, reset at 00:00 UTC.

export const CLASS_WAKE = 0;     // wake and link control (hello, close): shed last
export const CLASS_ADDRESS = 1;  // address exchange for the direct path (P3.5)
export const CLASS_MAILBOX = 2;  // sealed small items: clipboard text, a notification, a text reply: shed first
export const CLASS_NAMES = ["wake", "address", "mailbox"];

export const UNITS_PER_REQUEST = 20;
export const DAILY_REQUESTS = 100_000;
export const DAILY_UNITS = DAILY_REQUESTS * UNITS_PER_REQUEST;
export const CONNECT_UNITS = UNITS_PER_REQUEST;

/** Account usage (fraction of DAILY_UNITS) at which each class starts being refused. Wakes go last. */
export const SHED_AT = {
  [CLASS_MAILBOX]: 0.70,
  [CLASS_ADDRESS]: 0.85,
  [CLASS_WAKE]: 0.97,   // a little short of the cap, so Cloudflare's own hard failure is never what the person sees
};

/** Frames one room (one Mac + phone pair) may send per UTC day, all classes together. */
export const ROOM_DAILY_FRAMES = 2_000;

/** Close code and reason the Mac shows the person (4000–4999 are free for applications). */
export const BUSY_CODE = 4429;
export const BUSY_REASON = "far apart is busy today; nearby works";

/** Close code and reason when the other side of the room left: the session through it is over. */
export const PEER_LEFT_CODE = 4410;
export const PEER_LEFT_REASON = "the other side left";

export function utcDay(nowMs) {
  return Math.floor(nowMs / 86_400_000);
}

/**
 * Decide one incoming frame.
 * @param {number} cls          the frame's class byte
 * @param {number} accountUnits units the whole account used today (best known value)
 * @param {number} roomFrames   frames this room sent today, before this one
 * @returns {{action: "pass" | "shed" | "close", reason?: string}}
 *   pass: relay it and count it. shed: drop it and tell the sender (the socket stays open). close: close the
 *   socket with BUSY_CODE / BUSY_REASON (this room is done for today, or the account is at its last margin).
 */
export function decide(cls, accountUnits, roomFrames) {
  if (cls !== CLASS_WAKE && cls !== CLASS_ADDRESS && cls !== CLASS_MAILBOX) return { action: "close", reason: "bad class" };
  if (roomFrames >= ROOM_DAILY_FRAMES) return { action: "close", reason: BUSY_REASON };
  const used = accountUnits / DAILY_UNITS;
  if (used >= SHED_AT[CLASS_WAKE]) return { action: "close", reason: BUSY_REASON };
  if (used >= SHED_AT[cls]) return { action: "shed", reason: BUSY_REASON };
  return { action: "pass" };
}

/**
 * Room-side counters, kept in memory and saved every SAVE_EVERY frames (Durable Object storage writes are themselves
 * limited on the free plan, so not every frame is written). Losing up to SAVE_EVERY - 1 counts when the object is
 * evicted is accepted: the quota is a fairness guard, not a bill.
 */
export const SAVE_EVERY = 20;
/**
 * How the account count stays cheap (each Meter call is itself a billed request):
 * - Writes: a room adds its usage to the Meter only in batches of REPORT_UNITS (20 requests' worth), so the Meter
 *   adds at most 5 % on top. What a room has not reported yet (under 20 requests) is saved with its counters and
 *   reported with its next batch, so the Meter runs behind by at most that much per active room.
 * - Lag: unreported units are invisible to the Meter. Each room therefore registers with the Meter on its first
 *   connection of the day (one request per room per day), and the Meter's figure includes an allowance of half a
 *   batch per room that registered today (meterEstimate), so shedding starts on time even with many quiet rooms.
 * - Reads: the Worker keeps the Meter's figure in the isolate's memory for LEVEL_TTL_MS and hands it to the room on
 *   each connection (header Ferry-Account), so reads cost about one request per isolate per 5 minutes, not one per
 *   session.
 */
export const REPORT_UNITS = 400;
export const LEVEL_TTL_MS = 5 * 60_000;

/** A fresh day's counters. */
export function freshCounters(day) {
  return { day, frames: 0, unreported: 0, account: 0, accountAt: 0, registered: false };
}

/** Rolls counters over at UTC midnight. */
export function roll(c, nowMs) {
  const d = utcDay(nowMs);
  return c.day === d ? c : freshCounters(d);
}

/** Should the room send its batch to the Meter now? */
export function shouldReport(c) {
  return !c.registered || c.unreported >= REPORT_UNITS;
}

/** What the Meter answers: today's reported units plus half a batch for every room registered today. */
export function meterEstimate(m) {
  return m.units + m.rooms * (REPORT_UNITS / 2);
}

/** A connection brings the Worker's cached account figure: keep the newer of it and the room's own. */
export function seeLevel(c, level, nowMs) {
  if (Number.isFinite(level) && level > c.account) { c.account = level; c.accountAt = nowMs; }
  return c;
}

/** The account usage the room should decide with: the Meter's last answer plus what it has not reported yet. */
export function accountEstimate(c) {
  return c.account + c.unreported;
}
