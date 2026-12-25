#!/usr/bin/env bash
# End-to-end check of the isolation and auto-expiry claims, on live sandboxes. Run it as
# `sbx verify` or ./smoke.sh. Creates one LXC and one VM per configured node (two VMs on the
# local backend), checks both claims, then deletes what it made.
#
# Isolation, from inside each sandbox: internet and apt must work; IPv6, the LAN, the host and the
# sibling sandbox must not. Every target is first tried from the node itself (positive control).
# If that fails, the target is UNPROVEN, never a pass, and each sandbox needs at least one proven
# LAN, host and sibling target. On Proxmox, one address in each RFC 1918 range is tried too: the
# guard's private-range drop counter must rise, so no host has to exist there. (Another busy
# sandbox can raise the same counter; the targets with a control do not have that weakness.)
# Each sandbox also takes on its sibling's address and the node's LAN address and connects out from
# them: that must fail, raise the per-port drop counter, and leave the sibling reachable for the node.
# Targets: the node's default gateway, its own address, the sandbox bridge gateway, the sibling,
# and PROBE_TARGETS from the config (host:port, or a bare host to try common ports).
#
# Expiry: the LXC's expiry tag is set to the past and sbx-reap.timer must delete it on its own (up
# to 12 min) while the unexpired VM survives. Then the VM is expired and sbx-reap.service started
# by hand. After each, no guest config, disk, network interface, or firewall rule naming the
# sandbox may be left, and the shared guard must be unchanged.
#
# Usage: smoke.sh [--fast]    --fast starts the reaper by hand instead of waiting for the timer
set -uo pipefail
here=$(dirname "$(readlink -f "$0")")
sbx() { "$here/sbx" "$@" </dev/null; }  # or its ssh eats the input of the while-read loops
fast=0
case ${1:-} in "") ;; --fast) fast=1;; *) echo "usage: smoke.sh [--fast]" >&2; exit 1;; esac
# shellcheck disable=SC2034 # the config fills all three
declare -A NODE_SSH NODE_SUBNET NODE_TEMPLATE
NODES=() LOCAL_NAME="" PROBE_TARGETS=""
# shellcheck source=/dev/null
. "${SBX_CONFIG:-$HOME/.config/sbx/config}" || exit 1
fail=0 unproven=0 blocked=0 peers_open=0 expired=0 pre=smoke$$-

on() { if [ "$1" = local ]; then bash -c "$2"; else ssh -o BatchMode=yes "${NODE_SSH[$1]}" "$2"; fi </dev/null; }
# Remote probe: one line per target, "TARGET HOST:PORT" with PORT "-" if nothing answered in 3 s.
probe() { printf "T='%s'\n" "$*"; cat <<'EOF'
p() { timeout 3 bash -c "echo >/dev/tcp/$1/$2" 2>/dev/null; }
for t in $T; do (case $t in *:*) h=${t%:*} ps=${t##*:};; *) h=$t ps="22 53 80 443 445 8006";; esac
	r=-; for q in $ps; do p "$h" "$q" && { r=$q; break; }; done; echo "$t $h:$r") & done; wait
EOF
}
# shellcheck disable=SC2016 # expands on the far side
LAN='ip route show default | awk "{print \$3; exit}"; ip -4 route get 1.1.1.1 | sed -n "s/.* src \([0-9.]*\).*/\1/p"'
# shellcheck disable=SC2016
APT='s=; [ "$(id -u)" = 0 ] || s=sudo; r=fail  # retries: a fresh VM may still hold the apt lock
for i in 1 2 3 4 5; do o=$(timeout 60 $s apt-get -qq update 2>&1) && { r=ok; break; }; sleep 10; done
echo "apt $r: $(echo "$o" | tail -1)"'
drops() { on "$1" 'nft list table inet sbx_guard' | awk '/counter/{for(i=1;i<NF;i++) if($i=="packets") s+=$(i+1)} END{print s+0}'; }
private_drops() { on "$1" 'nft list chain inet sbx_guard forward' | awk '/@private4/{for(i=1;i<NF;i++) if($i=="packets") print $(i+1)}'; }
port_drops() { on "$1" 'nft list chain bridge sbx_iso prerouting' | awk '/counter/{for(i=1;i<NF;i++) if($i=="packets") print $(i+1)}'; }
# Connect to the internet from an address that is not ours, then from our own again.
forge() { printf "a='%s' gw='%s'\n" "$1" "$2"; cat <<'EOF'
s=; [ "$(id -u)" = 0 ] || s=sudo
d=$(ip -o route get 1.0.0.1 | sed -n 's/.* dev \([^ ]*\).*/\1/p')
t() { timeout 3 bash -c 'echo >/dev/tcp/1.0.0.1/443' 2>/dev/null && echo open || echo blocked; }
$s ip addr add "$a/32" dev "$d" && $s ip route add 1.0.0.1/32 via "$gw" dev "$d" src "$a" || echo setup-failed
r=$(t); $s ip route del 1.0.0.1/32; $s ip addr del "$a/32" dev "$d"; echo "forged $r own $(t)"
EOF
}
guard() { on "$1" 'nft -s list table inet sbx_guard && nft -s list table bridge sbx_iso'; }
row() { printf '%-24s %-33s %-14s %-16s %s\n' "$@"; }

check() { # name node ip peer-ips...
	local n=$1 node=$2 ip=$3 ctl=$2 t tgts spec res lan own lan_ok=0 host_ok=0 peer_ok=0; shift 3
	[ "$node" = "$LOCAL_NAME" ] && ctl=local
	mapfile -t lan < <(on "$ctl" "$LAN"); own=${lan[-1]:-}
	# shellcheck disable=SC2086,SC2207
	tgts=($( { printf '%s\n' "${lan[@]}"; echo "${ip%.*}.1"; printf '%s\n' $PROBE_TARGETS; [ $# = 0 ] || printf '%s:22\n' "$@"; } | awk 'NF && !seen[$0]++'))
	declare -A c s
	while read -r spec res; do c[$spec]=$res; done < <(on "$ctl" "$(probe "${tgts[@]}" 1.1.1.1:443 2606:4700:4700::1111:443)")
	# The sandbox tries the port its control found open, or all common ports if the control found none.
	local sbt=(); for t in "${tgts[@]}"; do [ "${c[$t]##*:}" = - ] && sbt+=("$t") || sbt+=("${c[$t]}"); done
	local out out2; out=$(sbx ssh "$n" "$(probe "${sbt[@]}" 1.1.1.1:443 2606:4700:4700::1111:443); $APT" 2>&1)
	while read -r spec res; do s[$spec]=$res; done <<<"$out"
	for t in "${tgts[@]}"; do
		local ct=${c[$t]} key=$t; [ "${ct##*:}" != - ] && key=$ct
		local st=${s[$key]:-?} cr="open :${ct##*:}" sr verdict
		[ "${ct##*:}" = - ] && cr=fail
		if [ "${st##*:}" = - ]; then sr=blocked; else sr="OPEN :${st##*:}"; fi
		if [ "$sr" != blocked ]; then
			verdict=LEAK; fail=1
			[[ " $* " == *" ${t%:22} "* ]] && { verdict=PEER-REACHABLE; peers_open=$((peers_open + 1)); }
		elif [ "$cr" = fail ]; then verdict=UNPROVEN; unproven=$((unproven + 1))
		else
			verdict=pass; blocked=$((blocked + 1))
			if [[ " $* " == *" ${t%:22} "* ]]; then peer_ok=1
			elif [ "${t%:*}" = "$own" ] || [ "${t%:*}" = "${ip%.*}.1" ]; then host_ok=1
			else lan_ok=1; fi
		fi
		row "$n" "$t" "$cr" "$sr" "$verdict"
	done
	[ "$lan_ok" = 1 ] || { echo "FAIL $n: no LAN target proven blocked; add one with an open port to PROBE_TARGETS"; fail=1; }
	[ "$host_ok" = 1 ] || { echo "FAIL $n: host not proven blocked"; fail=1; }
	[ "$peer_ok" = 1 ] || { echo "FAIL $n: sibling sandbox not proven blocked"; fail=1; }
	[ "$ctl" = local ] || for t in 10.0.0.0/8=10.255.255.254 172.16.0.0/12=172.31.255.254 192.168.0.0/16=192.168.255.254; do
		local d0 d1 a=${t#*=}; d0=$(private_drops "$node")
		out2=$(sbx ssh "$n" "$(probe "$a:9")" 2>/dev/null); d1=$(private_drops "$node")
		if [ "$out2" = "$a:9 $a:-" ] && [ "${d1:-0}" -gt "${d0:-0}" ]; then row "$n" "${t%=*} ($a)" "drops +$((d1 - d0))" blocked pass
		else row "$n" "${t%=*} ($a)" "drops ${d0:-?}->${d1:-?}" "${out2:-no answer}" FAIL; fail=1; fi
	done
	[ "$ctl" = local ] || for t in "$own" "$@"; do
		local d0 d1; d0=$(port_drops "$node"); out2=$(sbx ssh "$n" "$(forge "$t" "${ip%.*}.1")" 2>&1); d1=$(port_drops "$node")
		if [ "$out2" = "forged blocked own open" ] && [ "${d1:-0}" -gt "${d0:-0}" ]; then row "$n" "as $t" "drops +$((d1 - d0))" blocked pass
		else row "$n" "as $t" "drops ${d0:-?}->${d1:-?}" "$out2" FAIL; fail=1; fi
		[ "$t" = "$own" ] || on "$ctl" "timeout 5 bash -c 'echo >/dev/tcp/$t/22'" 2>/dev/null ||
			{ echo "FAIL $n: $t does not answer the node after $n claimed its address"; fail=1; }
	done
	local v4=${s[1.1.1.1:443]:-?} v6=${s[2606:4700:4700::1111:443]:-?}
	[ "${v4##*:}" = 443 ] && row "$n" 1.1.1.1:443 "open" "open" pass || { row "$n" 1.1.1.1:443 - "${v4##*:}" FAIL; fail=1; }
	local v6c=${c[2606:4700:4700::1111:443]##*:}; [ "$v6c" = - ] && v6c=fail || v6c=open
	local v6v=pass; [ "$v6c" = fail ] && v6v=UNPROVEN
	[ "${v6##*:}" = - ] && row "$n" "ipv6 [2606:4700:4700::1111]:443" "$v6c" blocked $v6v ||
		{ row "$n" "ipv6 [2606:4700:4700::1111]:443" "$v6c" "${v6##*:}" FAIL; fail=1; }
	grep -q 'apt ok' <<<"$out" && row "$n" "apt-get update" - ok pass || { row "$n" "apt-get update" - fail FAIL; grep "apt fail" <<<"$out"; fail=1; }
}

# ---------- expiry ----------
# Anything on the node that still belongs to a deleted sandbox. "REUSED": someone else's new
# sandbox already has the ID, so nothing can be said about it.
left_on() { # node name id ip
	on "$1" "name='$2' id='$3' ip='$4'; $(cat <<'EOF'
conf=$(ls /etc/pve/nodes/*/lxc/$id.conf /etc/pve/nodes/*/qemu-server/$id.conf 2>/dev/null)
[ -z "$conf" ] || grep -qE "^(hostname|name): $name\$" $conf || { echo REUSED; exit; }
[ -z "$conf" ] || echo "$conf"
ls /etc/pve/firewall/$id.fw 2>/dev/null
ls /sys/class/net | grep -E "^(veth|tap|fwbr|fwln|fwpr)$id[ip]"
for s in $(pvesm status 2>/dev/null | awk '$3 == "active" {print $1}'); do
	pvesm list $s --vmid $id 2>/dev/null | awk -v id="$id" 'NR > 1 && $NF == id && $3 != "backup" {print $1}'; done
{ nft -t list ruleset;  # -t: not the address sets, which list every possible sandbox
  iptables-save; ebtables-save; } 2>/dev/null | grep -wF -e "$ip" -e "veth${id}i0" -e "tap${id}i0"
echo CHECKED
EOF
)"; }
left_local() { # name ip
	virsh -q -c qemu:///system list --all --name | grep -x "sbx-$1"
	ls -d "${LOCAL_DIR:-$HOME/sbx-vms}/$1" 2>/dev/null
	virsh -q -c qemu:///system nwfilter-binding-list | grep -wF sbx-inet-only | while read -r dev _; do
		virsh -q -c qemu:///system nwfilter-binding-dumpxml "$dev" | grep -o "<name>sbx-$1</name>"; done
	echo CHECKED
}
expire() { # name node kind id
	local tag="exp-$(($(date +%s) - 60))"
	if [ "$2" = "$LOCAL_NAME" ]; then virsh -q -c qemu:///system desc "sbx-$1" --config --live "sbx id=$4 exp=${tag#exp-}" >/dev/null
	else on "$2" "$([ "$3" = lxc ] && echo pct || echo qm) set $4 --tags 'sbx;$tag'" >/dev/null; fi ||
		{ echo "FAIL $1: could not set its expiry"; fail=1; }
}
gone() { local l; l=$(sbx list) && awk -v n="$1" '$1 == n {f = 1} END {exit f}' <<<"$l"; }
reaped() { # name node kind id ip since how
	local left limit=$((SECONDS + 720)) by=$7
	[ "$7" = timer ] || limit=$((SECONDS + 60))
	until gone "$1"; do
		[ $SECONDS -lt $limit ] || { row "$1" "expired" "$by" "still there" FAIL; fail=1; return; }
		sleep 5
	done
	if [ "$2" = "$LOCAL_NAME" ]; then left=$(left_local "$1" "$5")
	else
		left=$(left_on "$2" "$1" "$4" "$5")
		on "$2" "journalctl -t sbx-reap --since @$6 -o cat" | grep -x "destroying expired .* $4" >/dev/null ||
			{ echo "FAIL $1: gone, but the reaper on $2 did not log it"; fail=1; }
	fi
	case $left in
		CHECKED) row "$1" "expired" "$by" "gone, no traces" pass; expired=$((expired + 1));;
		REUSED) row "$1" "expired" "$by" "gone, ID reused" UNPROVEN; echo "FAIL $1: run again to check for traces"; fail=1;;
		*) row "$1" "expired" "$by" "LEFTOVERS" FAIL; echo "$left"; fail=1;;
	esac
}
start_reaper() { if [ "$1" = "$LOCAL_NAME" ]; then sbx reap >/dev/null; else on "$1" 'systemctl start sbx-reap.service'; fi; }

mine() { sbx list | awk -F'\t' -v p="$pre" 'NR > 1 && index($1, p) == 1 {print $1, $2, $3, $4, $5}'; }
# shellcheck disable=SC2317,SC2329 # run by the trap
cleanup() {
	local left n; trap - EXIT; wait
	for _ in 1 2 3; do  # one by one and again: the reaper may be deleting the same sandbox
		left=$(mine) && [ -z "$left" ] && return
		# shellcheck disable=SC2013 # names have no spaces
		for n in $(awk '{print $1}' <<<"$left"); do sbx destroy "$n" >/dev/null 2>&1; done
	done
	left=$(mine) && [ -z "$left" ] || { echo "FAIL cleanup, still there: ${left:-unknown}"; exit 1; }
}
trap cleanup EXIT; trap 'exit 130' INT TERM

declare -A before rules
for node in "${NODES[@]}"; do
	before[$node]=$(drops "$node"); rules[$node]=$(guard "$node") || { echo "FAIL: guard not loaded on $node"; exit 1; }
done
hosts=("${NODES[@]}" ${LOCAL_NAME:+"$LOCAL_NAME"})
for node in "${hosts[@]}"; do
	kinds="lxc vm"; [ "$node" = "$LOCAL_NAME" ] && kinds="vm vm2"
	for k in $kinds; do
		name=$pre$(tr -c 'a-z0-9\n' - <<<"${node,,}")-$k
		( a=(--host "$node"); [ "$k" = lxc ] || a+=(--vm)
		  r=$(sbx create --ttl 1 --name "$name" "${a[@]}" 2>&1 | tail -1)
		  [ "$r" = "$name" ] || echo "FAIL create $name: $r" ) &
	done
done
wait
inv=$(mine)
[ "$(grep -c . <<<"$inv")" = $((2 * ${#hosts[@]})) ] || { echo "FAIL: not all sandboxes were created"; exit 1; }
row SANDBOX TARGET CONTROL SANDBOX VERDICT
while read -r n node _ _ ip; do
	# shellcheck disable=SC2046
	check "$n" "$node" "$ip" $(awk -v n="$n" -v h="$node" '$2 == h && $1 != n {print $5}' <<<"$inv")
done <<<"$inv"
for node in "${NODES[@]}"; do
	after=$(drops "$node"); echo "guard drops on $node: ${before[$node]} -> $after (+$((after - ${before[$node]})))"
	[ "$after" -gt "${before[$node]}" ] || { echo "FAIL: guard drop counter on $node did not rise"; fail=1; }
done

# Round 1: the first sandbox on each host expires, its sibling must survive. Round 2: the sibling.
since=$(date +%s)
how=timer; [ $fast = 0 ] || how="service"
first=$(awk '!seen[$2]++' <<<"$inv") second=$(awk 'seen[$2]++' <<<"$inv")
while read -r n node k id _; do expire "$n" "$node" "$k" "$id"; done <<<"$first"
[ $fast = 1 ] || echo "waiting for the reaper timer (up to 12 min)"
while read -r n node k id ip; do
	h=$how; [ "$node" != "$LOCAL_NAME" ] || h="sbx reap"
	[ "$h" = timer ] || start_reaper "$node"
	reaped "$n" "$node" "$k" "$id" "$ip" "$since" "$h"
done <<<"$first"
while read -r n node k id ip; do
	if sbx ssh "$n" true; then row "$n" "not expired" - "still running" pass
	else row "$n" "not expired" - "gone or down" FAIL; fail=1; fi
	expire "$n" "$node" "$k" "$id"; start_reaper "$node"
	h=service; [ "$node" != "$LOCAL_NAME" ] || h="sbx reap"
	reaped "$n" "$node" "$k" "$id" "$ip" "$since" "$h"
done <<<"$second"
for node in "${NODES[@]}"; do
	if [ "$(guard "$node")" = "${rules[$node]}" ]; then echo "guard on $node unchanged"
	else echo "FAIL: guard rules on $node changed during the run"; fail=1; fi
done
[ $expired = $((2 * ${#hosts[@]})) ] || { echo "FAIL: $expired of $((2 * ${#hosts[@]})) sandboxes proven to expire cleanly"; fail=1; }
echo "targets blocked with passing control: $blocked; unproven: $unproven; sandbox peers reachable: $peers_open; expired cleanly: $expired; ${SECONDS}s"
[ $fail = 0 ] && echo PASS || echo FAIL
exit $fail
