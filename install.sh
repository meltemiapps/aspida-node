#!/usr/bin/env bash
# Aspida Node installer
# Turns a fresh Debian 12/13 or Ubuntu 24.04 VPS into a no-logs WireGuard exit node.
# Tested targets: OVHcloud VPS, Oracle Cloud (Always Free VM.Standard.E2.1.Micro, Ubuntu 24.04).
# Usage (as root):  ./install.sh [--endpoint vpn.example.com] [--port 51820] [--ssh-port 22]
# Licence: MIT

set -euo pipefail

WG_PORT=51820
SSH_PORT=22
ENDPOINT=""
WG_IF=wg0
WG_NET4=10.66.0
WG_NET6=fd66:66:66:
ASPIDA_DIR=/etc/aspida

while [[ $# -gt 0 ]]; do
  case "$1" in
    --endpoint) ENDPOINT="$2"; shift 2 ;;
    --port)     WG_PORT="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    -h|--help)  sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }

log() { printf '\n==> %s\n' "$*"; }

EGRESS_IF=$(ip route show default | awk '{print $5; exit}')
[[ -n "$EGRESS_IF" ]] || { echo "Could not detect the default network interface." >&2; exit 1; }

log "Installing packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q wireguard-tools nftables unbound unattended-upgrades qrencode curl

# Endpoint: the server's public address. Clouds such as Oracle give the VM a
# private address behind 1:1 NAT, so look the public one up when needed.
if [[ -z "$ENDPOINT" ]]; then
  ENDPOINT=$(ip -4 addr show "$EGRESS_IF" | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
  if [[ "$ENDPOINT" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]]; then
    PUBLIC_IP=$(curl -fsS --max-time 10 https://api.ipify.org || true)
    if [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      ENDPOINT="$PUBLIC_IP"
    else
      echo "WARNING: could not find the public IP; pass --endpoint." >&2
    fi
  fi
fi
# rsyslog would copy kernel and daemon messages to disk; remove it.
apt-get purge -y -q rsyslog >/dev/null 2>&1 || true

log "Logging: keep the journal in RAM only, small and short-lived"
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/aspida.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=16M
MaxRetentionSec=1h
ForwardToSyslog=no
ForwardToWall=no
MaxLevelStore=warning
EOF
rm -rf /var/log/journal
systemctl restart systemd-journald

log "Kernel: enable forwarding"
cat > /etc/sysctl.d/90-aspida.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
sysctl -q --system

log "WireGuard: server keys and interface"
install -d -m 700 /etc/wireguard "$ASPIDA_DIR"
umask 077
if [[ ! -f /etc/wireguard/server.key ]]; then
  wg genkey > /etc/wireguard/server.key
  wg pubkey < /etc/wireguard/server.key > /etc/wireguard/server.pub
fi
touch "$ASPIDA_DIR/peers.conf"

cat > "/etc/wireguard/${WG_IF}.conf" <<EOF
[Interface]
Address = ${WG_NET4}.1/24, ${WG_NET6}:1/64
ListenPort = ${WG_PORT}
PrivateKey = $(cat /etc/wireguard/server.key)
SaveConfig = false
PostUp = wg addconf %i ${ASPIDA_DIR}/peers.conf
EOF

cat > "$ASPIDA_DIR/node.env" <<EOF
WG_IF=${WG_IF}
WG_PORT=${WG_PORT}
WG_NET4=${WG_NET4}
WG_NET6=${WG_NET6}
ENDPOINT=${ENDPOINT}
MAX_PEERS=30
EOF
umask 022

# Some cloud images (Oracle Ubuntu) ship iptables rules that reject everything
# except SSH and reload them at boot. nftables below replaces them.
if systemctl is-enabled --quiet netfilter-persistent 2>/dev/null; then
  log "Disabling the image's iptables rules (replaced by nftables)"
  systemctl disable --now netfilter-persistent
  for f in /etc/iptables/rules.v4 /etc/iptables/rules.v6; do
    if [[ -f "$f" ]]; then mv "$f" "$f.disabled"; fi
  done
fi

log "Firewall: nftables (SSH ${SSH_PORT}/tcp and WireGuard ${WG_PORT}/udp only)"
cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet aspida {
  chain input {
    type filter hook input priority 0; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    meta l4proto { icmp, ipv6-icmp } accept
    tcp dport ${SSH_PORT} ct state new limit rate 10/minute accept
    udp dport ${WG_PORT} accept
    iifname "${WG_IF}" udp dport 53 accept
    iifname "${WG_IF}" tcp dport 53 accept
  }

  chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    # No outbound mail from tunnel users: protects the node's IP reputation.
    iifname "${WG_IF}" tcp dport { 25, 465, 587 } drop
    # No user-to-user traffic inside the tunnel.
    iifname "${WG_IF}" oifname "${WG_IF}" drop
    iifname "${WG_IF}" oifname "${EGRESS_IF}" accept
  }

  chain output {
    type filter hook output priority 0; policy accept;
  }
}

table inet aspida_nat {
  chain postrouting {
    type nat hook postrouting priority 100;
    oifname "${EGRESS_IF}" ip saddr ${WG_NET4}.0/24 masquerade
    oifname "${EGRESS_IF}" ip6 saddr ${WG_NET6}:/64 masquerade
  }
}
EOF
systemctl enable --now nftables
nft -f /etc/nftables.conf

log "DNS: private recursive resolver with no query logging"
cat > /etc/unbound/unbound.conf.d/aspida.conf <<EOF
server:
  interface: ${WG_NET4}.1
  interface: ${WG_NET6}:1
  access-control: ${WG_NET4}.0/24 allow
  access-control: ${WG_NET6}:/64 allow
  verbosity: 0
  log-queries: no
  log-replies: no
  log-servfail: no
  log-local-actions: no
  use-syslog: no
  logfile: ""
  statistics-interval: 0
  hide-identity: yes
  hide-version: yes
  qname-minimisation: yes
  harden-glue: yes
  harden-dnssec-stripped: yes
  prefetch: yes
  ip-freebind: yes
EOF

log "SSH: key-only login"
if [[ -s /root/.ssh/authorized_keys ]] || compgen -G "/home/*/.ssh/authorized_keys" >/dev/null; then
  mkdir -p /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/90-aspida.conf <<EOF
Port ${SSH_PORT}
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
LogLevel ERROR
EOF
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || echo "Note: SSH service not reloaded." >&2
else
  echo "WARNING: no SSH key found. Password login left on so you are not locked out." >&2
  echo "Add your public key to ~/.ssh/authorized_keys and run this script again." >&2
fi

log "Security updates: automatic"
dpkg-reconfigure -f noninteractive unattended-upgrades

log "Starting services"
install -m 755 "$(dirname "$0")/aspida-peer" /usr/local/sbin/aspida-peer
install -m 755 "$(dirname "$0")/verify-nologs.sh" /usr/local/sbin/aspida-verify
systemctl enable --now "wg-quick@${WG_IF}"
systemctl restart unbound

cat <<EOF

Aspida Node is ready.
  Endpoint:   ${ENDPOINT}:${WG_PORT}
  Public key: $(cat /etc/wireguard/server.pub)

Next:
  aspida-peer add <label> [device-public-key]   add a device
  aspida-verify                                 check the no-logs setup
EOF
