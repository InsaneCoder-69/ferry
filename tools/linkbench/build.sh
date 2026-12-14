#!/bin/bash
# build.sh: builds both sides of the bench from this checkout. The Mac side (MacSim, BleSim, LinkHarness) is the
# repo's own LinkCore built for Linux with the stand-ins in shims/; the phone side (PhoneSim, BleSimPhone) is the
# repo's own android/src with the stand-ins in phone/. Needs Swift 6 and JDK 17 or newer.
# LINKBENCH_DOCKER=<image> builds the Swift side in that container (for example swift:6.0-noble) instead.
set -euo pipefail
cd "$(dirname "$0")"; . bench/env.sh
./gen.sh
if [ -n "${LINKBENCH_DOCKER:-}" ]; then
  M=(-v "$REPO:$REPO" -v "$WORK:$WORK")
  [ -n "${LINKBENCH_SWIFT_CRYPTO:-}" ] && M+=(-v "$(dirname "$LINKBENCH_SWIFT_CRYPTO"):$(dirname "$LINKBENCH_SWIFT_CRYPTO")")
  SW=(docker run --rm "${M[@]}" -w "$PKG" "$LINKBENCH_DOCKER" swift)
else SW=(swift); fi
for p in MacSim BleSim LinkHarness; do (cd "$PKG" && "${SW[@]}" build --product $p -Xswiftc -static-stdlib 2>&1 | grep -E 'error:|Build of|Compiling.*error' || true); done
for p in MacSim BleSim LinkHarness; do [ -x "$PKG/.build/debug/$p" ] || { echo "build: $p missing" >&2; exit 1; }; done
rm -rf "$PHONE_OUT"; mkdir -p "$PHONE_OUT"
javac --release 17 -nowarn -Xlint:none -sourcepath "$LB/phone:$REPO/android/src:$REPO/android/test-e2e" -d "$PHONE_OUT" \
  "$LB"/phone/io/github/ferry_mtp/ferry/{PhoneSim,BleSimPhone}.java
echo "bench built"
