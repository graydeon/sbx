#!/usr/bin/env bash
# Static checks; CI runs the same script. Needs shellcheck, xmllint, nft and the libvirt schemas
# (Debian/Ubuntu: shellcheck libxml2-utils nftables libvirt0). Touches no live firewall.
# Isolation itself needs a Proxmox node: see smoke.sh.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
schemas=${LIBVIRT_SCHEMAS:-/usr/share/libvirt/schemas}

shellcheck sbx smoke.sh check.sh install.sh proxmox/install.sh proxmox/make-template.sh proxmox/sbx-reap
echo "ok shellcheck"

for f in sbx-inet-only:nwfilter sbx-net:network; do
	sed 's/@SUBNET@/10.10.9/g' "libvirt/${f%:*}.xml" >"$tmp/x.xml"
	xmllint --noout --relaxng "$schemas/${f#*:}.rng" "$tmp/x.xml" >"$tmp/err" 2>&1 || { cat "$tmp/err"; exit 1; }
	echo "ok libvirt/${f%:*}.xml against ${f#*:}.rng"
done

# -c checks without loading, but still needs net admin: use a throwaway network namespace.
nft=(nft); [ "$(id -u)" = 0 ] || nft=(unshare -rn nft)
"${nft[@]}" -c -f proxmox/sbx.nft
echo "ok proxmox/sbx.nft"

grep -oE '([0-9]+\.){3}[0-9]+/[0-9]+' proxmox/sbx.nft | sort -u >"$tmp/nft"
sed -n "s/.*dstipaddr='\([0-9.]*\)' dstipmask='\([0-9]*\)'.*/\1\/\2/p" libvirt/sbx-inet-only.xml | sort -u >"$tmp/xml"
[ -s "$tmp/nft" ] || { echo "no ranges found in proxmox/sbx.nft"; exit 1; }
diff "$tmp/nft" "$tmp/xml"
echo "ok both firewall templates block the same ranges"
