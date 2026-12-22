#!/bin/sh
# Exercise the reservation budget in a disposable, network-isolated container.
set -eu
cd "$(dirname "$0")"
image=$(awk '$1=="image:" {print $2}' compose.yaml)
rate=$(awk -F= '$1=="max-bps" {print $2}' turnserver.conf)
capacity=$(awk -F= '$1=="bps-capacity" {print $2}' turnserver.conf)
test "$rate" -gt 0
test "$capacity" -ge "$((rate * 16))"
docker run --rm --network none --entrypoint sh "$image" -c '
set -eu
turnserver -n --no-cli --no-tls --no-dtls --realm=lab --listening-ip=127.0.0.1 \
  --relay-ip=127.0.0.1 --allow-loopback-peers --lt-cred-mech -u lab:disposable \
  --max-bps="$1" --bps-capacity="$2" --log-file=stdout >/tmp/server 2>&1 &
sleep 1
timeout 25 turnutils_uclient -y -c -m 4 -n 10 -u lab -w disposable 127.0.0.1 >/tmp/test 2>&1 || {
    tail -5 /tmp/test
    exit 1
}
grep "Total lost packets 0 .*total send dropped 0" /tmp/test
' _ "$rate" "$capacity"
