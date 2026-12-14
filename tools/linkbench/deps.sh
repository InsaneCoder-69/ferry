#!/bin/bash
# deps.sh: builds libcurl 8.11.1 with WebSocket support into $LINKBENCH_WORK/curl. Swift's URLSession on Linux uses
# libcurl for the relay's WebSocket, and Ubuntu's own libcurl leaves WebSockets out. Needs a C compiler and libssl-dev.
set -euo pipefail
cd "$(dirname "$0")"; . bench/env.sh
[ -f "$CURL_LIB/libcurl.so.4" ] && { echo "curl already built in $CURL_LIB"; exit 0; }
SRC=$WORK/curl-src; rm -rf "$SRC"; mkdir -p "$SRC"
curl -fsSL https://github.com/curl/curl/releases/download/curl-8_11_1/curl-8.11.1.tar.gz -o "$SRC/curl.tar.gz"
echo "a889ac9dbba3644271bd9d1302b5c22a088893719b72be3487bc3d401e5c4e80  $SRC/curl.tar.gz" | sha256sum -c -
tar -xzf "$SRC/curl.tar.gz" -C "$SRC"
cd "$SRC/curl-8.11.1"
# A bigger write size so a 256 KB relay frame arrives in one piece, as it does on the Mac.
./configure --prefix="$WORK/curl" --with-openssl --enable-websockets --without-libpsl --disable-ldap --without-brotli \
  --without-zstd --without-nghttp2 --without-libidn2 --disable-manual CPPFLAGS=-DCURL_MAX_WRITE_SIZE=262144 > /dev/null
make -j"$(nproc)" > /dev/null && make install > /dev/null
echo "curl built in $WORK/curl"
