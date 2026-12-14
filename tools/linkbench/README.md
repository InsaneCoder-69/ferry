# Link bench (Linux)

Puts the Mac's real link code (`Sources/LinkCore`, built for Linux) and the phone's real link code (`android/src`)
on two sides of Wi-Fi, relay, cable and Bluetooth stand-ins, so every way Ferry links can be used end to end without
a Mac or a phone. CI runs it on every push (`.github/workflows/ci.yml`, job `link-bench`).

## Run it

Needs Linux, root (network namespaces), Swift 6 (or Docker), JDK 17+, Node 22, python3, a C compiler and libssl-dev.

    tools/linkbench/deps.sh                                   # libcurl with WebSockets, once
    LINKBENCH_DOCKER=swift:6.0-noble tools/linkbench/build.sh # or plain build.sh with Swift installed
    sudo env "PATH=$PATH" tools/linkbench/bench/run-all.sh    # every link; exits 1 if anything failed

`LINKBENCH_WORK` moves the build and run files (default `tools/linkbench/.work`); `LINKBENCH_SWIFT_CRYPTO` points
at a local swift-crypto checkout for machines without GitHub access.

## What each piece is

- `gen.sh`: a Swift package from `Sources/LinkCore` and the harness tests, with Apple-only pieces swapped for the
  stand-ins in `shims/` (CryptoKit on swift-crypto, a small Network framework on sockets).
- `shims/MacSim`: a Mac without the windows: LinkController's session, the Wi-Fi listener, relay rooms and the
  cable (`UsbStandIn.swift` stands in for the USB accessory). `shims/BleSim`: the Bluetooth wire format, driven
  over stdin and stdout.
- `phone/`: `PhoneSim.java` (a phone without the screen: pair, link, copy, media, send and pull files) and
  `BleSimPhone.java`, with stand-ins for `ParcelFileDescriptor` and `org.json`.
- `relay-lite/`: a small runtime for the real relay Worker (`relay/src`), in place of wrangler.
- `bench/net.sh`: Mac, phone and cloud network namespaces; `bench/airlink.py` carries the Wi-Fi and can add delay
  and loss or drop it. `bench/usbbridge.py` is the cable, with USB's rules (512-byte packets, a short packet ends a
  transfer, nothing moves without a reader); it can unplug, kill the phone app or reopen the Mac side.
  `bench/gatt.py` is the Bluetooth connection, and also plays an attacker. `bench/switch.sh` moves between links.

## What it can't show

Real radios and USB hardware, Bonjour, Android's network and Bluetooth services, the Mac windows and the phone's
screen. The `android-emulator` CI job covers the phone's screens on an emulator (`android/ci/emulator-smoke.sh`).

Known bench-only flake: on Linux the Mac side's relay socket is swift-corelibs-foundation's URLSessionWebSocketTask on
libcurl, which ends a session on libcurl error 81 (CURLE_AGAIN, "socket not ready") during a large send about once in
15 relay runs, for the GitHub version and the branch alike. A real Mac uses Apple's own WebSocket stack, not libcurl.
Run the relay step again if it fails that way (the Mac's log says "libcurl.Easy error 81").
