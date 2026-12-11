// P3.7 load script: drives the relay's free-tier policy (src/policy.js) in-process, no Cloudflare, no installs.
//   node relay/test/load.mjs
// Part 1: 1,500 rooms send a mixed day of frames until the account is full; prints when each class starts being
// shed and how much of each got through. Part 2: one busy room runs into its daily quota.
// Exits 1 if the order is wrong (mailbox must go first, then address exchange, wakes last).
import {
  BUSY_REASON, CLASS_ADDRESS, CLASS_MAILBOX, CLASS_NAMES, CLASS_WAKE, CONNECT_UNITS, DAILY_UNITS,
  LEVEL_TTL_MS, ROOM_DAILY_FRAMES, meterEstimate, accountEstimate, decide, freshCounters, roll, seeLevel, shouldReport, utcDay,
} from "../src/policy.js";

const DAY0 = Date.UTC(2026, 11, 12);
let meter = 0; // the Meter object's total (units)
let meterRooms = 0; // rooms registered today
const meterAnswer = () => meterEstimate({ units: meter, rooms: meterRooms });
let meterCalls = 0;

function count(c, units, now) {
  c.unreported += units; pending += units;
  if (shouldReport(c)) {
    pending -= c.unreported;
    meter += c.unreported + CONNECT_UNITS; // the report is itself a request
    if (!c.registered) meterRooms++;
    meterCalls++;
    c.account = meterAnswer(); c.unreported = 0; c.accountAt = now; c.registered = true;
  }
}

// The Worker's isolates each keep the Meter's figure for LEVEL_TTL_MS; a refresh is one Meter read (one request).
const ISOLATES = 20;
const isolates = Array.from({ length: ISOLATES }, () => ({ units: 0, at: -Infinity }));
function connectLevel(k, now) {
  const iso = isolates[k % ISOLATES];
  if (now - iso.at >= LEVEL_TTL_MS) { iso.units = meterAnswer(); iso.at = now; meter += CONNECT_UNITS; meterCalls++; }
  return iso.units;
}

// Part 1 ------------------------------------------------------------------------------------------------------
const ROOMS = 1_500;
const rooms = Array.from({ length: ROOMS }, () => freshCounters(utcDay(DAY0)));
// A frame mix: mostly mailbox items, some address exchanges, few wakes (estimates; P3.4 will measure).
const mix = (i) => (i % 10 === 0 ? CLASS_WAKE : i % 10 < 3 ? CLASS_ADDRESS : CLASS_MAILBOX);
const firstShed = {}, firstShedAt = {}, firstShedTrue = {};
let pending = 0; // units rooms have counted but not reported yet (the Meter's lag)
const trueUsed = () => (meter + pending) / DAILY_UNITS;
const passed = [0, 0, 0], shed = [0, 0, 0];
let closedAt = null, i = 0;
const STEPS = 2_400_000; // more than the day allows, so every stage is reached
for (; i < STEPS; i++) {
  const now = DAY0 + Math.floor((i / STEPS) * 86_000_000);
  const r = i % ROOMS;
  const c = (rooms[r] = roll(rooms[r], now));
  if (i % 50 === 0 || !c.registered) { count(c, CONNECT_UNITS, now); seeLevel(c, connectLevel(i, now), now); } // a reconnect now and then
  const cls = mix(Math.floor(i / ROOMS) + r);
  count(c, 1, now);
  const used = accountEstimate(c) / DAILY_UNITS;
  const d = decide(cls, accountEstimate(c), c.frames);
  if (d.action === "pass") { passed[cls]++; c.frames++; }
  else if (d.action === "shed") {
    shed[cls]++;
    if (!(cls in firstShed)) { firstShed[cls] = used; firstShedAt[cls] = i; firstShedTrue[cls] = trueUsed(); }
  } else { closedAt = { used, cls, reason: d.reason, frames: c.frames, real: trueUsed() }; break; }
}

const pct = (x) => (x * 100).toFixed(1) + " %";
console.log("Part 1: account-wide shedding (1,500 rooms, mixed frames)");
const order = Object.keys(firstShed).map(Number).sort((a, b) => firstShed[a] - firstShed[b]);
for (const cls of order) console.log(`  ${CLASS_NAMES[cls].padEnd(8)} first shed when the room saw ${pct(firstShed[cls])} of the day's requests (true use ${pct(firstShedTrue[cls])}, frame ${firstShedAt[cls]})`);
if (closedAt) console.log(`  wake     sockets closed when the room saw ${pct(closedAt.used)} (true use ${pct(closedAt.real)}): "${closedAt.reason}"`);
console.log(`  passed:  ${CLASS_NAMES.map((n, k) => `${n} ${passed[k]}`).join(", ")}`);
console.log(`  shed:    ${CLASS_NAMES.map((n, k) => `${n} ${shed[k]}`).join(", ")}`);
console.log(`  Meter requests: ${meterCalls} (${pct((meterCalls * CONNECT_UNITS) / Math.max(meter, 1))} of the units counted; ${ISOLATES} Worker isolates)`);

// Part 2 ------------------------------------------------------------------------------------------------------
meter = 0; meterRooms = 0;
const one = freshCounters(utcDay(DAY0));
let quotaHit = null;
for (let k = 0; k < ROOM_DAILY_FRAMES + 100; k++) {
  const now = DAY0 + k * 1000;
  count(one, 1, now);
  const d = decide(CLASS_WAKE, accountEstimate(one), one.frames);
  if (d.action === "pass") one.frames++;
  else { quotaHit = { k, d }; break; }
}
console.log("Part 2: one room's daily quota");
console.log(`  frame ${quotaHit ? quotaHit.k + 1 : "none"} refused: ${quotaHit ? `${quotaHit.d.action} "${quotaHit.d.reason}"` : "-"} (quota ${ROOM_DAILY_FRAMES})`);
const next = roll(one, DAY0 + 86_400_000);
console.log(`  next UTC day: counters reset to ${next.frames} frames`);

// Verdict -----------------------------------------------------------------------------------------------------
const ok =
  order.join(",") === [CLASS_MAILBOX, CLASS_ADDRESS].join(",") &&
  closedAt !== null && closedAt.reason === BUSY_REASON &&
  firstShed[CLASS_MAILBOX] >= 0.70 && firstShed[CLASS_MAILBOX] < 0.71 &&
  firstShedTrue[CLASS_MAILBOX] < 0.75 && closedAt.real < 1.0 &&
  quotaHit !== null && quotaHit.k === ROOM_DAILY_FRAMES && quotaHit.d.action === "close" && next.frames === 0;
console.log(ok ? "OK: mailbox items shed first, then address exchanges, wakes last; room quota closes with the busy reason"
               : "FAIL: shedding order or quota is wrong");
process.exit(ok ? 0 : 1);
