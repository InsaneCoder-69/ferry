#!/bin/bash
# Two machines and the internet: netns "fmac" and "fphone" share a Wi-Fi (TAP devices carried by airlink.py,
# 10.77.0.0/24); each also reaches "fcloud" (the relay, 10.78.0.1) over its own wire, like a phone's mobile data.
set -e
. "$(dirname "$0")/env.sh"; B=$LB/bench
case "$1" in
up)
  for n in fmac fphone fcloud; do ip netns del $n 2>/dev/null || true; ip netns add $n; ip -n $n link set lo up; done
  python3 -I $B/airlink.py air-mac air-phone $R/air.sock > $R/airlink.log 2>&1 & echo $! > $R/airlink.pid
  for _ in $(seq 50); do ip link show air-phone >/dev/null 2>&1 && break; sleep 0.1; done
  ip link set air-mac netns fmac; ip link set air-phone netns fphone
  ip -n fmac addr add 10.77.0.2/24 dev air-mac; ip -n fmac link set air-mac up
  ip -n fphone addr add 10.77.0.3/24 dev air-phone; ip -n fphone link set air-phone up
  ip -n fcloud link add br0 type bridge; ip -n fcloud addr add 10.78.0.1/24 dev br0; ip -n fcloud link set br0 up
  for s in mac phone; do
    ip link add net-$s type veth peer name up-$s
    ip link set net-$s netns f$s; ip link set up-$s netns fcloud
    ip -n fcloud link set up-$s master br0; ip -n fcloud link set up-$s up
  done
  ip -n fmac addr add 10.78.0.2/24 dev net-mac; ip -n fmac link set net-mac up
  ip -n fphone addr add 10.78.0.3/24 dev net-phone; ip -n fphone link set net-phone up
  echo "net up" ;;
down)
  kill $(cat $R/airlink.pid 2>/dev/null) 2>/dev/null || true
  for n in fmac fphone fcloud; do ip netns del $n 2>/dev/null || true; done; echo "net down" ;;
air) shift; python3 -I -c "import socket,sys; s=socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM); s.sendto(sys.argv[1].encode(),'$R/air.sock')" "$1" ;;
esac
