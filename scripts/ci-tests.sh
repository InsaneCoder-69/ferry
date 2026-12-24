#!/bin/bash
# The Mac's tests as CI and kit/localci.sh run them (12-15): the engine self-test, then ferry-harness in shards at
# once (its tests mostly wait on real time: 90 s one after another, ~13 s in 6 shards on an M-series Mac).
# Usage: scripts/ci-tests.sh <bin dir> [shards, default 6]. Exit 1 if any check failed or a shard ran no tests.
set -uo pipefail
B="${1:?usage: scripts/ci-tests.sh <swift build --show-bin-path> [shards]}"; N="${2:-6}"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
fail=0
"$B/mtpkit-selftest" > "$out/selftest.txt" 2>&1 || fail=1
tail -1 "$out/selftest.txt"; grep -q " 0 failed" "$out/selftest.txt" || { fail=1; grep -E "FAIL" "$out/selftest.txt" | head -20; }
pids=()
for i in $(seq 0 $((N - 1))); do FERRY_HARNESS_SKIP_DIRECT=1 FERRY_HARNESS_SHARD=$i/$N "$B/ferry-harness" > "$out/h$i.txt" 2>&1 & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || fail=1; done
# Run real-time DirectStream latency checks solo after the parallel shards so sibling CPU load cannot starve them.
FERRY_HARNESS_ONLY_DIRECT=1 "$B/ferry-harness" > "$out/h_direct.txt" 2>&1 || fail=1
tests=0; checks=0; bad=0
for f in "$out"/h*.txt; do
    s=$(grep -E "^[0-9]+ checks passed, [0-9]+ failed$" "$f" | tail -1)
    [ -n "$s" ] || { echo "$(basename "$f") ended early:"; tail -20 "$f"; fail=1; continue; }
    checks=$((checks + ${s%% *})); fb=${s##*, }; bad=$((bad + ${fb%% *}))
    tests=$((tests + $(grep -c -E '^(ok|FAIL) ' "$f")))
    grep -E "^FAIL|^  FAIL" "$f"
done
echo "ferry-harness: $tests tests in $N shards + solo direct, $checks checks passed, $bad failed"
[ "$bad" = 0 ] && [ "$fail" = 0 ]
