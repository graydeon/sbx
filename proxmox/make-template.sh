#!/bin/sh
# Build the sbx VM template on a Proxmox VE node from the Debian 13 cloud image. As root on the node:
#   sh make-template.sh ID STORAGE      e.g. sh make-template.sh 990 local-zfs
# ID: unused VMID outside the sandbox range; put it in the sbx config as NODE_TEMPLATE.
# STORAGE: storage for the template disk (sandbox VMs are linked clones on it).
set -eu
id=${1:?usage: make-template.sh ID STORAGE} st=${2:?usage: make-template.sh ID STORAGE}
u=https://cloud.debian.org/images/cloud/trixie/latest f=debian-13-generic-amd64.qcow2 d=/var/lib/vz/template/iso
# Before anything is made: a wrong name found later leaves a half-built VM that blocks the next run.
pvesm status --storage "$st" --content images >/dev/null 2>&1 || {
	echo "make-template.sh: no storage $st that holds VM disks; these do:" >&2
	pvesm status --content images >&2; exit 1; }
mkdir -p $d
if [ ! -f $d/$f ]; then
	curl -fsSL -o $d/$f.part $u/$f
	(cd $d && curl -fsSL $u/SHA512SUMS | grep " $f\$" | sed "s/$f\$/$f.part/" | sha512sum -c -)
	mv $d/$f.part $d/$f
fi
qm create "$id" --name sbx-tmpl-debian13 --ostype l26 --cpu host --cores 2 --memory 2048 \
	--net0 virtio,bridge=vmbrsbx --scsihw virtio-scsi-single \
	--serial0 socket --vga serial0 --tags sbx-template --onboot 0
qm set "$id" --scsi0 "$st:0,import-from=$d/$f,discard=on,ssd=1"
qm set "$id" --ide2 "$st:cloudinit" --boot order=scsi0
qm template "$id"
echo "template $id ready"
