#!/usr/bin/env python3
"""The 'Wi-Fi' between the Mac's and the phone's network namespaces: two TAP devices, every Ethernet frame carried
by this process, with packet loss, delay, jitter, duplication, a bandwidth cap and an off switch (the network lost).
The kernels on both ends run real TCP/UDP over it. Control: JSON datagrams on run/air.sock, e.g.
{"loss":0.02,"delay":40,"jitter":20,"dup":0.01,"mbit":50,"down":false} ; {"stats":1} answers with counters."""
import fcntl, heapq, json, os, random, select, socket, struct, sys, time
TUNSETIFF, IFF_TAP, IFF_NO_PI = 0x400454CA, 0x0002, 0x1000
def tap(name):
    fd = os.open("/dev/net/tun", os.O_RDWR)
    fcntl.ioctl(fd, TUNSETIFF, struct.pack("16sH", name.encode(), IFF_TAP | IFF_NO_PI))
    os.set_blocking(fd, False)
    return fd
names = sys.argv[1:3] or ["air-mac", "air-phone"]
ctl_path = sys.argv[3] if len(sys.argv) > 3 else "air.sock"
a, b = tap(names[0]), tap(names[1])
peer = {a: b, b: a}
try: os.unlink(ctl_path)
except FileNotFoundError: pass
ctl = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); ctl.bind(ctl_path); ctl.setblocking(False)
cfg = {"loss": 0.0, "delay": 0.0, "jitter": 0.0, "dup": 0.0, "mbit": 0.0, "down": False}
stats = {"frames": 0, "dropped": 0, "duplicated": 0, "bytes": 0}
q = []  # (due, seq, fd, frame)
seq = 0; busy_until = {a: 0.0, b: 0.0}
print(f"airlink: {names[0]} <-> {names[1]} ready", flush=True)
rnd = random.Random(int(os.environ.get("AIR_SEED", "7")))
while True:
    timeout = max(0.0, q[0][0] - time.monotonic()) if q else 0.5
    r, _, _ = select.select([a, b, ctl], [], [], timeout)
    now = time.monotonic()
    for fd in r:
        if fd is ctl:
            try:
                msg, addr = ctl.recvfrom(4096); c = json.loads(msg)
                if c.get("stats"):
                    if addr: ctl.sendto(json.dumps({**cfg, **stats}).encode(), addr)
                else:
                    cfg.update({k: v for k, v in c.items() if k in cfg}); print("airlink:", cfg, flush=True)
            except Exception as e: print("airlink ctl:", e, flush=True)
            continue
        for _ in range(64):
            try: fr = os.read(fd, 65536)
            except BlockingIOError: break
            stats["frames"] += 1
            if cfg["down"] or rnd.random() < cfg["loss"]: stats["dropped"] += 1; continue
            d = cfg["delay"] / 1000 + rnd.uniform(0, cfg["jitter"] / 1000)
            due = now + d
            if cfg["mbit"] > 0:   # serialization on a shared medium, per direction
                start = max(due, busy_until[fd]); due = start + len(fr) * 8 / (cfg["mbit"] * 1e6); busy_until[fd] = due
            seq += 1; heapq.heappush(q, (due, seq, peer[fd], fr))
            if rnd.random() < cfg["dup"]:
                stats["duplicated"] += 1; seq += 1; heapq.heappush(q, (due + 0.001, seq, peer[fd], fr))
    now = time.monotonic()
    while q and q[0][0] <= now:
        _, _, fd, fr = heapq.heappop(q)
        if cfg["down"]: stats["dropped"] += 1; continue
        try: os.write(fd, fr); stats["bytes"] += len(fr)
        except OSError: pass
