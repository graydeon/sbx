#!/usr/bin/env bash
# Install sbx into ~/.local/share/sbx with a link in ~/.local/bin.
#   curl -fsSL https://raw.githubusercontent.com/graydeon/sbx/main/install.sh | bash
set -euo pipefail

VERSION=${VERSION:-v0.2.1}
BASE=${BASE:-https://raw.githubusercontent.com/graydeon/sbx/$VERSION}
DEST=$HOME/.local/share/sbx

files=(
    sbx smoke.sh config.example
    proxmox/install.sh proxmox/make-template.sh proxmox/sbx-reap proxmox/sbx.nft
    libvirt/sbx-inet-only.xml libvirt/sbx-net.xml libvirt/sbx-reap.service libvirt/sbx-reap.timer
)

die() { echo "install.sh: $*" >&2; exit 1; }

for cmd in bash jq ssh flock curl; do
    command -v "$cmd" >/dev/null || die "$cmd not found (Debian/Ubuntu: sudo apt install $([ "$cmd" = flock ] && echo util-linux || echo "$cmd"))"
done

mkdir -p "$DEST" "$HOME/.local/bin"
self=${BASH_SOURCE[0]:-}
if [[ $self == */* ]] && [ -f "$(dirname "$self")/sbx" ]; then
    dir=$(cd "$(dirname "$self")" && pwd)
    for f in "${files[@]}"; do
        install -D -m 644 "$dir/$f" "$DEST/$f"
    done
else
    for f in "${files[@]}"; do
        mkdir -p "$DEST/$(dirname "$f")"
        curl -fsSL "$BASE/$f" -o "$DEST/$f"
    done
fi
chmod 755 "$DEST/sbx" "$DEST/smoke.sh" "$DEST/proxmox/install.sh" "$DEST/proxmox/make-template.sh" "$DEST/proxmox/sbx-reap"
ln -sf "$DEST/sbx" "$HOME/.local/bin/sbx"

if [ ! -f "$HOME/.config/sbx/config" ]; then
    mkdir -p "$HOME/.config/sbx"
    install -m 600 "$DEST/config.example" "$HOME/.config/sbx/config"
    echo "wrote $HOME/.config/sbx/config; edit it for your nodes"
fi

case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) echo "note: ~/.local/bin is not on PATH; add this line to ~/.profile:"
       # shellcheck disable=SC2016 # printed as is
       echo '  export PATH="$HOME/.local/bin:$PATH"' ;;
esac

cat <<EOF
sbx installed to $DEST ($HOME/.local/bin/sbx)
next, on each Proxmox node (see README for the full setup):
  ssh root@pve1 mkdir -p /root/sbx
  scp $DEST/proxmox/* root@pve1:/root/sbx/
  ssh root@pve1 sh /root/sbx/install.sh <your subnet /24 prefix, e.g. 10.10.0> <uplink, e.g. vmbr0>
once the nodes and config are set up, prove the isolation on live sandboxes:
  sbx verify
EOF
