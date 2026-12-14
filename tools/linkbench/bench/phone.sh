#!/bin/bash
# phone.sh ARGS... : the bench's phone (Ferry's real Java link code) in the fphone namespace
. "$(dirname "$0")/env.sh"
ip netns exec fphone java --add-opens java.base/java.io=ALL-UNNAMED -Dstdout.encoding=UTF-8 -cp $PHONE_OUT io.github.ferry_mtp.ferry.PhoneSim "$@" 2>&1 | grep --line-buffered -v JAVA_TOOL
exit ${PIPESTATUS[0]}
