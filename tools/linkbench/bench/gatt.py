#!/usr/bin/env python3
"""The bench's Bluetooth LE link: the phone's Java BleWire on one side, the Mac's Swift BleWire on the other, and this
script as the GATT connection between them (writes phone -> Mac, notifications Mac -> phone, in order, each value
at most MTU - 3 bytes as ATT allows). It also plays the attacker who records, replays, reorders and tampers."""
import json, os, queue, subprocess, sys, threading, time

MAC_BIN = os.environ["LINKBENCH_PKG"] + "/.build/debug/BleSim"
PHONE = ["java", "-cp", os.environ["LINKBENCH_PHONE_OUT"], "io.github.ferry_mtp.ferry.BleSimPhone"]
checks = fails = 0

def check(ok, what):
    global checks, fails
    checks += 1
    if not ok: fails += 1
    print(("PASS " if ok else "FAIL ") + what, flush=True)

class Side:
    def __init__(self, name, cmd, lt, mtu):
        env = dict(os.environ, BLE_LT=lt.hex(), BLE_MTU=str(mtu))
        self.name, self.q = name, queue.Queue()
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, text=True, bufsize=1)
        threading.Thread(target=self._read, daemon=True).start()
    def _read(self):
        for line in self.p.stdout:
            if not line.startswith("Picked up"): self.q.put(line.rstrip("\n"))
    def put(self, line): self.p.stdin.write(line + "\n"); self.p.stdin.flush()
    def lines(self, wait=0.4, want=None):
        """Everything it says until it goes quiet (or until a line starting with `want`)."""
        out, end = [], time.time() + 10
        while time.time() < end:
            try: l = self.q.get(timeout=wait if (out and want is None) else 10)
            except queue.Empty: break
            out.append(l)
            if want and l.startswith(want): break
        return out
    def close(self):
        self.p.stdin.close(); self.p.wait(5)

class Gatt:
    def __init__(self, mtu, lt_phone, lt_mac=None):
        self.mtu = mtu
        self.phone = Side("phone", PHONE, lt_phone, mtu)
        self.mac = Side("mac", [MAC_BIN], lt_mac or lt_phone, mtu)
        hello = self.phone.lines(want="P ")
        self.forward(self.phone, self.mac, [h for h in hello if h.startswith("P ")])
        mh = self.mac.lines(want="P ")
        self.forward(self.mac, self.phone, [h for h in mh if h.startswith("P ")])
        self.phone.lines(wait=0.3)
        self.ok = all(l.startswith("P ") for l in hello + mh) and len(hello) == len(mh) == 1
    def forward(self, a, b, packets):
        for p in packets:
            n = len(p) // 2 - 1
            if n > self.mtu - 3: check(False, "a %d-byte value doesn't fit a %d-byte MTU" % (n, self.mtu))
            b.put(p)
    def send(self, frm, msg):
        """frm seals msg; its packets cross; returns (packets, what the other side said)."""
        a, b = (self.phone, self.mac) if frm == "phone" else (self.mac, self.phone)
        a.put("SEND " + msg)
        out = a.lines()
        pk = [l for l in out if l.startswith("P ")]
        if any(l == "SEALREFUSED" for l in out): return pk, ["SEALREFUSED"]
        self.forward(a, b, pk)
        return pk, b.lines()
    def close(self):
        self.phone.close(); self.mac.close()

def got(said, msg): return said == ["GOT " + msg]
def refused(said): return len(said) >= 1 and all(s.startswith("REFUSED") for s in said)

def js(**k): return json.dumps(k, ensure_ascii=False, separators=(",", ":"))
def padded(t, total, **k):
    m = js(t=t, text="", **k); return js(t=t, text="x" * (total - len(m.encode())), **k)

LT = os.urandom(32)
print("== Same IDs on both sides (beacon service, write and notify characteristics, want token)")
g = Gatt(185, LT)
for slot in (0, 1, 29_480_000, 1 << 40):
    g.phone.put("IDS %d" % slot); g.mac.put("IDS %d" % slot)
    a, b = g.phone.lines(want="IDS")[-1], g.mac.lines(want="IDS")[-1]
    check(a == b, "slot %d: phone and Mac derive %s" % (slot, "the same 4 IDs" if a == b else "different IDs: %s / %s" % (a, b)))
g.close()

for mtu in (23, 185, 247, 517):
    print("== MTU %d" % mtu)
    g = Gatt(mtu, LT)
    check(g.ok, "both hellos crossed (phone first)")
    tests = [
        ("phone", js(t="clip", text="hello from the phone")),
        ("mac", js(t="wake")),
        ("mac", js(t="ring")),
        ("phone", js(t="mac_ring")),
        ("mac", js(t="mac_ring_state", on=True)),
        ("phone", js(t="mac_ring_stop")),
        ("mac", js(t="mac_battery", pct=54, charging=True)),
        ("phone", js(t="notif", key="0|com.whatsapp|12|null|10123", app="WhatsApp", title="Café ☕ 日本語 🎉")),
        ("phone", padded("clip", 4096)),
        ("mac", padded("clip", 4096)),
    ]
    for frm, m in tests:
        pk, said = g.send(frm, m)
        check(got(said, m), "%s -> %s: %d-byte %s in %d packets" % (frm, "Mac" if frm == "phone" else "phone", len(m.encode()), json.loads(m)["t"], len(pk)))
    for frm in ("phone", "mac"):
        pk, said = g.send(frm, padded("clip", 4097))
        check(said == ["SEALREFUSED"] and not pk, "%s refuses to send a 4097-byte message" % frm)
    ok = True
    for i in range(30):
        frm = "phone" if i % 3 else "mac"; m = js(t="clip", text="n%d" % i)
        ok &= got(g.send(frm, m)[1], m)
    check(ok, "30 more messages both ways stay in step")
    g.close()

print("== Attacks (MTU 185)")
g = Gatt(185, LT)
m1 = js(t="clip", text="one"); pk1, said = g.send("phone", m1); check(got(said, m1), "a message goes through")
g.forward(g.phone, g.mac, pk1); check(refused(g.mac.lines()), "the same packets sent again (replay) are refused")
m2 = js(t="clip", text="two"); check(got(g.send("phone", m2)[1], m2), "the next real message still opens after the replay")
g.phone.put("SEND " + js(t="clip", text="three")); a = [l for l in g.phone.lines() if l.startswith("P ")]
g.phone.put("SEND " + js(t="clip", text="four")); b = [l for l in g.phone.lines() if l.startswith("P ")]
g.forward(g.phone, g.mac, b); s1 = g.mac.lines()
g.forward(g.phone, g.mac, a); s2 = g.mac.lines()
check(refused(s1), "a message that skips ahead (reordered) is refused")
check(got(s2, js(t="clip", text="three")), "the one it skipped still opens when it arrives")
g.phone.put("SEND " + padded("clip", 600)); pk = [l for l in g.phone.lines() if l.startswith("P ")]
bad = list(pk); x = bad[1]; bad[1] = x[:10] + ("0" if x[10] != "0" else "1") + x[11:]
g.forward(g.phone, g.mac, bad); check(refused(g.mac.lines()), "a message with one byte changed is refused")
for name, pk in (("an unknown packet kind", ["P 09aabb"]), ("a continuation with no start", ["P 03aabbcc"]),
                 ("a message announced over 4124 bytes", ["P 02ffff00"]), ("a message announced under 28 bytes", ["P 020005aabb"])):
    g.forward(g.phone, g.mac, pk); check(refused(g.mac.lines()), name + " is refused")
m5 = js(t="clip", text="after the junk")
said = g.send("phone", m5)[1]
check(refused(said), "after a lost message the next one is refused too (strict order: this connection is over)")
old = pk1
g.close()
g = Gatt(185, LT)
g.forward(g.phone, g.mac, old); check(refused(g.mac.lines()), "a message recorded on an earlier connection is refused on a new one")
m6 = js(t="clip", text="fresh"); s6 = g.send("phone", m6)[1]; check(got(s6, m6), "the new connection works %s" % s6)
g.close()
g = Gatt(185, LT, lt_mac=os.urandom(32))
m7 = js(t="clip", text="wrong key"); check(refused(g.send("phone", m7)[1]), "a Mac with another pairing can't open the phone's messages")
m8 = js(t="wake"); check(refused(g.send("mac", m8)[1]), "and the phone can't open that Mac's")
g.close()
print("%d checks, %d failed" % (checks, fails))
sys.exit(1 if fails else 0)
