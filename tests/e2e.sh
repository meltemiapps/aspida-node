#!/usr/bin/env bash
# End-to-end test: install an Aspida node on this machine, connect a real
# WireGuard client from a separate network namespace, and check that traffic,
# DNS and the no-logs settings behave. Run as root on a disposable Ubuntu VM.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
NS=aspida-client
HOST_IP=192.168.250.1
NS_IP=192.168.250.2

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; exit 1; }

echo "==> Client namespace with a link to the host"
ip netns add "$NS"
# Processes in the client namespace resolve names through the tunnel's resolver.
mkdir -p "/etc/netns/$NS"
echo "nameserver 10.66.0.1" > "/etc/netns/$NS/resolv.conf"
ip link add veth-host type veth peer name veth-client
ip link set veth-client netns "$NS"
ip addr add "$HOST_IP/24" dev veth-host
ip link set veth-host up
ip netns exec "$NS" ip addr add "$NS_IP/24" dev veth-client
ip netns exec "$NS" ip link set veth-client up
ip netns exec "$NS" ip link set lo up

echo "==> Installing the node (endpoint $HOST_IP)"
bash "$HERE/install.sh" --endpoint "$HOST_IP"

echo "==> Adding a test device"
OUT=$(aspida-peer add e2e-client)
CONF=$(printf '%s\n' "$OUT" | sed -n '/^\[Interface\]/,$p')
[[ -n "$CONF" ]] || fail "aspida-peer printed no client config"
PRIV=$(printf '%s\n' "$CONF" | awk -F' = ' '/^PrivateKey/{print $2}')
ADDR=$(printf '%s\n' "$CONF" | awk -F' = ' '/^Address/{split($2,a,","); print a[1]}')
SERVER_PUB=$(printf '%s\n' "$CONF" | awk -F' = ' '/^PublicKey/{print $2}')
ENDPOINT=$(printf '%s\n' "$CONF" | awk -F' = ' '/^Endpoint/{print $2}')
pass "client config issued for $ADDR via $ENDPOINT"

grep -q "$PRIV" /etc/aspida/peers.conf && fail "client private key stored on server" || pass "client private key not stored on server"

echo "==> Bringing up the client tunnel"
umask 077
printf '%s\n' "$PRIV" > /tmp/e2e.key
ip -n "$NS" link add wg0 type wireguard
ip netns exec "$NS" wg set wg0 private-key /tmp/e2e.key \
  peer "$SERVER_PUB" endpoint "$ENDPOINT" allowed-ips 0.0.0.0/0 persistent-keepalive 5
rm -f /tmp/e2e.key
ip -n "$NS" addr add "$ADDR" dev wg0
ip -n "$NS" link set wg0 up
ip -n "$NS" route add default dev wg0

ip netns exec "$NS" ping -c 3 -W 3 10.66.0.1 >/dev/null && pass "tunnel handshake and ping to 10.66.0.1" || fail "no reply through the tunnel"
wg show wg0 latest-handshakes | awk '{exit !($2 > 0)}' && pass "server records a live handshake (in memory)" || fail "no handshake on server"

DNS_ANSWER=$(ip netns exec "$NS" dig +short +time=5 @10.66.0.1 example.com A | head -1)
[[ -n "$DNS_ANSWER" ]] && pass "private DNS resolves through the tunnel ($DNS_ANSWER)" || fail "DNS through tunnel failed"

HOST_PUBLIC=$(curl -fsS --max-time 10 https://api.ipify.org)
CLIENT_PUBLIC=$(ip netns exec "$NS" curl -fsS --max-time 15 https://api.ipify.org)
[[ "$CLIENT_PUBLIC" == "$HOST_PUBLIC" ]] && pass "client exits to the internet via the node ($CLIENT_PUBLIC)" || fail "exit IP mismatch: $CLIENT_PUBLIC vs $HOST_PUBLIC"

ip netns exec "$NS" timeout 5 bash -c 'exec 3<>/dev/tcp/smtp.gmail.com/25' 2>/dev/null && fail "outbound port 25 open" || pass "outbound mail port 25 blocked"

grep -q 'log-queries: no' /etc/unbound/unbound.conf.d/aspida.conf && pass "resolver query logging off" || fail "resolver logging on"

echo "==> Removing the test device"
aspida-peer remove e2e-client
wg show wg0 peers | grep -q "$SERVER_PUB" && fail "peer still present" || pass "device removed from live config"

echo "==> No-logs check"
aspida-verify

echo
echo "End-to-end test passed."
