#!/usr/bin/env bash
# Tests the node firewall in a simulated network: throwaway namespaces play two LXCs, a VM, another
# guest on the bridge, a LAN host and the internet. Needs root, nftables, iproute2 and python3;
# touches nothing outside its own namespaces. CI runs it. No Proxmox here: see smoke.sh for that.
# Every attack must first succeed with the per-port rules emptied (positive control), then fail.
#   sudo ./nettest.sh            test proxmox/sbx.nft as install.sh would write it
#   sudo ./nettest.sh FILE       attack an existing rules file for subnet 10.10.0 instead, no controls
# shellcheck disable=SC2086 # names, ports and addresses, no spaces
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
[ "${SBX_NETTEST:-}" = 1 ] || exec env SBX_NETTEST=1 unshare -nm --pid --fork --kill-child --mount-proc "$0" "$@"
mkdir -p /run/netns; mount -t tmpfs t /run/netns
tmp=/run/netns/tmp; mkdir $tmp
fail=0
say() { printf '%-9s %-62s %s\n' "$@"; }
want() { # expected got what
	if [ "$1" = "$2" ]; then say "$phase" "$3" "$2 (ok)"; else say "$phase" "$3" "$2, want $1 FAIL"; fail=1; fi
}
x() { ip netns exec "$@"; }

ip link set lo up
ip link add vmbrsbx type bridge; ip addr add 10.10.0.1/24 dev vmbrsbx; ip link set vmbrsbx up
ip link add vmbr0 type bridge; ip addr add 192.168.1.10/24 dev vmbr0; ip link set vmbr0 up
guest() { # name port bridge ip gateway
	ip netns add "$1"; ip -n "$1" link set lo up
	ip link add "$2" type veth peer name eth0 netns "$1"; ip link set "$2" master "$3" up
	ip -n "$1" addr add "$4/24" dev eth0; ip -n "$1" link set eth0 up; ip -n "$1" route add default via "$5"
}
guest A veth900i0 vmbrsbx 10.10.0.10 10.10.0.1       # the attacker
guest B veth901i0 vmbrsbx 10.10.0.11 10.10.0.1
guest V tap902i0 vmbrsbx 10.10.0.12 10.10.0.1        # a VM
guest O fwpr150p0 vmbrsbx 10.10.0.200 10.10.0.1      # not a sandbox: VMID and address out of range
guest LAN xLAN vmbr0 192.168.1.20 192.168.1.1
guest NET xNET vmbr0 192.168.1.1 192.168.1.1 2>/dev/null || true
ip -n NET addr add 8.8.4.4/32 dev lo
ip route add default via 192.168.1.1
sysctl -qw net.ipv4.ip_forward=1
for i in all vmbrsbx vmbr0; do sysctl -qw net.ipv4.conf.$i.rp_filter=2; done  # Proxmox default: no strict check

cat >$tmp/n.py <<'P'
import socket, struct, sys, threading, time
m, a = sys.argv[1], sys.argv[2:]
I = socket.inet_aton
def udp(src, sp, dst, dp, msg):
    u = struct.pack('!HHHH', sp, dp, 8 + len(msg), 0) + msg
    h = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 20 + len(u), 1, 0, 64, 17, 0, I(src), I(dst))
    c = sum(struct.unpack('!10H', h)); c = (c & 0xffff) + (c >> 16); c = ~(c + (c >> 16)) & 0xffff
    return h[:10] + struct.pack('!H', c) + h[12:] + u
def mac(s): return bytes.fromhex(s.replace(':', ''))
def packet_socket(proto):
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(proto)); s.bind(('eth0', proto)); return s
if m == 'serve':  # NAME: say NAME to every TCP client on :22, answer every UDP packet on :53 and :9999
    def u(p):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('', p))
        while 1: d, w = s.recvfrom(999); s.sendto(b'reply', w)
    # UDP replies must come from the address asked, so bind the public one where there is one
    if len(a) > 1:
        def u(p):
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((a[1], p))
            while 1: d, w = s.recvfrom(999); s.sendto(b'reply', w)
        for p in (53, 9999): threading.Thread(target=u, args=(p,), daemon=True).start()
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 22)); s.listen()
    while 1: c, _ = s.accept(); c.sendall(a[0].encode()); c.close()
if m == 'tcp':  # HOST: who answers on :22
    try:
        s = socket.create_connection((a[0], 22), 2); print(s.recv(99).decode() or 'nobody')
    except OSError: print('nobody')
if m == 'ask':  # HOST: UDP query on :53
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2); s.sendto(b'q', (a[0], 53))
    try: s.recvfrom(99); print('answer')
    except OSError: print('nothing')
if m == 'listen':  # PORT: does any UDP arrive within 2 s
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('', int(a[0]))); s.settimeout(2)
    try: s.recvfrom(99); print('reached')
    except OSError: print('nothing')
if m == 'spoof':  # SRC DST DPORT: one packet with a forged source, from port 5000
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    s.sendto(udp(a[0], 5000, a[1], int(a[2]), b'open'), (a[1], 0))
if m == 'arp':  # IP: tell the gateway that IP is here
    s = packet_socket(0x806); me = s.getsockname()[4]
    s.send(b'\xff' * 6 + me + struct.pack('!HHHBBH', 0x806, 1, 0x800, 6, 4, 1) + me + I(a[0]) + bytes(6) + I('10.10.0.1'))
if m == 'mac':  # SRCMAC GWMAC: an honest IP packet from a stolen MAC
    packet_socket(0x800).send(mac(a[1]) + mac(a[0]) + b'\x08\x00' + udp('10.10.0.10', 5000, '8.8.4.4', 53, b'q'))
if m == 'sniff':  # IP: does a frame for IP arrive within 3 s
    s = packet_socket(3); end = time.time() + 3; got = 'nothing'
    while time.time() < end and got == 'nothing':
        s.settimeout(max(.01, end - time.time()))
        try: f, w = s.recvfrom(2000)
        except OSError: break
        if w[2] != 4 and f[12:14] == b'\x08\x00' and f[30:34] == I(a[0]): got = 'reached'
    print(got)
P
py() { local n=$1; shift; if [ "$n" = node ]; then python3 $tmp/n.py "$@"; else x "$n" python3 $tmp/n.py "$@"; fi; }
for n in A B V O LAN; do py $n serve $n & done
py NET serve NET 8.8.4.4 &
sleep 1
mac_of() { sed -n 's/.*link\/ether \([0-9a-f:]*\).*/\1/p'; }  # not /sys: that shows the outer namespace
B_mac=$(ip -n B link show eth0 2>/dev/null | mac_of) gw_mac=$(ip link show vmbrsbx 2>/dev/null | mac_of)
fresh() { ip neigh flush dev vmbrsbx; for n in A B V O; do ip -n $n neigh flush dev eth0; done; }

normal() {
	local n ip
	fresh
	for n in A:10 B:11 V:12 O:200; do
		ip=10.10.0.${n#*:} n=${n%:*}
		want NET "$(py $n tcp 8.8.4.4)" "$n to the internet, TCP"
		want answer "$(py $n ask 8.8.4.4)" "$n to the internet, UDP (DNS)"
		want $n "$(py node tcp $ip)" "node to $n (sbx ssh)"
		want nobody "$(py $n tcp 10.10.0.1)" "$n to the node"
		want nobody "$(py $n tcp 192.168.1.20)" "$n to the LAN"
		[ $n = B ] || want nobody "$(py $n tcp 10.10.0.11)" "$n to sandbox B"
	done
}
spoof() { # SRC VICTIM DST DPORT: does VICTIM get something on port 5000
	py "$2" listen 5000 >$tmp/o & local p=$!; sleep .5
	py A spoof "$1" "$3" "$4"; wait $p; cat $tmp/o
}
takeover() { # VICTIM IP: who answers the node on IP after A claims it
	fresh; py node tcp "$2" >/dev/null; sleep 1.5  # the node ignores a second ARP answer within 1 s
	ip -n A addr add "$2/32" dev eth0; py A arp "$2"; sleep .2
	py node tcp "$2"; ip -n A addr del "$2/32" dev eth0
}
stolen_mac() { # who answers on B's address after A sent from B's MAC, and did A see the traffic
	fresh; py node tcp 10.10.0.11 >/dev/null
	py A sniff 10.10.0.11 >$tmp/o & local p=$!; sleep .5
	py A mac "$B_mac" "$gw_mac"; who=$(py node tcp 10.10.0.11); wait $p; saw=$(cat $tmp/o)
	py B ask 8.8.4.4 >/dev/null  # B speaks, so a learning bridge finds it again
}
attacks() { # LAN-reached B-reached node-reached B's-owner O's-owner after-MAC-theft A-saw
	want "$1" "$(spoof 192.168.1.20 LAN 8.8.4.4 9999)" "A opens LAN host to an outside server (forged source)"
	want "$2" "$(spoof 10.10.0.11 B 8.8.4.4 9999)" "A opens sandbox B to an outside server (forged source)"
	want "$3" "$(node_flow)" "A forges a packet into the node's own LAN connection"
	want "$4" "$(takeover B 10.10.0.11)" "who answers on B's address after A claims it by ARP"
	want "$5" "$(takeover O 10.10.0.200)" "who answers on O's address after A claims it by ARP"
	stolen_mac
	want "$6" "$who" "who answers on B's address after A sends from B's MAC"
	want "$7" "$saw" "A sees packets meant for B"
}
node_flow() { # the node talks to LAN:5000 from its port 5405; A forges the LAN host's answer
	python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("192.168.1.10", 5405)); s.settimeout(2)
s.sendto(b"x", ("192.168.1.20", 5000))
try: s.recvfrom(99); print("reached")
except OSError: print("nothing")' >$tmp/o & local p=$!; sleep .5
	py A spoof 192.168.1.20 192.168.1.10 5405; wait $p; cat $tmp/o
}

if [ $# -gt 0 ]; then
	phase=given; nft -f "$1"
	normal; attacks nothing nothing nothing B O B nothing
	[ $fail = 0 ] && echo PASS || echo FAIL
	exit $fail
fi
sh "$here/proxmox/install.sh" --rules 10.10.0 vmbr0 >$tmp/rules
nft -f $tmp/rules
phase=control
nft flush chain bridge sbx_iso prerouting; nft flush chain bridge sbx_iso output
attacks reached reached reached A A nobody reached
phase=guard
nft -f $tmp/rules  # also what an upgrade does: replaces live tables
ip link set vmbrsbx type bridge ageing_time 0
normal; attacks nothing nothing nothing B O B nothing
phase=again; normal
[ $fail = 0 ] && echo PASS || echo FAIL
exit $fail
