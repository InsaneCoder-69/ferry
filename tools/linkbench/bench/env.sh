# Shared paths for the bench scripts. LINKBENCH_WORK (default tools/linkbench/.work) holds the build and run files.
LB=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd); REPO=$(cd "$LB/../.." && pwd)
WORK=${LINKBENCH_WORK:-$LB/.work}; R=$WORK/run; PKG=$WORK/pkg; PHONE_OUT=$WORK/phone-out
CURL_LIB=${LINKBENCH_CURL_LIB:-$WORK/curl/lib}
export LINKBENCH_WORK=$WORK BENCH_DIR=$R LINKBENCH_PKG=$PKG LINKBENCH_PHONE_OUT=$PHONE_OUT
mkdir -p "$R"
