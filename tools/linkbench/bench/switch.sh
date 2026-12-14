#!/bin/bash
# switch.sh: one phone moving between Ferry's links mid-session, on the bench (Wi-Fi, cable, relay).
# The moves are made by this script (the app's own switching logic needs Android and AppKit); what runs is Ferry's
# link code on both sides meeting a link that appears or disappears under it.
cd "$(dirname "$0")"; . ./env.sh
t0=$(date +%s.%N); ts() { printf "SWITCH %6.1fs %s\n" "$(echo "$(date +%s.%N) - $t0" | bc)" "$*"; }
mark() { echo "$(grep -c '' $R/mac.log)"; }
since() { tail -n +$(( $1 + 1 )) $R/mac.log | grep -v 'no version' | grep -E "$2"; }

ts "1. Wi-Fi session up, then the cable is plugged in"
./phone.sh session wifi:10.77.0.2 clip hold:60000 > $R/s1.out 2>&1 & W=$!
sleep 3; m=$(mark)
timeout 60 ./usbbridge.py -- ./phone.sh session cable clip echo:20 pull:2000000:262144 hold:2000 bye > $R/s2.out 2>&1
sleep 1
grep -E 'PASS cable: linked|ALL|FAIL' $R/s2.out | sed 's/^/   cable: /'
grep -E 'session ended' $R/s1.out | sed 's/^/   wifi:  /'
since $m 'closing the older|replaced' | sed 's/^/   mac:   /'
wait $W 2>/dev/null

ts "2. Cable pulled: back on Wi-Fi"
timeout 30 ./phone.sh session wifi:10.77.0.2 clip echo:10 bye | grep -E 'linked|ALL|FAIL' | sed 's/^/   wifi:  /'

ts "3. On Wi-Fi, then the Wi-Fi goes away: the relay takes over"
./phone.sh session wifi:10.77.0.2 clip hold:3000 expect-end:45000 > $R/s3.out 2>&1 & W=$!
sleep 5; ./net.sh air '{"down":true}'; ts "   Wi-Fi off"; m=$(mark)
wait $W; grep -E 'noticed|FAIL' $R/s3.out | sed 's/^/   wifi:  /'
for i in $(seq 40); do since $m 'session (closed|over wifi ended)' >/dev/null && break; sleep 1; done
since $m 'session closed|room open' | head -3 | sed 's/^/   mac:   /'; ts "   phone tries the relay"
for try in 1 2 3; do
  timeout 60 ./phone.sh session relay:ws://10.78.0.1:8787/ clip echo:10 hold:2000 bye > $R/s4.out 2>&1 && break
  ts "   relay try $try: $(grep -m1 -E 'FAIL' $R/s4.out)"; sleep 5
done
grep -E 'linked|ALL|FAIL' $R/s4.out | sed 's/^/   relay: /'

ts "4. On the relay, then the Wi-Fi comes back: Wi-Fi takes over"
./phone.sh session relay:ws://10.78.0.1:8787/ clip hold:60000 > $R/s5.out 2>&1 & W=$!
sleep 4; ./net.sh air '{"down":false}'; ts "   Wi-Fi on"; m=$(mark); sleep 1
timeout 30 ./phone.sh session wifi:10.77.0.2 clip echo:10 pull:2000000:262144 bye | grep -E 'linked|ALL|FAIL' | sed 's/^/   wifi:  /'
sleep 1; grep -E 'session ended' $R/s5.out | sed 's/^/   relay: /'
since $m 'closing the older' | sed 's/^/   mac:   /'
kill $W 2>/dev/null; wait $W 2>/dev/null
ts "done"
