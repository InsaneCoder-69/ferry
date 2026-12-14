#!/usr/bin/env python3
"""The bench's USB cable between the Mac (MacSim's UsbAoa stand-in) and the phone (Ferry's Link.openUsb).

usbbridge.py [--unplug-after S] [--kill-phone-at S] [--mac-reopen-at S] -- PHONE-CMD... [++ PHONE-CMD...]...

Both ends are SOCK_SEQPACKET sockets, so every write() is one bulk transfer, and the bridge applies the USB rules
that Ferry's framing has to live with:
  phone -> Mac: the Mac's bulk read (2 MiB + 64 KB) ends only on a short packet. A write whose length is a whole
                number of 512-byte packets does not end it: those bytes wait for the next write.
  Mac -> phone: Android's accessory read ends on a short packet or after 16 KB, so the phone gets 16 KB pieces and
                the rest only once the Mac's transfer ended on a short packet.
While the cable stays in, bytes in flight belong to the cable, not to a reader: when the phone app opens the
accessory again (the next "++" command, as LinkService.retryUsb does) or the Mac app opens it again
(--mac-reopen-at), the new reader gets whatever the old one left. That is where stale bytes come from.
Unplugging (--unplug-after, the file run/usb-unplug, or the last phone command ending) closes both ends.
"""
import os, select, signal, socket, subprocess, sys, time

RUN = os.environ["BENCH_DIR"]
PKT, PHONE_READ, MAC_READ = 512, 16384, (2 << 20) + (1 << 16)
BIG = 8 << 20
T0 = time.time()

def log(*a):
    print("CABLE  %6.2fs" % (time.time() - T0), *a, flush=True)

def big(s):
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, BIG); s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, BIG)
    return s

class Cable:
    def __init__(self, cmds):
        self.cmds, self.mac_path = cmds, os.path.join(RUN, "usb-mac.sock")
        self.to_mac, self.to_phone = bytearray(), bytearray()
        self.n_up = self.n_down = 0
        self.mac = self.ph = self.child = self.lst = None

    def open_mac(self):
        """The Mac app (re)opens the accessory: a new socket file (new inode) that MacSim's cable thread picks up."""
        if self.lst:
            self.lst.close()
        try: os.unlink(self.mac_path)
        except FileNotFoundError: pass
        self.lst = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.lst.bind(self.mac_path); self.lst.listen(1); os.chmod(self.mac_path, 0o777)
        self.lst.settimeout(10)
        self.mac, _ = self.lst.accept(); big(self.mac)
        log("Mac opened the accessory")

    def open_phone(self):
        """The phone app opens the accessory: a new fd for the next phone command."""
        cmd = self.cmds.pop(0)
        self.ph, child_end = [big(s) for s in socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)]
        with open(os.path.join(RUN, "usb-phone.path"), "w") as f: f.write("fd:3\n")
        self.child = subprocess.Popen(cmd, pass_fds=(3,), preexec_fn=lambda: os.dup2(child_end.fileno(), 3))
        child_end.close()
        log("phone app opened the accessory%s" % (" (%d bytes from before wait for it)" % len(self.to_phone) if self.to_phone else ""))
        self.flush_down(force_short=False)

    def flush_down(self, force_short):
        while len(self.to_phone) >= PHONE_READ:
            self.ph.send(bytes(self.to_phone[:PHONE_READ])); del self.to_phone[:PHONE_READ]; self.n_down += 1
        if force_short and self.to_phone:
            self.ph.send(bytes(self.to_phone)); self.to_phone.clear(); self.n_down += 1

    def run(self, unplug_after, kill_at, reopen_at):
        log("plugged in")
        self.open_mac(); self.open_phone()
        ended_short = True     # did the Mac's last transfer end on a short packet (so a new reader may get the rest)?
        why = None
        while why is None:
            # Mac -> phone moves only while a phone app reads the accessory: with none, the Mac's bulk out waits.
            mac_r = self.mac if (self.mac and self.ph and len(self.to_phone) < PHONE_READ) else None
            socks = [s for s in (self.ph, mac_r) if s] + ([self.lst] if self.mac is None else [])
            r, _, _ = select.select(socks, [], [], 0.05)
            if self.mac is None and self.lst in r:
                self.mac, _ = self.lst.accept(); big(self.mac)
                log("Mac opened the accessory again")
                if self.to_mac:
                    self.mac.send(bytes(self.to_mac)); self.to_mac.clear(); self.n_up += 1
            if self.ph in r:
                m = self.ph.recv(BIG)
                if m:
                    self.to_mac += m
                    if os.environ.get("BRIDGE_DEBUG"): log("phone wrote %d" % len(m))
                    if self.mac and (len(m) % PKT or len(self.to_mac) >= MAC_READ):
                        while self.to_mac:
                            part = bytes(self.to_mac[:MAC_READ]); del self.to_mac[:MAC_READ]
                            self.mac.send(part); self.n_up += 1
            if mac_r and mac_r in r:
                m = self.mac.recv(BIG)
                if not m:
                    log("Mac closed the accessory (cable still in)"); self.mac.close(); self.mac = None
                else:
                    self.to_phone += m; ended_short = bool(len(m) % PKT)
                    if os.environ.get("BRIDGE_DEBUG"): log("Mac wrote %d (pending %d, phone reader %s)" % (len(m), len(self.to_phone), bool(self.ph)))
                    if self.ph: self.flush_down(force_short=ended_short)
            if self.child and self.child.poll() is not None:
                log("phone app's link ended (exit %d)" % self.child.returncode)
                self.rc = self.child.returncode
                self.ph.close(); self.ph = None; self.child = None
                if not self.cmds: why = "phone app finished"
                else:
                    time.sleep(0.7)      # LinkService.retryUsb runs 700 ms after the link went down
                    self.open_phone()
            t = time.time() - T0
            if kill_at is not None and t >= kill_at and self.child:
                log("phone app killed mid-session"); self.child.kill(); kill_at = None
            if reopen_at is not None and t >= reopen_at and self.mac:
                reopen_at = None
                log("Mac app reopens the accessory")
                self.mac.shutdown(socket.SHUT_RDWR); self.mac.close(); self.mac = None
                self.open_mac()
            if why is None and (os.path.exists(os.path.join(RUN, "usb-unplug")) or (unplug_after is not None and t >= unplug_after)):
                why = "cable pulled"
        log("unplugged: %s; %d transfers to the Mac, %d reads on the phone" % (why, self.n_up, self.n_down))
        stuck = 0
        if self.to_mac and why != "cable pulled": log("STUCK: %d bytes from the phone never ended a transfer" % len(self.to_mac)); stuck = 1
        for s in (self.ph, self.mac, self.lst):
            if s:
                try: s.shutdown(socket.SHUT_RDWR)
                except OSError: pass
                s.close()
        os.unlink(self.mac_path)
        rc = self.child.wait() if self.child else getattr(self, "rc", 0)
        while self.cmds: log("not run: " + " ".join(self.cmds.pop(0)))
        return 3 if stuck else rc

def main():
    a = sys.argv[1:]
    opts = {"--unplug-after": None, "--kill-phone-at": None, "--mac-reopen-at": None}
    while a and a[0] in opts:
        opts[a[0]] = float(a[1]); a = a[2:]
    assert a[:1] == ["--"], __doc__
    cmds, cur = [], []
    for x in a[1:]:
        if x == "++": cmds.append(cur); cur = []
        else: cur.append(x)
    cmds.append(cur)
    try: os.unlink(os.path.join(RUN, "usb-unplug"))
    except FileNotFoundError: pass
    sys.exit(Cable(cmds).run(opts["--unplug-after"], opts["--kill-phone-at"], opts["--mac-reopen-at"]))

main()
