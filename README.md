![sbx: a sandbox reaches the internet, not your LAN, the host, or other sandboxes](assets/banner.png)

# sbx: throwaway internet-only sandboxes on Proxmox

`sbx` gives an AI agent (or you) a fresh Debian 13 LXC container or VM on your Proxmox VE
host in under a minute. The sandbox reaches the internet and nothing else: not your LAN, not
the Proxmox host, not other sandboxes, not other private ranges. It deletes itself when its
time runs out.

It is one bash script on the machine you work from, plus a firewall table, a bridge and a
reaper timer on each Proxmox node.

## Tested

The isolation claim is proven, not assumed. `smoke.sh` creates one sandbox per node and
kind, runs a positive control against every LAN target from the node, then probes the same
targets from inside the sandbox and reads the guard drop counters before and after.

Across 5 sandboxes that is 75 LAN probes, 0 leaks. 61 probes were blocked with a passing
positive control; 14 had no reachable control (the nodes have no Tailscale, no IPv6, and no
route to each other's sandbox subnets), so those count as unproven, not as passes.

The first full run of this test did find a real gap: sandboxes on the same node could reach
each other, because traffic between ports of the sandbox bridge is bridged and never passes
through the `inet` hooks. One bridge rule, `bridge sbx_iso`, drops it. `smoke.sh` now fails
if any peer is reachable.

Timings on the author's hardware: an LXC is SSH-ready 34.2s after `sbx create`, a VM 48.0s.
On a fresh nested-KVM test box running Proxmox VE 9.2 on Debian 13, 39.6s and 67.7s, and
about 3.5 minutes from a blank Proxmox install to the first sandbox.

## Requirements

- Proxmox VE 9 (Debian 13), one node or a cluster, with root SSH key login from the machine
  running sbx (`ssh root@NODE true` must work without a prompt; connect once to accept the
  host key). Tested on Proxmox VE 9.2: a two-node cluster on ZFS, and a single node with
  directory storage installed on plain Debian 13.
- A storage for sandbox disks that allows container and VM images (content `rootdir,images`).
- On that machine: `bash`, `jq`, `ssh`, `flock`.

## Setup

```bash
curl -fsSL https://raw.githubusercontent.com/graydeon/sbx/main/install.sh | bash
```

Or read it first: `curl -fsSLO https://raw.githubusercontent.com/graydeon/sbx/main/install.sh`, look at it, then `bash install.sh`.
From a clone: `git clone https://github.com/graydeon/sbx && cd sbx && ./install.sh`, or put it on PATH by hand with `ln -s "$PWD/sbx" ~/.local/bin/sbx`. The steps below say `proxmox/`; with the installer that tree is at `~/.local/share/sbx/proxmox/`.

1. Make the sandbox key on the machine running sbx. It only opens sandboxes.
   `ssh-keygen -t ed25519 -N '' -f ~/.ssh/sbx_ed25519`
2. On each node, install the bridge, guard and reaper. Give each node its own unused /24
   (first three octets) and the bridge or NIC that carries its internet route (default `vmbr0`):
   `ssh root@pve1 mkdir -p /root/sbx && scp proxmox/* root@pve1:/root/sbx/ && ssh root@pve1 sh /root/sbx/install.sh 10.10.0 vmbr0`
3. Download the LXC template on each node:
   `ssh root@pve1 'pveam update && pveam available --section system | grep debian-13-standard.*amd64'`, then
   `ssh root@pve1 pveam download local debian-13-standard_<version>_amd64.tar.zst`
4. Build the VM template on each node with an unused VMID outside 900-989 and a storage
   that holds VM disks (it downloads and SHA512-checks the Debian 13 cloud image):
   `ssh root@pve1 sh /root/sbx/make-template.sh 990 local-zfs`
5. Write the config (the installer already copied `config.example` to `~/.config/sbx/config`;
   from a clone: `mkdir -p ~/.config/sbx && cp config.example ~/.config/sbx/config`), then
   set the nodes, their ssh targets, subnets and template IDs. If your storage is not
   `local-zfs`, set `ROOTFS_STORAGE`. On a small host, lower `RESERVE_MEM` and `RESERVE_DISK`.
   sbx can run on the node itself with `NODE_SSH[pve1]=root@localhost`.
6. Run `./smoke.sh` (with the installer: `~/.local/share/sbx/smoke.sh`). It creates one sandbox per node and kind, proves each one reaches the
   internet but not your network, prints a table and cleans up. Add your own LAN hosts to
   `PROBE_TARGETS` in the config so it tests them too.

## Commands

```
sbx create [--host NODE] [--vm] [--cpu N] [--mem MB] [--disk GB] [--ttl HOURS] [--name NAME]
sbx list                  # NAME HOST KIND ID IP STATUS EXPIRES CPU MEM
sbx ssh NAME [CMD...]     # root in LXC; user "sbx" with passwordless sudo in VMs
sbx cp SRC DST            # NAME:/path on the remote side
sbx ip NAME               # "IP via JUMPHOST"
sbx extend NAME HOURS
sbx destroy NAME...
```

`create` prints the name once SSH answers. Defaults: LXC on the first node, 2 CPU, 2048 MB,
16 GB, 8 hours. Limits and defaults are in the config. `sbx ssh` jumps through the node.
To reach a web UI in a sandbox, tunnel it: `ssh -J root@pve1 -L 8080:localhost:8080 root@IP`
with `-i ~/.ssh/sbx_ed25519`.

## LXC or VM

- LXC (default): starts fastest, lightest. Unprivileged, nesting on, so Docker works.
  It shares the host kernel.
- `--vm`: Debian 13 cloud VM with its own kernel. Use it for code you really distrust,
  kernel modules, nested KVM, or anything that fails in LXC.

## What the guard does

Sandboxes sit on bridge `vmbrsbx`; nft tables `inet sbx_guard` and `bridge sbx_iso` on the
node decide:

- Allowed: new outbound IPv4 connections to public addresses through the uplink, NATed to the
  node's address, and their replies.
- Blocked: anything to the node itself, any port, including the bridge gateway.
- Blocked: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 (CGNAT, Tailscale),
  169.254.0.0/16, 127.0.0.0/8, 0.0.0.0/8, 224.0.0.0/3, and all IPv6.
- Blocked: new connections into a sandbox from anywhere but the node.
- Blocked: sandbox to sandbox on the same node. That traffic is bridged and never routed, so
  `bridge sbx_iso` drops every frame forwarded between two ports of `vmbrsbx`.

Drops are counted: `nft list table inet sbx_guard` and `nft list table bridge sbx_iso` on the
node.

## Reaper

Each sandbox carries an `exp-<epoch>` tag. `sbx-reap.timer` on every node destroys expired
sandboxes every 10 minutes. It and sbx only ever touch VMIDs in the configured range
(900-989) that carry the `sbx` tag; every Proxmox query filters on that range first.
`sbx extend` pushes the expiry out.

## Rules for agents

- Use `sbx` for every sandbox. Do not run `pct`, `qm` or `virsh` against anything else, and
  do not change host networking, storage or other guests.
- Untrusted code, images and installers run inside a sandbox, never on a host.
- Do not put secrets in a sandbox you would not post publicly.
- Destroy what you made when you are done.

## Limits

- LXC shares the host kernel. A kernel exploit escapes it. Use `--vm` for code you really
  distrust.
- Sandboxes have full outbound internet and share your public IP. Anything you put in one
  can leave. Your own public IP and its port forwards are reachable like any internet host.
- SSH host keys are not checked (the sandboxes are new every time).
- Only RFC 1918, CGNAT, link-local, loopback and multicast IPv4 plus all IPv6 are blocked.
  A LAN on other addresses (public ranges, 198.18.0.0/15 and so on) is not covered.
- Several nodes must be in one cluster. Only SSH as root is supported, not API tokens.
- Not covered: other hypervisors, desktop or VNC sandboxes, egress allowlists.

## Local libvirt backend (experimental)

Tested on one machine only. Runs VM sandboxes on the machine running sbx, behind a libvirt
NAT network `sbx` and nwfilter `sbx-inet-only` with the same block list.

1. Needs libvirt (`qemu:///system` access), `virt-install`, `qemu-img`, `genisoimage`, `curl`.
2. Set `LOCAL_NAME` and an unused `LOCAL_SUBNET` in the config, then `sbx setup-local`.
3. Reaper: `cp libvirt/sbx-reap.* ~/.config/systemd/user/ && systemctl --user enable --now sbx-reap.timer`
   (expects sbx at `~/.local/bin/sbx`).

Use `sbx create --host LOCAL_NAME`. Some hosts reset-loop at boot without a VGA device, so
VMs get one even though they are headless.

## Files

- `sbx`: the CLI. `config.example`: the config.
- `proxmox/`: node install (`install.sh`, `sbx.nft`, `sbx-reap`, `make-template.sh`).
  `install.sh` lists the undo steps.
- `libvirt/`: the experimental local backend.
- `smoke.sh`: end-to-end isolation check.

Also by me: [homenet](https://github.com/graydeon/homenet) · [dibs](https://github.com/graydeon/dibs) · [Mousa](https://github.com/graydeon/mousa)

## License

MIT
