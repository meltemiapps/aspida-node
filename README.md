# Aspida Node

Build kit for an Aspida VPN exit node: kernel WireGuard, a private DNS resolver and a firewall, configured so that nothing about users is written to disk.

The Phase 0 and 1 target is a single **Oracle Cloud Always Free** VM in the UK South (London) region: free with no end date and 10 TB of outbound traffic a month. The same script builds paid nodes (OVHcloud, Hetzner, Aweb) in Phase 3.

## What the script sets up

| Component | Setting | Why |
| --- | --- | --- |
| WireGuard | `wg0`, UDP 51820, `SaveConfig = false` | Live connection state (device IPs, handshake times) stays in kernel memory and is never saved |
| Journal | `Storage=volatile`, 16 MB, 1 hour, warnings only; rsyslog removed | No log files on disk |
| DNS | Unbound on the tunnel address, recursive, `log-queries: no`, `verbosity: 0` | Lookups never go to Google or Cloudflare, and none are recorded |
| Firewall | nftables: inbound SSH and WireGuard only; outbound mail ports blocked; no device-to-device traffic | Small attack surface, protects the IP's reputation |
| SSH | Key-only login, quiet logging | Only you can administer the node |
| Updates | unattended-upgrades | Security patches without intervention |
| Devices | `/etc/aspida/peers.conf` holds a label, public key and tunnel address per device | No names, emails or home IPs |

## Oracle Cloud (Always Free) in five steps

1. Sign up at oracle.com/cloud/free with **UK South (London)** as the home region. The home region can't be changed later, and free VMs only run there.
2. Compute › Instances › Create instance:
   - Image: **Canonical Ubuntu 24.04**. Shape: **VM.Standard.E2.1.Micro** (Always Free).
   - Networking: create a new VCN and public subnet, and assign a public IPv4 address.
   - SSH keys: upload your Mac's public key, or let Oracle generate a pair and download it.
   - Advanced options › Management › Initialization script: paste `oracle-cloud-init.yaml`.
3. Open the WireGuard port: on the instance's subnet, open its Security List and add an **ingress rule**: source `0.0.0.0/0`, protocol **UDP**, destination port **51820**.
4. Wait about five minutes after the instance shows Running, then add a device:
   `ssh ubuntu@PUBLIC_IP sudo aspida-peer add iphone-01`
   Scan the QR code with the WireGuard app (or the Aspida app once it is on TestFlight).
5. Check it: `ssh ubuntu@PUBLIC_IP sudo aspida-verify`, then on the iPhone, with the VPN on, check that whatismyipaddress.com shows the Oracle server's IP.

Oracle can reclaim Always Free VMs that stay nearly idle for a week. Upgrading the account to Pay As You Go prevents this and still costs nothing within the free limits.

## Other providers

### 1. Order the server

1. Create an OVHcloud account and order **VPS-1** with the **London** datacentre.
2. Choose **Debian 12** (or Ubuntu 24.04) as the image.
3. Add your SSH public key during ordering. If you don't have one, run `ssh-keygen -t ed25519` on your Mac and paste the contents of `~/.ssh/id_ed25519.pub`.
4. Note the server's IPv4 address from the OVHcloud control panel.

### 2. Install

From your Mac:

```bash
scp -r aspida-node debian@SERVER_IP:~
ssh debian@SERVER_IP
sudo -i
cd /home/debian/aspida-node
./install.sh --endpoint SERVER_IP
```

Options: `--port` changes the WireGuard port (default 51820); `--ssh-port` moves SSH (default 22). If you later point a domain at the server, pass `--endpoint vpn.yourdomain` instead of the IP.

## Add devices

Preferred, once the Aspida app exists: the app generates its own keys and you register only the public key.

```bash
aspida-peer add device-01 'DEVICE_PUBLIC_KEY='
```

Until then, for testing with the official WireGuard app on your iPhone or Mac:

```bash
aspida-peer add device-01
```

This prints a QR code and config once. Scan it in the WireGuard app; the private key is not kept on the server.

```bash
aspida-peer list
aspida-peer remove device-01
```

The node accepts up to 30 devices (`MAX_PEERS` in `/etc/aspida/node.env`), which covers 10 people with phones, laptops and an Apple TV.

## Verify

```bash
aspida-verify
```

This checks that the journal is in RAM only, rsyslog is gone, the resolver doesn't log, WireGuard doesn't save its state and no other log files are being written. Run it after every change and publish the output with each transparency report.

## Rebuild or move

Everything the node needs is in this folder plus `/etc/aspida/peers.conf`. To move to another provider, build a new server with `install.sh`, copy `peers.conf` across, restart `wg-quick@wg0` and point the endpoint at the new address. Devices keep their keys.

## Limits to be honest about

- While a device is connected, the kernel must hold its current IP address so replies reach it. That is in memory only and disappears when the device disconnects for long enough, is removed or the node restarts.
- OVHcloud, like every host, can see traffic volumes to and from the server, but not what is inside the tunnel.
- This is a single node with no failover. Keep the kill switch off by default during the friends beta.

Licence: MIT
