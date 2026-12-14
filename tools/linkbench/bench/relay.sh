#!/bin/bash
# relay.sh start | stop : Ferry's relay Worker (relay/src/index.ts, unchanged) on workerd-lite, in the fcloud namespace
. "$(dirname "$0")/env.sh"; D=$R
case "$1" in
  start) [ -f $D/relay.pid ] && kill $(cat $D/relay.pid) 2>/dev/null; sleep 0.3
         setsid ip netns exec fcloud node --experimental-strip-types --no-warnings $LB/relay-lite/workerd-lite.mjs \
           $REPO/relay/src/index.ts 10.78.0.1 8787 $D >>$D/relay.out 2>&1 & echo $! > $D/relay.pid; sleep 1.5;;
  stop) [ -f $D/relay.pid ] && kill $(cat $D/relay.pid) 2>/dev/null; rm -f $D/relay.pid;;
esac
