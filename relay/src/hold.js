// Held frames (P3.2, P3.4): pure key logic, shared by src/index.ts and relay/test/held.mjs (plain `node`).
// A frame for an absent side is stored under "q:<to>:<time>:<n>" until that side connects or 60 s pass.

export const SIDES = ["mac", "phone"];

export function otherSide(side) {
  return side === "mac" ? "phone" : "mac";
}

/** Storage key for a frame held for `to`. Keys sort in arrival order (time, then position in the queue). */
export function holdKey(to, nowMs, position) {
  return `q:${to}:${String(nowMs).padStart(15, "0")}:${String(position).padStart(4, "0")}`;
}

/**
 * What to do with the held frames when `side` opens a new socket (keys: every held key in the room).
 * - drop: frames held for the other side that `side` sent on its old socket. They are the tail of a session that has
 *   ended, and fed ahead of a new hello they would break the next handshake.
 * - flush: frames held for `side` (for example the other side's hello), oldest first; delete them after sending.
 */
export function onConnect(side, keys) {
  const mine = `q:${side}:`, theirs = `q:${otherSide(side)}:`;
  return {
    drop: keys.filter((k) => k.startsWith(theirs)),
    flush: keys.filter((k) => k.startsWith(mine)).sort(),
  };
}
