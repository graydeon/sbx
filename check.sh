#!/usr/bin/env bash
# Static checks; CI runs the same script. Needs shellcheck, xmllint, nft and the libvirt schemas
# (Debian/Ubuntu: shellcheck libxml2-utils nftables libvirt0). Touches no live firewall.
# The firewall is tested by nettest.sh, isolation on a real Proxmox node by smoke.sh.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
schemas=${LIBVIRT_SCHEMAS:-/usr/share/libvirt/schemas}

shellcheck sbx smoke.sh check.sh nettest.sh install.sh proxmox/install.sh proxmox/make-template.sh proxmox/sbx-reap
echo "ok shellcheck"

for f in sbx-inet-only:nwfilter sbx-net:network; do
	sed 's/@SUBNET@/10.10.9/g' "libvirt/${f%:*}.xml" >"$tmp/x.xml"
	xmllint --noout --relaxng "$schemas/${f#*:}.rng" "$tmp/x.xml" >"$tmp/err" 2>&1 || { cat "$tmp/err"; exit 1; }
	echo "ok libvirt/${f%:*}.xml against ${f#*:}.rng"
done

# -c checks without loading, but still needs net admin: use a throwaway network namespace.
nft=(nft); [ "$(id -u)" = 0 ] || nft=(unshare -rn nft)
"${nft[@]}" -c -f proxmox/sbx.nft
sh proxmox/install.sh --rules 10.10.0 vmbr0 >"$tmp/rules"
"${nft[@]}" -c -f "$tmp/rules"
echo "ok proxmox/sbx.nft"

grep -oE '([0-9]+\.){3}[0-9]+/[0-9]+' proxmox/sbx.nft | sort -u >"$tmp/nft"
sed -n "s/.*dstipaddr='\([0-9.]*\)' dstipmask='\([0-9]*\)'.*/\1\/\2/p" libvirt/sbx-inet-only.xml | sort -u >"$tmp/xml"
[ -s "$tmp/nft" ] || { echo "no ranges found in proxmox/sbx.nft"; exit 1; }
diff "$tmp/nft" "$tmp/xml"
echo "ok both firewall templates block the same ranges"

# What is piped into sbx ssh must reach the sandbox, and create must still send the public key.
# The stub ssh reads its input to the end, as the real one may.
mkdir "$tmp/bin"
cat >"$tmp/bin/ssh" <<EOF
#!/usr/bin/env bash
case "\$*" in
	*"wc -c") exec wc -c;;
	*"cat > /etc/sbx/sbx.pub") exec cat >"$tmp/key.got";;
	*pvesh*) cat >/dev/null; [ ! -e "$tmp/none" ] || { echo '[]'; exit; }
		echo '[{"vmid":900,"name":"a","node":"pve1","type":"lxc","status":"running","tags":"sbx;exp-1999999999","maxcpu":1,"maxmem":1}]';;
	*) cat >/dev/null;;
esac
EOF
chmod +x "$tmp/bin/ssh"; echo "ssh-ed25519 test" >"$tmp/key.pub"
cat >"$tmp/config" <<EOF
NODES=(pve1); NODE_SSH[pve1]=root@pve1; NODE_SUBNET[pve1]=10.10.0; NODE_TEMPLATE[pve1]=990; KEY=$tmp/key
EOF
run() { PATH="$tmp/bin:$PATH" HOME="$tmp" SBX_CONFIG="$tmp/config" ./sbx "$@"; }
got=$(head -c 3000000 /dev/zero | run ssh a wc -c)
[ "$got" = 3000000 ] || { echo "sbx ssh: 3000000 bytes piped in, $got arrived"; exit 1; }
touch "$tmp/none"
got=$(printf 'x\ny\n' | { read -r _; run create --name new >/dev/null; cat; })
[ "$got" = y ] || { echo "sbx create read the caller's input"; exit 1; }
cmp "$tmp/key.pub" "$tmp/key.got"
echo "ok sbx ssh passes its input on, sbx create leaves it alone and sends the key"

# A name that does not exist ends there: one line on stderr, exit 1, and no ssh or scp with an empty host.
rm "$tmp/none"
printf '#!/bin/sh\necho scp ran\n' >"$tmp/bin/scp"; chmod +x "$tmp/bin/scp"
for c in "ssh nope true" "cp nope:/x $tmp/" "ip nope" "extend nope 1" "destroy nope"; do
	# shellcheck disable=SC2086 # split into arguments on purpose
	got=$(run $c 2>&1 </dev/null) && rc=0 || rc=$?
	[ "$rc" = 1 ] && [ "$got" = "sbx: no sandbox nope" ] || { echo "sbx $c: exit $rc, $got"; exit 1; }
done
echo "ok a name that does not exist stops ssh, cp, ip, extend and destroy"

# A wrong storage name must stop make-template.sh before it makes a VM.
cat >"$tmp/bin/pvesm" <<'EOF'
#!/bin/sh
case "$*" in *--storage*) exit 255;; *) echo "local-lvm lvmthin active";; esac
EOF
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/curl"
printf '#!/bin/sh\necho qm ran\n' >"$tmp/bin/qm"; chmod +x "$tmp"/bin/*
got=$(PATH="$tmp/bin:$PATH" sh proxmox/make-template.sh 990 nope 2>&1) && rc=0 || rc=$?
[ "$rc" = 1 ] && [ "$got" = "make-template.sh: no storage nope that holds VM disks; these do:
local-lvm lvmthin active" ] || { echo "make-template.sh with a wrong storage: exit $rc, $got"; exit 1; }
echo "ok make-template.sh stops at a wrong storage name"
