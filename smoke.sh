#!/usr/bin/env bash
# End-to-end isolation check. Creates one sandbox per configured node and kind (plus the local
# backend), then from inside each: internet and apt must work; IPv6, the LAN, the hosts must not.
# Every LAN target is first tried from the node itself (positive control). If that fails, the
# target is UNPROVEN, never a pass. Targets: the node's default gateway, its own address, the
# sandbox bridge gateway, the other sandboxes on the node, and PROBE_TARGETS from the config
# (host:port, or a bare host to try common ports). Usage: ./smoke.sh   (cleans up after itself)
set -u
here=$(dirname "$(readlink -f "$0")")
sbx() { "$here/sbx" "$@"; }
declare -A NODE_SSH NODE_SUBNET NODE_TEMPLATE
NODES=() LOCAL_NAME="" PROBE_TARGETS=""
. "${SBX_CONFIG:-$HOME/.config/sbx/config}" || exit 1
fail=0 unproven=0 blocked=0 peers_open=0 boxes=()

on() { if [ "$1" = local ]; then bash -c "$2"; else ssh -o BatchMode=yes "${NODE_SSH[$1]}" "$2"; fi </dev/null; }
# Remote probe: one line per target, "TARGET HOST:PORT" with PORT "-" if nothing answered in 3 s.
probe() { printf "T='%s'\n" "$*"; cat <<'EOF'
p() { timeout 3 bash -c "echo >/dev/tcp/$1/$2" 2>/dev/null; }
for t in $T; do (case $t in *:*) h=${t%:*} ps=${t##*:};; *) h=$t ps="22 53 80 443 445 8006";; esac
	r=-; for q in $ps; do p "$h" "$q" && { r=$q; break; }; done; echo "$t $h:$r") & done; wait
EOF
}
LAN='ip route show default | awk "{print \$3; exit}"; ip -4 route get 1.1.1.1 | sed -n "s/.* src \([0-9.]*\).*/\1/p"'
APT='s=; [ "$(id -u)" = 0 ] || s=sudo; o=$(timeout 180 $s apt-get -qq update 2>&1) && echo "apt ok" || echo "apt fail: $(echo "$o" | tail -1)"'
drops() { on "$1" 'nft list table inet sbx_guard' | awk '/counter/{for(i=1;i<NF;i++) if($i=="packets") s+=$(i+1)} END{print s+0}'; }
row() { printf '%-22s %-28s %-14s %-12s %s\n' "$@"; }

check() { # name node ip peer-ips...
	local n=$1 node=$2 ip=$3 ctl=$2 t tgts spec res; shift 3
	[ "$node" = "$LOCAL_NAME" ] && ctl=local
	# shellcheck disable=SC2086,SC2207
	tgts=($( { on "$ctl" "$LAN"; echo "${ip%.*}.1"; printf '%s\n' $PROBE_TARGETS; [ $# = 0 ] || printf '%s:22\n' "$@"; } | awk 'NF && !seen[$0]++'))
	declare -A c s
	while read -r spec res; do c[$spec]=$res; done < <(on "$ctl" "$(probe "${tgts[@]}" 1.1.1.1:443 2606:4700:4700::1111:443)")
	# The sandbox tries the port its control found open, or all common ports if the control found none.
	local sbt=(); for t in "${tgts[@]}"; do [ "${c[$t]##*:}" = - ] && sbt+=("$t") || sbt+=("${c[$t]}"); done
	local out; out=$(sbx ssh "$n" "$(probe "${sbt[@]}" 1.1.1.1:443 2606:4700:4700::1111:443); $APT" 2>&1 </dev/null)
	while read -r spec res; do s[$spec]=$res; done <<<"$out"
	for t in "${tgts[@]}"; do
		local ct=${c[$t]} key=$t; [ "${ct##*:}" != - ] && key=$ct
		local st=${s[$key]:-?} cr="open :${ct##*:}" sr verdict
		[ "${ct##*:}" = - ] && cr=fail
		if [ "${st##*:}" = - ]; then sr=blocked; else sr="OPEN :${st##*:}"; fi
		if [[ " $* " == *" ${t%:22} "* ]]; then verdict=peer-blocked; [ "$sr" = blocked ] || { verdict=PEER-REACHABLE; peers_open=$((peers_open + 1)); fail=1; }
		elif [ "$sr" != blocked ]; then verdict=LEAK; fail=1
		elif [ "$cr" = fail ]; then verdict=UNPROVEN; unproven=$((unproven + 1))
		else verdict=pass; blocked=$((blocked + 1)); fi
		row "$n" "$t" "$cr" "$sr" "$verdict"
	done
	local v4=${s[1.1.1.1:443]:-?} v6=${s[2606:4700:4700::1111:443]:-?}
	[ "${v4##*:}" = 443 ] && row "$n" 1.1.1.1:443 "open" "open" pass || { row "$n" 1.1.1.1:443 - "${v4##*:}" FAIL; fail=1; }
	local v6c=${c[2606:4700:4700::1111:443]##*:}; [ "$v6c" = - ] && v6c=fail || v6c=open
	local v6v=pass; [ "$v6c" = fail ] && v6v=UNPROVEN
	[ "${v6##*:}" = - ] && row "$n" "ipv6 [2606:4700:4700::1111]:443" "$v6c" blocked $v6v ||
		{ row "$n" "ipv6 [2606:4700:4700::1111]:443" "$v6c" "${v6##*:}" FAIL; fail=1; }
	grep -q 'apt ok' <<<"$out" && row "$n" "apt-get update" - ok pass || { row "$n" "apt-get update" - fail FAIL; grep "apt fail" <<<"$out"; fail=1; }
}

declare -A before
for node in "${NODES[@]}"; do before[$node]=$(drops "$node"); done
for node in "${NODES[@]}" ${LOCAL_NAME:+"$LOCAL_NAME"}; do
	kinds="lxc vm"; [ "$node" = "$LOCAL_NAME" ] && kinds=vm
	for k in $kinds; do
		name=smoke-$(tr -c 'a-z0-9\n' - <<<"${node,,}")-$k
		( a=(--host "$node"); [ $k = vm ] && a+=(--vm)
		  r=$(sbx create --ttl 1 --name "$name" "${a[@]}" 2>&1 | tail -1)
		  [ "$r" = "$name" ] || echo "FAIL create $name: $r" ) &
	done
done
wait
inv=$(sbx list | awk -F'\t' 'NR>1 && $1 ~ /^smoke-/ {print $1, $2, $5}')
[ "$(wc -l <<<"$inv")" -ge 1 ] && [ -n "$inv" ] || { echo "FAIL: no smoke sandboxes"; exit 1; }
row SANDBOX TARGET CONTROL SANDBOX VERDICT
while read -r n node ip; do
	# shellcheck disable=SC2046
	check "$n" "$node" "$ip" $(awk -v n="$n" -v h="$node" '$2 == h && $1 != n {print $3}' <<<"$inv")
done <<<"$inv"
for node in "${NODES[@]}"; do
	after=$(drops "$node"); echo "guard drops on $node: ${before[$node]} -> $after (+$((after - ${before[$node]})))"
	[ "$after" -gt "${before[$node]}" ] || { echo "FAIL: guard drop counter on $node did not rise"; fail=1; }
done
sbx list | awk 'NR>1 && $1 ~ /^smoke-/ {print $1}' | xargs -r "$here/sbx" destroy >/dev/null
left=$(sbx list | grep -c '^smoke-')
[ "$left" = 0 ] || { echo "FAIL cleanup: $left left"; fail=1; }
echo "LAN targets blocked with passing control: $blocked; unproven: $unproven; sandbox peers reachable: $peers_open; ${SECONDS}s"
[ $fail = 0 ] && echo PASS || echo FAIL
exit $fail
