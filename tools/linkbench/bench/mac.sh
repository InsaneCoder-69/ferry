#!/bin/bash
# mac.sh start [relay-base] | stop : the bench's Mac in the fmac namespace, log in run/mac.log
. "$(dirname "$0")/env.sh"; D=$R; B=$PKG/.build/debug/MacSim
case "$1" in
  start) [ -f $D/mac.pid ] && kill $(cat $D/mac.pid) 2>/dev/null; sleep 0.3
         BENCH_DIR=$D BENCH_RELAY="$2" LD_LIBRARY_PATH=$CURL_LIB HOME=$D/machome \
           setsid ip netns exec fmac $B >>$D/mac.log 2>&1 & echo $! > $D/mac.pid; sleep 1;;
  stop) [ -f $D/mac.pid ] && kill $(cat $D/mac.pid) 2>/dev/null; pkill -f "$B" 2>/dev/null; rm -f $D/mac.pid;;
esac
