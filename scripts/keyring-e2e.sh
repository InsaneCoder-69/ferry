#!/bin/bash
# Device keyring, cross-language check on this Mac only (no phone, no Bonjour, loopback only):
# the phone's real Link.join / Link.open (android/src, with host stand-ins for android.util.Base64 and org.json in
# android/test-e2e) against the Mac's real LinkServer (ferry-harness in FERRY_KEYRING_SERVE mode on 127.0.0.1).
# Passes when the phone joins, both sides print the same number, and the phone resumes with the derived secret.
set -euo pipefail
cd "$(dirname "$0")/.."
PORT="${1:-47391}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"; export PATH="$JAVA_HOME/bin:$PATH"
swift build --product ferry-harness >/dev/null
BIN="$(swift build --product ferry-harness --show-bin-path)"
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"; kill "$SRV" 2>/dev/null || true' EXIT
javac --release 17 -nowarn -d "$OUT" $(find android/test-e2e -name '*.java') \
    android/src/io/github/ferry_mtp/ferry/{Link,Keyring,LinkCrypto}.java
FERRY_KEYRING_SERVE="$PORT" "$BIN/ferry-harness" > "$OUT/server.log" 2>&1 & SRV=$!
for _ in $(seq 50); do grep -q "listener ready" "$OUT/server.log" && break; sleep 0.1; done
java -cp "$OUT" io.github.ferry_mtp.ferry.JoinE2E "$PORT" | tee "$OUT/java.log"
kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true
cat "$OUT/server.log"
NUM="$(sed -n 's/^JAVA number \([0-9]*\).*/\1/p' "$OUT/java.log")"
grep -q "JAVA OK" "$OUT/java.log" && grep -q "number $NUM" "$OUT/server.log" && echo "keyring-e2e: passed (number $NUM on both sides)" || { echo "keyring-e2e: FAILED"; exit 1; }
