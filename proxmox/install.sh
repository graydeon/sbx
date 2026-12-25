#!/bin/sh
# Install the sbx bridge, guard and reaper on a Proxmox VE node. As root on the node:
#   sh install.sh SUBNET [UPLINK [ID_MIN ID_MAX]]      e.g. sh install.sh 10.10.0 vmbr0 900 989
#   sh install.sh --rules SUBNET ...                   only print the firewall rules, change nothing
# Run it again to upgrade or to change an argument: the new rules replace the live ones in one step.
# SUBNET: first three octets of an unused /24 for this node's sandboxes (bridge gets .1).
# UPLINK: bridge or NIC carrying the node's internet route (default vmbr0).
# ID_MIN ID_MAX: sandbox VMID range, as in the sbx config (default 900 989). It must match: the
#   firewall ties each sandbox to the address sbx derives from its VMID.
# Expects sbx.nft and sbx-reap next to this script.
# Undo: systemctl disable --now sbx-guard sbx-reap.timer (drops both nft tables);
#       ifdown vmbrsbx; rm /etc/network/interfaces.d/sbx /etc/systemd/system/sbx-* /etc/sbx -r /usr/local/sbin/sbx-reap
set -eu
rules_only=; [ "${1:-}" != --rules ] || { rules_only=1; shift; }
sub=${1:?usage: install.sh SUBNET [UPLINK [ID_MIN ID_MAX]]} up=${2:-vmbr0} lo=${3:-900} hi=${4:-989}
here=$(dirname "$0")
echo "$sub" | grep -Eqx '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' || { echo "bad SUBNET $sub (want e.g. 10.10.0)" >&2; exit 1; }
echo "$up" | grep -Eqx '[A-Za-z0-9_.-]{1,15}' || { echo "bad UPLINK $up" >&2; exit 1; }
echo "$lo $hi" | grep -Eqx '[0-9]+ [0-9]+' || { echo "bad ID range $lo $hi" >&2; exit 1; }
[ "$lo" -ge 100 ] && [ "$hi" -ge "$lo" ] && [ $((hi - lo)) -le 244 ] ||
	{ echo "bad ID range $lo $hi (want ID_MIN >= 100, at most 245 IDs)" >&2; exit 1; }

# sbx.nft plus its address sets: VMID n is port vethNi0 (LXC) or tapNi0 (VM) with SUBNET.(n - ID_MIN + 10);
# fwprNp0 if someone turned the Proxmox firewall on for its NIC.
rules() {
	sed "s/vmbr0/$up/g" "$here/sbx.nft"
	i=$lo
	while [ "$i" -le "$hi" ]; do
		for p in "veth${i}i0" "tap${i}i0" "fwpr${i}p0"; do
			echo "add element bridge sbx_iso pairs { \"$p\" . $sub.$((i - lo + 10)) }"
			echo "add element bridge sbx_iso ports { \"$p\" }"
		done
		i=$((i + 1))
	done
	echo "add element bridge sbx_iso others { $sub.2-$sub.9 }"
	[ $((hi - lo)) -eq 244 ] || echo "add element bridge sbx_iso others { $sub.$((hi - lo + 11))-$sub.254 }"
}
[ -z "$rules_only" ] || { rules; exit; }

command -v jq >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq >/dev/null
# Proxmox installed on plain Debian does not read interfaces.d by default.
grep -q '^source.*interfaces.d' /etc/network/interfaces || echo 'source /etc/network/interfaces.d/*' >>/etc/network/interfaces

cat >/etc/network/interfaces.d/sbx <<EOF
auto vmbrsbx
iface vmbrsbx inet static
    address $sub.1/24
    bridge-ports none
    bridge-stp off
    bridge-fd 0
    bridge-ageing 0
    post-up sysctl -w net.ipv6.conf.vmbrsbx.disable_ipv6=1
EOF

install -d /etc/sbx
rules >/etc/sbx/sbx.nft.new
nft -c -f /etc/sbx/sbx.nft.new
chmod 0644 /etc/sbx/sbx.nft.new && mv /etc/sbx/sbx.nft.new /etc/sbx/sbx.nft
sed "s/900/$lo/g; s/989/$hi/g" "$here/sbx-reap" >/usr/local/sbin/sbx-reap && chmod 0755 /usr/local/sbin/sbx-reap

# Start and reload run the same commands; every one can be repeated.
load() { cat <<EOF
$1=/usr/sbin/sysctl -w net.ipv4.ip_forward=1
$1=/usr/sbin/nft -f /etc/sbx/sbx.nft
# Docker hosts have FORWARD policy DROP in iptables; let sbx through it.
$1=/bin/sh -c 'iptables -nL DOCKER-USER >/dev/null 2>&1 || exit 0; \\
  iptables -C DOCKER-USER -i vmbrsbx -o vmbr0 -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER -i vmbrsbx -o vmbr0 -j ACCEPT; \\
  iptables -C DOCKER-USER -o vmbrsbx -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER -o vmbrsbx -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT'
EOF
}
sed "s/vmbr0/$up/g" >/etc/systemd/system/sbx-guard.service <<EOF
[Unit]
Description=sbx sandbox network guard (internet only)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
$(load ExecStart)
$(load ExecReload)
ExecStop=/usr/sbin/nft delete table inet sbx_guard
ExecStop=-/usr/sbin/nft delete table bridge sbx_iso

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/sbx-reap.service <<'EOF'
[Unit]
Description=Destroy expired sbx sandboxes
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sbx-reap
EOF

cat >/etc/systemd/system/sbx-reap.timer <<'EOF'
[Unit]
Description=Reap expired sbx sandboxes every 10 minutes
[Timer]
OnBootSec=5min
OnUnitActiveSec=10min
[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now sbx-guard.service sbx-reap.timer
# The unit may have been active already, with older rules. Reload, not restart: a restart drops the
# guard for a moment, a reload swaps the tables in one step.
systemctl reload sbx-guard.service
# After the guard: the rules must be there before the bridge stops learning. ifup only if needed: on a
# bridge in use, some versions of ifupdown2 detach every running guest.
ip -4 addr show vmbrsbx 2>/dev/null | grep -qF " $sub.1/24 " || ifup vmbrsbx
ip link set vmbrsbx type bridge ageing_time 0
ip neigh flush dev vmbrsbx  # forget addresses a sandbox may have claimed under older rules
ip -br addr show vmbrsbx
nft list table inet sbx_guard >/dev/null && echo "guard loaded"
