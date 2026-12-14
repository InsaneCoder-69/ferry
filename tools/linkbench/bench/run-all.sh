#!/bin/bash
# run-all.sh: every link on the bench, used the way a person would, as CI runs it. Needs root (network namespaces),
# build.sh and deps.sh first, Java 17+, Node 22 and python3. Prints PASS/FAIL lines; exits 1 if anything failed.
cd "$(dirname "$0")"; . ./env.sh
rm -rf "$R"; mkdir -p "$R"
failed=()
step() { echo; echo "== $*"; }
judge() {   # judge NAME FILE: passes when the phone said ALL PASSED and no FAIL line
  if grep -q 'ALL PASSED' "$2" && ! grep -q '^FAIL\|FAILED' "$2"; then echo "ok: $1"; else echo "FAILED: $1"; failed+=("$1"); fi; }
cleanup() { ./mac.sh stop; ./relay.sh stop; ./net.sh down; pkill -f ferry.PhoneSim 2>/dev/null; }
trap cleanup EXIT
./net.sh up && ./relay.sh start && ./mac.sh start ws://10.78.0.1:8787/

step "Pair the phone over Wi-Fi (both sides show the same number)"
timeout 60 ./phone.sh join 10.77.0.2 | tee "$R/t-join.out"; judge "pair" "$R/t-join.out"

step "Wi-Fi: devices, copy both ways, media, ring/media/battery of the Mac, 50 round trips, 5 MB each way"
timeout 180 ./phone.sh session wifi:10.77.0.2 keyring clip media macside echo:50 pushfile:5000000:262144 pull:5000000:262144 bye \
  | tee "$R/t-wifi.out"; judge "wifi" "$R/t-wifi.out"

step "Wi-Fi with 80 ms delay and 2% loss"
./net.sh air '{"delay":80,"loss":0.02}'
timeout 180 ./phone.sh session wifi:10.77.0.2 clip echo:20 pull:1000000:65536 bye | tee "$R/t-wifi-lossy.out"
./net.sh air '{"delay":0,"loss":0}'; judge "wifi with delay and loss" "$R/t-wifi-lossy.out"

step "Relay (far apart): devices, copy both ways, 20 round trips, 1 MB from the Mac"
for try in 1 2 3; do   # the Mac opens its relay room a moment after pairing
  timeout 120 ./phone.sh session relay:ws://10.78.0.1:8787/ keyring clip macside echo:20 pull:1000000:65536 bye > "$R/t-relay.out" 2>&1 && break; sleep 5
done; cat "$R/t-relay.out"; judge "relay" "$R/t-relay.out"

step "Cable: devices, copy both ways, media, 50 round trips, 5 MB each way"
timeout 180 ./usbbridge.py -- ./phone.sh session cable keyring clip media macside echo:50 pushfile:5000000:262144 pull:5000000:262144 bye \
  | tee "$R/t-cable.out"; judge "cable" "$R/t-cable.out"

step "Cable pulled out mid-session: the phone notices"
timeout 60 ./usbbridge.py --unplug-after 4 -- ./phone.sh session cable clip hold:1000 expect-end:10000 \
  | tee "$R/t-unplug.out"; judge "cable unplugged" "$R/t-unplug.out"
sleep 3

step "Bluetooth: the side channel's wire format at four MTU sizes, plus replay, reorder and tamper attempts"
python3 -I ./gatt.py | tee "$R/t-ble.out"; [ "${PIPESTATUS[0]}" = 0 ] && echo "ok: bluetooth" || { echo "FAILED: bluetooth"; failed+=(bluetooth); }

step "Switching between links mid-session"
./switch.sh | tee "$R/t-switch.out"
if grep -q 'FAIL' "$R/t-switch.out" || [ "$(grep -c 'PASS .*linked\|linked' "$R/t-switch.out")" -lt 4 ]; then echo "FAILED: switching"; failed+=(switching); else echo "ok: switching"; fi

echo
if [ ${#failed[@]} = 0 ]; then echo "BENCH: everything passed"; else echo "BENCH: failed: ${failed[*]}"; exit 1; fi
