![sbx: a sandbox reaches the internet, not your LAN, the host, or other sandboxes](assets/banner.png)

# sbx: throwaway internet-only sandboxes on Proxmox

`sbx` gives an AI agent (or you) a fresh Debian 13 LXC container or VM on your Proxmox VE
host in under a minute. The sandbox reaches the internet and nothing else: not your LAN, not
the Proxmox host, not other sandboxes, not other private ranges. It deletes itself when its
time runs out.

It is one bash script on the machine you work from, plus a firewall table, a bridge and a
reaper timer on each Proxmox node.

## Tested

`sbx verify` checks the isolation and expiry claims on live sandboxes; [Verify](#verify) says
how. Last full run, 2026-12-24, on a two-node Proxmox VE 9.2 cluster with one LXC and one VM per
node:

- All 16 LAN, host and sibling targets blocked, each reachable from the node on the same port.
- All 12 RFC 1918 range probes dropped and counted by the guard. Internet and apt worked in all 4.
- All 4 sandboxes deleted after expiry with nothing left behind: the 2 LXCs by the timer, the
  2 VMs by the same reaper started by hand. The unexpired siblings kept running.
- IPv6 is blocked but unproven, because the nodes have no IPv6 to compare with.

The first full run of `smoke.sh` found a real gap: sandboxes on the same node could reach
each other, because traffic between ports of the sandbox bridge is bridged and never passes
through the `inet` hooks. One bridge rule, `bridge sbx_iso`, drops it. `smoke.sh` now fails
if any peer is reachable.

That run predates the per-sandbox address check added after v0.2.0. The check was tested on 2026-12-25
on one throwaway Proxmox VE 9.3 node, itself a VM (nested KVM, directory storage):

- With the v0.2.0 node files, an LXC could send as a LAN host, as its sibling and into the node's own
  LAN connection, and could take over its sibling's address. After the upgrade all of that failed,
  from an LXC and from a VM.
- The upgrade ran with 2 LXCs, a VM and a guest that is not a sandbox attached. All kept their
  network, and connections opened before it stayed up. Everything came back after a node reboot.
- A full `sbx verify` passed with one LXC and one VM. An earlier run failed one check:
  `apt-get update` in the VM, while its first-boot upgrade still held the apt lock.
- On 2026-12-25 `sbx verify --fast` also passed on each node of a two-node cluster, one node at a
  time. One of them runs Docker, with containers up.
- Not tested with the new check: sandboxes on different nodes of a cluster, the Proxmox firewall
  turned on.

`nettest.sh` repeats the attacks in a simulated network, and CI runs it.

Timings on the author's hardware: an LXC is SSH-ready 34.2s after `sbx create`, a VM 48.0s.
On a fresh nested-KVM test box running Proxmox VE 9.2 on Debian 13, 39.6s and 67.7s, and
about 3.5 minutes from a blank Proxmox install to the first sandbox.

## Requirements

On each Proxmox node:

- Proxmox VE 9 on Debian 13, one node or a cluster. Tested on 9.2 with nftables 1.1.3: a
  two-node cluster on ZFS, and a single node with directory storage installed on plain Debian 13.
- Root SSH key login from the machine running sbx (`ssh root@NODE true` must work without a
  prompt; connect once to accept the host key).
- nftables with the `inet` and `bridge` families (Proxmox VE 9 has both). The guard is two
  tables of its own, loaded by `sbx-guard.service`. Nothing else may flush the ruleset after
  it: `/etc/nftables.conf` starts with `flush ruleset`, so after restarting
  `nftables.service`, run `systemctl restart sbx-guard`.
- The Proxmox firewall can stay off; the guard does not use it. Tested with it off. If it is
  on, its rules apply as well, so a sandbox may get less access, not more.
- An unused IPv4 /24 per node, and the name of the interface that carries the node's default
  route. `install.sh` turns on `net.ipv4.ip_forward`, adds bridge `vmbrsbx`, and installs `jq`
  if it is missing.
- A storage for sandbox disks that allows container and VM images (content `rootdir,images`).

On the machine running sbx: `bash`, `jq`, `ssh`, `flock`.

## Setup

```bash
curl -fsSL https://raw.githubusercontent.com/graydeon/sbx/main/install.sh | bash
```

Or read it first: `curl -fsSLO https://raw.githubusercontent.com/graydeon/sbx/main/install.sh`, look at it, then `bash install.sh`.
From a clone: `git clone https://github.com/graydeon/sbx && cd sbx && ./install.sh`, or put it on PATH by hand with `ln -s "$PWD/sbx" ~/.local/bin/sbx`. The steps below say `proxmox/`; with the installer that tree is at `~/.local/share/sbx/proxmox/`.

To upgrade, run the installer again; it keeps your config. Going from v0.1.0 to v0.2.0 needs no
change on the nodes.

Going from v0.2.1 to v0.2.2 or newer needs nothing on the nodes either, unless you want the new storage
check in `make-template.sh`.

Going from v0.2.0 or older to v0.2.1 or newer does need step 2 below again on every node, with the
same arguments as the first time. Until then the node keeps the old firewall, in which a sandbox can
forge a sibling's or a LAN host's address. The new rules replace the old ones in one step and cover
sandboxes that are already running, with no restart. Connections stay up.

- Give `install.sh` the same `ID_MIN ID_MAX` as in the sbx config. A sandbox whose VMID and address
  do not match the node's range gets no network.
- Another guest that you attached to `vmbrsbx` yourself keeps working if its address is in the /24,
  outside the sandbox addresses (`.2` to `.9`, and above `.99` with the default range) and set by hand.
- Connections that were forged before the upgrade are still tracked by the node until they time out.
  To drop them, restart the node, or run `conntrack -F` (the node may lose NATed connections).

1. Make the sandbox key on the machine running sbx. It only opens sandboxes.
   `ssh-keygen -t ed25519 -N '' -f ~/.ssh/sbx_ed25519`
2. On each node, install the bridge, guard and reaper. Give each node its own unused /24
   (first three octets) and the bridge or NIC that carries its internet route (default `vmbr0`):
   `ssh root@pve1 mkdir -p /root/sbx && scp proxmox/* root@pve1:/root/sbx/ && ssh root@pve1 sh /root/sbx/install.sh 10.10.0 vmbr0`
3. Download the LXC template on each node:
   `ssh root@pve1 'pveam update && pveam available --section system | grep debian-13-standard.*amd64'`, then
   `ssh root@pve1 pveam download local debian-13-standard_<version>_amd64.tar.zst`
4. Build the VM template on each node with an unused VMID outside 900-989 and a storage
   that holds VM disks (it downloads and SHA512-checks the Debian 13 cloud image).
   `ssh root@pve1 pvesm status` lists the storages; without ZFS it is usually `local-lvm`:
   `ssh root@pve1 sh /root/sbx/make-template.sh 990 local-zfs`
5. Write the config (the installer already copied `config.example` to `~/.config/sbx/config`;
   from a clone: `mkdir -p ~/.config/sbx && cp config.example ~/.config/sbx/config`), then
   set the nodes, their ssh targets, subnets and template IDs. If your storage is not
   `local-zfs`, set `ROOTFS_STORAGE`. `create` refuses unless the sandbox's size plus
   `RESERVE_MEM` (4096 MB) and `RESERVE_DISK` (20 GB) is free on the node; on a small host, lower them.
   sbx can run on the node itself with `NODE_SSH[pve1]=root@localhost`.
6. Run `sbx verify`. It proves the setup on
   live sandboxes, prints a table and cleans up; see [Verify](#verify). Add your own LAN hosts to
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
sbx verify [--fast]       # prove isolation and expiry on live sandboxes
```

`create` prints the name once SSH answers. Defaults: LXC on the first node, 2 CPU, 2048 MB,
16 GB, 8 hours. Limits and defaults are in the config. `sbx ssh` jumps through the node.
To reach a web UI in a sandbox, tunnel it: `ssh -J root@pve1 -L 8080:localhost:8080 root@IP`
with `-i ~/.ssh/sbx_ed25519`.

## LXC or VM

- LXC (default): starts fastest, lightest. Unprivileged, nesting on, so Docker works.
  It shares the host kernel. The image is minimal: install `git` and `curl` yourself.
- `--vm`: Debian 13 cloud VM with its own kernel. Use it for code you really distrust,
  kernel modules, nested KVM, or anything that fails in LXC.

## Threat model

The sandbox is assumed hostile: its user has root inside and runs anything. sbx protects your
network, the node and the other sandboxes from it at the IP level. It does not protect the internet from it, or
anything you put inside it.

Isolated, by nft tables `inet sbx_guard` and `bridge sbx_iso` on the node, for everything on
bridge `vmbrsbx`:

| From a sandbox to | Result |
|---|---|
| Public IPv4, through the uplink | allowed, NATed to the node's address |
| The Proxmox node, any port, any of its addresses | dropped, except replies to connections the node opened |
| RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 | dropped |
| 100.64.0.0/10 (CGNAT, Tailscale), 169.254.0.0/16, 127.0.0.0/8, 0.0.0.0/8, 224.0.0.0/3 | dropped |
| Any IPv6 | dropped |
| Another sandbox, same node | dropped in the bridge: that traffic is never routed, so `inet` rules do not see it |
| Another sandbox, other node | dropped: its subnet is private too |

New connections into a sandbox are dropped unless the node itself opens them.

A sandbox can only use its own address. Its bridge port is named after its VMID and its address
follows from the VMID, so the rules hold every pair of the two. Anything else a port sends is
dropped, ARP included: a sandbox cannot pose as a sibling, a LAN host or the node, and cannot open a
path to one through a server outside. It also gets only packets for its own address. The bridge
learns no MAC addresses, so sending from a sibling's MAC does not redirect that sibling's traffic.

The ranges are the complete generic private and special-purpose blocks, the same for everyone.
They do not describe the author's LAN or yours, so there is nothing to edit for your
addressing. The subnets in the examples (`10.10.0`) are placeholders.

Not isolated:

- LXC shares the host kernel. A kernel exploit escapes it. Use `--vm` for code you really
  distrust; a VM still relies on KVM and QEMU.
- Outbound internet is unrestricted and uses your public IP. Anything in a sandbox can leave,
  and abuse is traced to you. There is no egress allowlist.
- Your own public IP and its port forwards are reachable like any internet host.
- A LAN on addresses outside the table (public ranges, 198.18.0.0/15 and so on) is not covered.
- The guard fails open. If its tables are removed (`systemctl stop sbx-guard`, a ruleset
  flush), running sandboxes lose the protection, and `sbx create` does not check for it. The
  bridge then also hands every sandbox the packets meant for its siblings.
  `sbx verify` does.
- CPU, memory and disk are capped per sandbox. Bandwidth and disk I/O are not.
- SSH host keys are not checked (the sandboxes are new every time), so the path between the
  node and a sandbox is trusted.
- Anyone with root on the node, or with the sbx key and SSH access to the node, can enter every
  sandbox.

Drops are counted: `nft list table inet sbx_guard` and `nft list table bridge sbx_iso` on the
node.

## Reaper

Each sandbox carries an `exp-<epoch>` tag. `sbx-reap.timer` on every node destroys expired
sandboxes every 10 minutes. It and sbx only ever touch VMIDs in the configured range
(900-989) that carry the `sbx` tag; every Proxmox query filters on that range first.
`sbx extend` pushes the expiry out. So a sandbox can outlive its expiry by about 11 minutes, or
longer while the node is down.

The firewall does not change when a sandbox comes or goes: the guard covers the whole bridge and
lists the port and address of every VMID in the range from the start. Deleting a sandbox
removes its config, disks, network interface and any `/etc/pve/firewall/<id>.fw`; the guard
stays as it is. The local libvirt backend does bind its filter per VM, and libvirt drops that
binding with the VM.

## Verify

`sbx verify` (the same as `smoke.sh`) creates an LXC and a VM on every node and exits 0 only if
all of this holds:

- Internet and `apt-get update` work from inside.
- The node's gateway, the node itself, the sibling sandbox and your `PROBE_TARGETS` cannot be
  reached. Each one is first reached from the node, on the same port. If the node cannot reach
  it either, the result is `UNPROVEN`, not a pass, and each sandbox needs at least one proven LAN
  target, host target and sibling.
- Packets to an address in each RFC 1918 range raise the guard's private-range drop counter.
- Connecting out from the sibling's address or the node's LAN address fails and raises the per-port
  drop counter, and the sibling still answers the node.
- IPv6 does not work (`UNPROVEN` if the node has none).
- An expired LXC is deleted by the timer, unaided, while its unexpired sibling keeps running. The
  VM is then expired and the reaper started by hand. The reaper's log must name each one.
- No config, disk, interface or firewall rule that names a deleted sandbox is left on the
  node, and the guard's rules are the same as before the run.

It takes up to 15 minutes, mostly waiting for the timer; `--fast` starts the reaper by hand
instead. It only creates and deletes its own sandboxes, but the reaper it starts also deletes
any other sandbox that has already expired, as the timer would.

`check.sh` runs the static checks that CI runs: shellcheck, the libvirt templates against
libvirt's own schemas, `nft -c` on the guard, and that `sbx ssh` passes on its input.
`sudo ./nettest.sh` attacks the guard in a simulated network; each attack must first work with the
per-port rules emptied. CI runs both, but has no Proxmox node, so a green CI does not prove isolation on yours.

## Rules for agents

- Use `sbx` for every sandbox. Do not run `pct`, `qm` or `virsh` against anything else, and
  do not change host networking, storage or other guests.
- Untrusted code, images and installers run inside a sandbox, never on a host.
- Do not put secrets in a sandbox you would not post publicly.
- Destroy what you made when you are done.

## Limits

- Several nodes must be in one cluster. Only SSH as root is supported, not API tokens.
- Not covered: other hypervisors, desktop or VNC sandboxes, egress allowlists.
- For what the isolation does not cover, see [Threat model](#threat-model).

## Local libvirt backend (experimental)

Tested on one machine only. Runs VM sandboxes on the machine running sbx, behind a libvirt
NAT network `sbx` and nwfilter `sbx-inet-only` with the same block list. It does not have the
per-sandbox address check of the Proxmox guard.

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
- `smoke.sh`: end-to-end isolation and expiry check. `nettest.sh`: firewall test in a simulated
  network. `check.sh`: static checks.

Also by me: [homenet](https://github.com/graydeon/homenet) · [dibs](https://github.com/graydeon/dibs) · [Mousa](https://github.com/graydeon/mousa)

## License

MIT
