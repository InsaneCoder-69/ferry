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
for i in $(seq 0 $((N - 1))); do FERRY_HARNESS_SHARD=$i/$N "$B/ferry-harness" > "$out/h$i.txt" 2>&1 & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || fail=1; done
tests=0; checks=0; bad=0
for i in $(seq 0 $((N - 1))); do
    s=$(grep -E "^[0-9]+ checks passed, [0-9]+ failed$" "$out/h$i.txt" | tail -1)
    [ -n "$s" ] || { echo "shard $i/$N ended early:"; tail -20 "$out/h$i.txt"; fail=1; continue; }
    checks=$((checks + ${s%% *})); f=${s##*, }; bad=$((bad + ${f%% *}))
    tests=$((tests + $(grep -c -E '^(ok|FAIL) ' "$out/h$i.txt")))
    grep -E "^FAIL|^  FAIL" "$out/h$i.txt"
done
echo "ferry-harness: $tests tests in $N shards, $checks checks passed, $bad failed"
[ "$bad" = 0 ] && [ "$fail" = 0 ]
