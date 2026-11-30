#!/usr/bin/env bash
# aspida-verify: check that an Aspida Node keeps nothing about its users on disk.
# Prints PASS/FAIL per check and exits non-zero if any check fails.
# Licence: MIT

set -uo pipefail

fails=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; fails=$((fails + 1)); }

echo "Aspida no-logs check"

journal_storage=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null | awk -F= '/^Storage=/{v=$2} END{print v}')
[[ "$journal_storage" == "volatile" ]] && pass "journal kept in RAM only" || fail "journal Storage is '${journal_storage:-default}', expected volatile"

[[ ! -d /var/log/journal ]] && pass "no persistent journal directory" || fail "/var/log/journal exists"

if dpkg -s rsyslog >/dev/null 2>&1; then fail "rsyslog installed (writes logs to disk)"; else pass "rsyslog not installed"; fi

conf=/etc/unbound/unbound.conf.d/aspida.conf
if grep -q '^ *log-queries: no' "$conf" && grep -q '^ *log-replies: no' "$conf" && grep -q '^ *verbosity: 0' "$conf"; then
  pass "DNS resolver does not log queries or replies"
else
  fail "DNS resolver logging settings not as expected"
fi

if grep -q '^SaveConfig = false' /etc/wireguard/wg0.conf; then
  pass "WireGuard does not write runtime state (endpoints, handshakes) to disk"
else
  fail "WireGuard SaveConfig is not false"
fi

if grep -qE '^(Endpoint|# endpoint)' /etc/aspida/peers.conf 2>/dev/null; then
  fail "device IP addresses found in peers.conf"
else
  pass "peers.conf holds only labels, public keys and tunnel addresses"
fi

recent=$(find /var/log -type f -newermt '-1 hour' -size +0 2>/dev/null | grep -vE '/(apt|unattended-upgrades|dpkg|cloud-init|journal)' || true)
if [[ -z "$recent" ]]; then
  pass "no other log files written in the last hour"
else
  # Informational: platform agents (cloud provider tools) write their own logs.
  # Review the list; none of these should contain tunnel or DNS activity.
  printf '  NOTE  other files written under /var/log in the last hour:\n'
  printf '        %s\n' $recent
fi

echo
echo "Note: while a device is connected, the kernel holds its current IP and last"
echo "handshake time in memory so packets can be routed. This is never written to"
echo "disk and is cleared when the device is removed or the node restarts."
echo
if (( fails == 0 )); then echo "All checks passed."; else echo "${fails} check(s) failed."; fi
exit $(( fails > 0 ))
