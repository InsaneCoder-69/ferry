// Held frames on reconnect (P3.4): drives src/hold.js in-process with a Map standing in for room storage.
//   node relay/test/held.mjs
// A side's new socket drops what it sent on its old one (stale session bytes) and gets what was held for it.
import { holdKey, nextPosition, onConnect, otherSide } from "../src/hold.js";

let checks = 0, bad = 0;
const check = (ok, what) => { checks++; if (!ok) { bad++; console.log("FAIL: " + what); } };

const store = new Map();            // key -> payload (stands in for ctx.storage "q:" entries)
let clock = 1_800_000_000_000;
function hold(to, payload) {         // as Room.hold: monotonic position avoids collisions after deletes
  store.set(holdKey(to, clock, nextPosition(to, clock, store.keys())), payload);
}
function connect(side) {             // as Room.flush: returns what the new socket receives
  const { drop, flush } = onConnect(side, [...store.keys()]);
  drop.forEach((k) => store.delete(k));
  const got = flush.map((k) => store.get(k));
  flush.forEach((k) => store.delete(k));
  return { got, dropped: drop.length };
}

// 1. The phone's hello waits for a Mac that is waking, and is delivered when the Mac connects.
hold("mac", "phone-hello-1");
let r = connect("mac");
check(r.got.join() === "phone-hello-1" && r.dropped === 0, "Mac gets the waiting hello: " + r.got);

// 2. The phone's old session left bytes held for the Mac; the phone reconnects: they are dropped,
//    and only the new session's hello reaches the Mac.
hold("mac", "old-frame-a"); hold("mac", "old-frame-b"); hold("mac", "old-frame-c");
r = connect("phone");
check(r.dropped === 3 && r.got.length === 0, "phone's stale frames dropped on its reconnect: " + r.dropped);
hold("mac", "phone-hello-2");
r = connect("mac");
check(r.got.join() === "phone-hello-2", "Mac gets only the new hello: " + r.got);

// 3. Both directions at once: the Mac's frames held for the phone are kept for the phone,
//    while the phone's own stale frames are dropped.
hold("phone", "mac-hello"); hold("mac", "phone-stale");
r = connect("phone");
check(r.got.join() === "mac-hello" && r.dropped === 1, "phone gets the Mac's hello, its own stale frame dropped");
check(store.size === 0, "nothing left held");

// 4. Same-millisecond frames come out in order (the key's position tiebreaker).
for (let i = 0; i < 12; i++) hold("mac", "f" + i);
r = connect("mac");
check(r.got.join() === Array.from({ length: 12 }, (_, i) => "f" + i).join(), "order kept within one millisecond");
clock += 5;
hold("phone", "x1"); clock += 1; hold("phone", "x2");
r = connect("phone");
check(r.got.join() === "x1,x2", "order kept across milliseconds");

// 5. Same-millisecond deletion never causes a key collision.
hold("mac", "k0"); hold("mac", "k1");
const firstKey = [...store.keys()].sort()[0];
store.delete(firstKey);
hold("mac", "k2");
r = connect("mac");
check(r.got.join() === "k1,k2", "deleting an earlier same-ms entry does not overwrite newer entry: " + r.got);

// 6. Sides.
check(otherSide("mac") === "phone" && otherSide("phone") === "mac", "otherSide");

if (bad) { console.log(`held.mjs: ${bad} of ${checks} failed`); process.exit(1); }
console.log(`held.mjs: ${checks} checks passed (stale frames of a reconnecting side are dropped; frames held for it are kept, in order)`);
