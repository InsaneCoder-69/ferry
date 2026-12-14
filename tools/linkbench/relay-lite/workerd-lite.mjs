// workerd-lite: a small stand-in for Cloudflare's Workers runtime, enough to run Ferry's relay (relay/src/index.ts)
// unchanged with `node --experimental-strip-types`. It provides what the relay uses: WebSocketPair and 101 responses,
// Durable Objects (one instance per name, events run one at a time, storage, alarms, hibernatable WebSockets with tags
// and the ping/pong auto-response), and an outbound fetch that records UnifiedPush wakes instead of sending them.
//   node --experimental-strip-types workerd-lite.mjs <worker.ts> <host> <port> <run dir>
// Bench only. Differences from Cloudflare are listed in README.md next to this file.
import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import v8 from "node:v8";

const [, , workerPath, HOST, PORT, RUN] = process.argv;
const log = (s) => fs.appendFileSync(path.join(RUN, "relay.log"), `${new Date().toISOString()} ${s}\n`);
console.log = (...a) => log(a.join(" "));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---- Response that can carry status 101 and a webSocket -------------------------------------------------------
const BaseResponse = globalThis.Response;
class Response extends BaseResponse {
  constructor(body, init = {}) {
    if (init && init.status === 101) { super(null, { ...init, status: 200 }); this._ws = init.webSocket; this._s = 101; }
    else super(body, init);
  }
  get status() { return this._s ?? super.status; }
  get webSocket() { return this._ws ?? null; }
}
globalThis.Response = Response;

// ---- WebSocketPair --------------------------------------------------------------------------------------------
class BenchSocket {
  constructor() { this.readyState = 1; this.peer = null; this.onMessageFromPeer = null; this.onClosedByPeer = null; this.queue = []; }
  send(data) {
    if (this.readyState !== 1) throw new Error("WebSocket is closed");
    const d = typeof data === "string" ? data : data instanceof ArrayBuffer ? data.slice(0) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength).slice().buffer;
    this.peer.deliver(d);
  }
  deliver(d) { if (this.onMessageFromPeer) this.onMessageFromPeer(d); else this.queue.push(d); }
  close(code = 1000, reason = "") {
    if (this.readyState >= 2) return;
    this.readyState = 3;
    if (this.peer.readyState < 2) { this.peer.readyState = 3; this.peer.closedBy(code, reason); }
  }
  closedBy(code, reason) { if (this.onClosedByPeer) this.onClosedByPeer(code, reason); else this.pendingClose = [code, reason]; }
}
globalThis.WebSocketPair = class { constructor() { const a = new BenchSocket(), b = new BenchSocket(); a.peer = b; b.peer = a; this[0] = a; this[1] = b; } };
globalThis.WebSocketRequestResponsePair = class { constructor(req, res) { this.request = req; this.response = res; } };
if (!globalThis.WebSocket) globalThis.WebSocket = { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 };

// ---- Durable Objects ------------------------------------------------------------------------------------------
const STORE_FILE = path.join(RUN, "relay-storage.bin");
const saved = fs.existsSync(STORE_FILE) ? v8.deserialize(fs.readFileSync(STORE_FILE)) : {};
const objects = new Map(); // "Class:name" -> { obj, state }
function persist() { const out = {}; for (const [k, o] of objects) out[k] = o.state.storage._map; fs.writeFileSync(STORE_FILE, v8.serialize(out)); }

class Storage {
  constructor(map, owner) { this._map = map; this._owner = owner; this._alarm = null; this._timer = null; }
  async get(k) {
    if (Array.isArray(k)) { const m = new Map(); for (const x of k) if (this._map.has(x)) m.set(x, structuredClone(this._map.get(x))); return m; }
    return this._map.has(k) ? structuredClone(this._map.get(k)) : undefined;
  }
  async put(k, v) { if (typeof k === "object") { for (const [a, b] of Object.entries(k)) this._map.set(a, structuredClone(b)); } else this._map.set(k, structuredClone(v)); persistSoon(); }
  async delete(k) { if (Array.isArray(k)) { let n = 0; for (const x of k) if (this._map.delete(x)) n++; persistSoon(); return n; } const r = this._map.delete(k); persistSoon(); return r; }
  async list(o = {}) {
    let keys = [...this._map.keys()].filter((k) => !o.prefix || k.startsWith(o.prefix)).sort();
    if (o.start) keys = keys.filter((k) => k >= o.start);
    if (o.end) keys = keys.filter((k) => k < o.end);
    if (o.reverse) keys.reverse();
    if (o.limit) keys = keys.slice(0, o.limit);
    return new Map(keys.map((k) => [k, structuredClone(this._map.get(k))]));
  }
  async getAlarm() { return this._alarm; }
  async setAlarm(t) {
    const ms = t instanceof Date ? t.getTime() : Number(t);
    this._alarm = ms; clearTimeout(this._timer);
    this._timer = setTimeout(() => { this._alarm = null; this._owner.run("alarm", () => this._owner.obj.alarm?.()); }, Math.max(0, ms - Date.now()));
  }
  async deleteAlarm() { this._alarm = null; clearTimeout(this._timer); }
}
let persistTimer = null;
function persistSoon() { if (!persistTimer) persistTimer = setTimeout(() => { persistTimer = null; persist(); }, 200); }

class State {
  constructor(owner, key) {
    this.owner = owner; this.id = { toString: () => key, name: key };
    this.storage = new Storage(saved[key] ?? new Map(), owner);
    this.sockets = []; // { ws, tags }
    this.auto = null;
  }
  acceptWebSocket(ws, tags = []) {
    this.sockets.push({ ws, tags });
    ws.onMessageFromPeer = (d) => {
      if (this.auto && typeof d === "string" && d === this.auto.request) { try { ws.send(this.auto.response); } catch { } return; }
      this.owner.run("webSocketMessage", () => this.owner.obj.webSocketMessage?.(ws, d));
    };
    ws.onClosedByPeer = (code, reason) => this.owner.run("webSocketClose", async () => {
      await this.owner.obj.webSocketClose?.(ws, code, reason, code !== 1006);
      this.sockets = this.sockets.filter((s) => s.ws !== ws);
    });
    for (const d of ws.queue.splice(0)) ws.onMessageFromPeer(d);
    if (ws.pendingClose) ws.onClosedByPeer(...ws.pendingClose);
  }
  getWebSockets(tag) { this.sockets = this.sockets.filter((s) => s.ws.readyState < 3 || s.ws === undefined); return this.sockets.filter((s) => tag === undefined || s.tags.includes(tag)).map((s) => s.ws); }
  getTags(ws) { return this.sockets.find((s) => s.ws === ws)?.tags ?? []; }
  setWebSocketAutoResponse(p) { this.auto = p; }
  blockConcurrencyWhile(f) { return f(); }
  waitUntil() { }
}

class Owner {
  constructor(Cls, key, env) { this.chain = Promise.resolve(); this.state = new State(this, key); this.obj = new Cls(this.state, env); }
  run(what, f) {
    const p = this.chain.then(f);
    this.chain = p.then(() => { }, (e) => log(`do ${what} threw: ${e?.stack ?? e}`));
    return p;
  }
}
function namespace(name, getCls, env) {
  return {
    idFromName: (n) => ({ name: `${name}:${n}`, toString() { return this.name; } }),
    get: (id) => ({
      fetch: (input, init) => {
        const key = id.name;
        if (!objects.has(key)) objects.set(key, new Owner(getCls(), key, env));
        const o = objects.get(key);
        const req = input instanceof Request && !init ? input : new Request(input, init);
        return o.run("fetch", () => o.obj.fetch(req));
      },
    }),
  };
}

// ---- outbound fetch: UnifiedPush wakes are recorded, nothing leaves the bench ---------------------------------------
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = String(input instanceof Request ? input.url : input);
  if (url.startsWith("https://push.bench.example/")) {
    const status = Number(fs.existsSync(path.join(RUN, "push-status")) ? fs.readFileSync(path.join(RUN, "push-status"), "utf8") : 201);
    fs.appendFileSync(path.join(RUN, "wakes.log"), `${Date.now()} ${url} ${status}\n`);
    log(`bench: wake POST ${url} -> ${status}`);
    return new BaseResponse(null, { status });
  }
  log(`bench: outbound fetch to ${url.split("/")[2]} refused`);
  throw new Error("no network in the bench");
};

// ---- load the Worker --------------------------------------------------------------------------------------------
const mod = await import(path.resolve(workerPath));
const env = {};
env.ROOMS = namespace("Room", () => mod.Room, env);
env.METER = namespace("Meter", () => mod.Meter, env);
// Seed the account meter (to test the free-tier shedding): BENCH_METER_UNITS units used today.
if (process.env.BENCH_METER_UNITS) {
  const key = "Meter:meter";
  const m = saved[key] ?? new Map();
  m.set("m", { day: Math.floor(Date.now() / 86_400_000), units: Number(process.env.BENCH_METER_UNITS), rooms: 0 });
  saved[key] = m;
}

// ---- HTTP and WebSocket front end ------------------------------------------------------------------------------
function toRequest(req, body) {
  const h = new Headers();
  for (const [k, v] of Object.entries(req.headers)) h.set(k, Array.isArray(v) ? v.join(", ") : v);
  const init = { method: req.method, headers: h };
  if (body && body.length && req.method !== "GET" && req.method !== "HEAD") init.body = body;
  return new Request(`http://${req.headers.host ?? "relay"}${req.url}`, init);
}
async function rawReply(socket, r) {
  const body = Buffer.from(await r.arrayBuffer());
  socket.end(`HTTP/1.1 ${r.status} X\r\ncontent-length: ${body.length}\r\nconnection: close\r\n\r\n` + body.toString("latin1"), "latin1");
}
const server = http.createServer(async (req, res) => {
  const chunks = []; for await (const c of req) chunks.push(c);
  try {
    const r = await mod.default.fetch(toRequest(req, Buffer.concat(chunks)), env);
    res.writeHead(r.status, Object.fromEntries(r.headers)); res.end(Buffer.from(await r.arrayBuffer()));
  } catch (e) { log(`worker threw: ${e?.stack ?? e}`); res.writeHead(500); res.end(); }
});
server.on("upgrade", async (req, socket) => {
  socket.setNoDelay(true);
  let r;
  try { r = await mod.default.fetch(toRequest(req), env); }
  catch (e) { log(`worker threw: ${e?.stack ?? e}`); socket.destroy(); return; }
  if (r.status !== 101 || !r.webSocket) { await rawReply(socket, r); return; }
  const accept = crypto.createHash("sha1").update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  bindClient(r.webSocket, socket);
});

function frame(op, payload, code) {
  let p = payload;
  if (op === 8) { const r = Buffer.from(payload ?? "", "utf8").subarray(0, 123); p = Buffer.alloc(2 + r.length); p.writeUInt16BE(code ?? 1000); r.copy(p, 2); }
  const n = p.length;
  const head = n < 126 ? Buffer.from([0x80 | op, n]) : n < 65536 ? Buffer.from([0x80 | op, 126, n >> 8, n & 255]) : (() => { const b = Buffer.alloc(10); b[0] = 0x80 | op; b[1] = 127; b.writeBigUInt64BE(BigInt(n), 2); return b; })();
  return Buffer.concat([head, p]);
}
function bindClient(ws, socket) {
  let closed = false;
  ws.onMessageFromPeer = (d) => { if (!socket.destroyed) socket.write(typeof d === "string" ? frame(1, Buffer.from(d, "utf8")) : frame(2, Buffer.from(d))); };
  ws.onClosedByPeer = (code, reason) => { if (!closed) { closed = true; socket.end(frame(8, reason, code)); } };
  for (const d of ws.queue.splice(0)) ws.onMessageFromPeer(d);
  if (ws.pendingClose) ws.onClosedByPeer(...ws.pendingClose);
  let buf = Buffer.alloc(0), parts = [], partOp = 0;
  const gone = (code, reason) => { if (closed) return; closed = true; if (ws.readyState < 2) { ws.readyState = 3; ws.peer.readyState = 3; ws.peer.closedBy(code, reason); } };
  socket.on("data", (c) => {
    buf = Buffer.concat([buf, c]);
    while (buf.length >= 2) {
      const fin = buf[0] & 0x80, op = buf[0] & 15, masked = buf[1] & 0x80; let n = buf[1] & 127, o = 2;
      if (n === 126) { if (buf.length < 4) return; n = buf.readUInt16BE(2); o = 4; } else if (n === 127) { if (buf.length < 10) return; n = Number(buf.readBigUInt64BE(2)); o = 10; }
      if (!masked) { log("bench: unmasked client frame"); socket.destroy(); gone(1002, "protocol"); return; }
      if (buf.length < o + 4 + n) return;
      const mask = buf.subarray(o, o + 4), p = Buffer.from(buf.subarray(o + 4, o + 4 + n));
      for (let i = 0; i < p.length; i++) p[i] ^= mask[i & 3];
      buf = buf.subarray(o + 4 + n);
      if (op === 8) { const code = p.length >= 2 ? p.readUInt16BE(0) : 1005; if (!socket.destroyed) socket.end(frame(8, "", code === 1005 ? 1000 : code)); gone(code, p.subarray(2).toString()); return; }
      if (op === 9) { socket.write(frame(10, p)); continue; }
      if (op === 10) continue;
      if (op !== 0) { partOp = op; parts = []; }
      parts.push(p);
      if (fin) {
        const all = Buffer.concat(parts); parts = [];
        if (ws.readyState === 1) ws.send(partOp === 1 ? all.toString("utf8") : all.buffer.slice(all.byteOffset, all.byteOffset + all.length));
      }
    }
  });
  socket.on("end", () => { gone(1006, ""); socket.destroy(); });   // the client went away without a close frame (killed, cut)
  socket.on("close", () => gone(1006, ""));
  socket.on("error", () => gone(1006, ""));
}
server.listen(Number(PORT), HOST, () => log(`workerd-lite: ${path.basename(workerPath)} on ${HOST}:${PORT}`));
process.on("SIGTERM", () => { persist(); process.exit(0); });
