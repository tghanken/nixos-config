# Running lab and web on hercules

Each QEMU/KVM guest has its own UEFI bootloader, Nix store and generations.
OVMF variables persist at `/var/lib/<name>/OVMF_VARS.fd`. Host changes can
restart QEMU, so schedule them around guest workloads.

| Guest | vCPUs | RAM     | System | Work    | Bridge | Gateway   | Guest IPv4   | MAC               |
| ----- | ----- | ------- | ------ | ------- | ------ | --------- | ------------ | ----------------- |
| lab   | 8     | 16 GiB  | 64 GiB | 128 GiB | br-lab | 10.77.0.1 | 10.77.0.2/30 | 52:54:00:77:00:02 |
| web   | 1     | 512 MiB | 16 GiB | none    | br-web | 10.77.1.1 | 10.77.1.2/30 | 52:54:00:77:01:02 |

After switching hercules to the new configuration, restart each installed
guest with `systemctl restart lab.service` or `systemctl restart web.service`
so QEMU picks up its fixed MAC. Existing guests keep working because their
static network configuration matches the virtio NIC type regardless of MAC.

## Prepare hercules

`nix/hosts/hercules/default.nix` sets `features.vms.<name>` and the shared
`features.vmUplink`. Each unique `subnet` selects the third octet of a /30.
Check that `ip -4 route get 1.1.1.1` uses `enp191s0` and correct the uplink
before rebuilding if needed. Set BIOS UMA to **512 MiB**.

Disko provisions new hosts. On an existing host, check free space with
`zfs list -r zroot` as root. Run only the creation lines for missing datasets.
If lab already exists, verify the parent and create only web. The volumes
reserve space and inherit disabled automatic snapshots.

```sh
zfs create -o mountpoint=none -o com.sun:auto-snapshot=false zroot/vm
zfs create -V 64G -o volmode=dev zroot/vm/lab
zfs create -V 128G -o volmode=dev zroot/vm/lab-work
zfs create -V 16G -o volmode=dev zroot/vm/web
```

From this repo run `colmena apply --impure --on hercules boot`. Reboot
hercules for the zvol permissions, 80 GiB GTT and 16 GiB ARC limits.
Each unit skips startup until its ISO or persistent EFI variables exist.

## Install one guest at a time

On the deployment machine use the primary host account for the existing
`hercules` SSH alias. Add these entries to `~/.ssh/config`.

```sshconfig
Host lab
  HostName 10.77.0.2
Host web
  HostName 10.77.1.2
Host lab web
  User root
  ProxyJump hercules
```

### Boot the VM installer

On hercules run `nix build .#vm-installer-iso` in this repo. From the same
directory as root, select the uninstalled guest. Wait for its monitor socket
before removing the ISO path. QEMU keeps the open image and boots it once.

```sh
vm=lab # or vm=web
install -m 0644 result/iso/*.iso "/run/$vm.iso"
systemctl start "$vm"
timeout 30 sh -c 'until test -S "$1"; do sleep 0.2; done' sh "/run/$vm/monitor" &&
  rm "/run/$vm.iso" &&
  echo cont | socat - "UNIX-CONNECT:/run/$vm/monitor"
```

The default entry boots on ttyS0. For a MAC starting with `52:54:00:77`,
the installer reads the fifth byte as the hexadecimal subnet number and
uses the corresponding address and gateway above. It probes the gateway
by ARP for confirmation and keeps the address even without a reply.
For other MACs it tries lab first, then web if lab does not answer.
Both use DNS 1.1.1.1. Root SSH accepts the
public keys in `nix/users/tghanken.keys`. No console input is needed.

On the deployment machine wait for `ssh lab` or `ssh web` to answer through
the aliases above. These connect as root to 10.77.0.2 or 10.77.1.2 via
hercules. Verify the live host key against the boot output on the serial
socket (attach before sending `cont` to capture it). Skip to **Install NixOS**.

### Manual fallback

For a stock minimal x86_64 NixOS ISO, set `ISO` to the verified image path
on hercules. As root run the same start sequence with `"$ISO"` in place of
`result/iso/*.iso`. Before removing the path and sending `cont`, attach in a
second root shell with the same `vm` value. Use Ctrl-] to detach.

```sh
socat -,raw,echo=0,escape=0x1d "UNIX-CONNECT:/run/$vm/serial"
```

Select the installer’s **Serial** entry. Use `sudo -i` and identify the
virtio NIC with `ip -br link`. Set `nic` to its name, choose the correct
subnet and paste only the deployment machine’s public key into `cat`,
ending with Ctrl-D.

```sh
net=10.77.0 # web uses net=10.77.1
ip link set "$nic" up
ip addr replace "$net.2/30" dev "$nic"
ip route replace default via "$net.1"
printf 'nameserver 1.1.1.1\n' > /etc/resolv.conf
install -d -m 700 /root/.ssh
cat > /root/.ssh/authorized_keys
systemctl start sshd
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
lsblk
```

### Install NixOS

In each guest’s own flake configure Disko for GPT on `/dev/vda` with a FAT
EFI partition mounted at `/boot` and a root partition. Only lab has a second
disk, `/dev/vdb`, for `/work`. Enable systemd-boot, writable EFI variables
and a five-second loader timeout. Include `virtio_pci` and `virtio_blk` in the
initrd, `console=ttyS0,115200n8` in kernel parameters, key-only root SSH
and the same static IPv4 settings and public DNS as above. Retain previous
generations for recovery.

**Installation repartitions the selected guest’s disks.** Check the
fingerprint against the console, hostname and disk sizes before installing.
Run this in the guest flake directory. Set `extra` to a private directory
outside the repo containing this guest’s pre-generated host keys under
`etc/ssh/`. The live ISO already runs NixOS, so skip kexec.

```sh
vm=lab # or vm=web
ssh "$vm" lsblk
nixos-anywhere --flake ".#$vm" --phases disko,install,reboot --extra-files "$extra" --target-host "root@$vm"
```

Verify the installed SSH fingerprint via serial before replacing the
installer’s entry in known_hosts. Use Ctrl-] to detach. ISO starts give
web 2 GiB for installation. A guest reboot keeps that allocation. After
installation, confirm `/run/web.iso` is gone and run `systemctl restart web`
as root on hercules to return to 512 MiB. Check `ssh web free -m`.

## Updates and publishing

From the corresponding guest flake, set `vm` again and run

```sh
nixos-rebuild switch --flake ".#$vm" --target-host "root@$vm"
ssh "$vm" 'readlink -f /run/current-system && df -h /'
```

Also check `ssh lab findmnt /work` after updating lab. The deployment
machine evaluates and builds the system. Keep builds off web and enable
`zramSwap.enable = true;` in its minimal guest configuration. A 512 MiB
QEMU smoke test with SSH, nginx serving a local request and cloudflared
starting offline showed 338 MiB available and no swap use. Check `free -m`,
`swapon --show` and the kernel journal under real traffic and during updates.
Increase RAM if the workload causes sustained swapping or OOM kills.

For a small dev website, bind the origin to loopback inside web. Configure
cloudflared in the guest’s own configuration to publish that origin via an
outbound [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/).
Provision credentials privately at runtime outside the Nix store. Keep
site settings out of hercules and leave host and LAN inbound ports closed.

## Recovery

On hercules set `vm` as above, inspect `journalctl -u "$vm"` and attach
using the serial command above. Reboot from the guest. Only if hung, use
`echo system_reset | socat - "UNIX-CONNECT:/run/$vm/monitor"` as root
for a hard reset. Press Space during boot, select an older generation
with the arrow keys and press Enter. Check `readlink -f /run/booted-system`
and deploy a corrected configuration before rebooting again.

## Network policy

Each bridge has one tap. Only lab enables `allowModelProxy` and can initiate
a host connection to `http://10.77.0.1:8080/v1`. Treat lab as a trusted model
client. Host OUTPUT permits SSH to either guest from root and the primary
account (including ProxyJump), plus model replies to lab. A guest's declared
`hostPorts` admit only the `stockhouse` user. Runner users are
blocked, assuming jobs cannot elevate to host root.

Only guest IPv4 internet traffic through the configured uplink is masqueraded.
Forwarding blocks the other guest, Tailscale, Docker bridges, RFC1918 LANs,
shared address space, link-local, loopback, benchmarking, multicast, reserved
high addresses and IPv6. Only established or related returns from the uplink
can be forwarded into a bridge. Inspect `nft list table inet vm_lab` and
`nft list table inet vm_web` as root after first start.

Run `bash nix/checks/vm-network.sh` from the repo root on Linux with user
namespaces and subordinate IDs, iproute2, util-linux, Python 3 and socat, on a
host with the `stockhouse` user. It loads the built
units’ nftables rules in isolated namespaces with a simulated uplink.

## Shared lab client

The ordinary Hercules build still selects the pilot client. For the
[shared lab procedure](https://github.com/actionable-work/hammerworks-deploy/blob/f6d7234aa089abe11877912b1349596c1541bd26/hosts/lab/shared/README.md),
build the two optional systems from the same reviewed checkout.

```sh
verify=$(nix build --no-link --print-out-paths .#hercules-lab-verify)
shared=$(nix build --no-link --print-out-paths .#hercules-lab-shared)
printf 'Verify %s\nShared %s\n' "$verify" "$shared"
```

Building either system leaves the host alone. Get approval before each
switch. Check the dry activation plan against the **running** generation.
Stop if either VM, its bridge or its disks would be restarted or changed.
Do not follow the guest installation or restart steps above for a client
change. Both systems omit unattended upgrades to prevent a return to the
pilot client. Plan manual updates to the selected package until the fleet
defaults change.

### Before the first proof

1. Confirm the existing persisted sealed key, store and queue are present.
   Neither package creates a replacement key. Keep the lab guest's
   `hostPorts`, `hostNames` and `hostRootCert` unset.
2. During the approved window pause automatic upgrades, builds and push
   producers. Set `BLOOMERY_PUSH=0` in existing shells. Stop the push
   socket, uploader, lease timers (including the switch timer), lease
   service and proxy. Wait for in-flight jobs to finish. Do not clear the
   queue or reuse the pilot grant.
3. Select **hercules-lab-verify**. Confirm the above jobs are inactive,
   the proxy is stopped and the running VM identities have not changed.
   Regular Nix builds keep their direct caches and omit the local proxy.

### Private browser visits

The desktop account can reach `10.77.0.2:443` on `br-lab` only during a
manual visit. This includes **all processes running as tghanken**. Close
unrelated sessions and tools first. The exception requires a running lab
and does not start the VM. Keep the cache, ordinary sign-in, Google and
owner confirmation at `/app/members` on their usual public routes.

Use a dedicated [Chromium profile](https://chromium.googlesource.com/chromium/src/+/main/docs/user_data_dir.md)
for one person throughout the procedure. As the desktop user choose a fresh
directory, keep it private and reuse it for that person's visits. For
ordinary Access and sign-in use

```sh
profile=$(mktemp -d "$XDG_RUNTIME_DIR/lab-browser.XXXXXXXX")
chromium --user-data-dir="$profile" https://lab.actionable-internal.work/
```

Fully quit that browser between routes. A running process can ignore new
command line options. For a private visit, start the unit and map just the
lab name in that same profile. Leave system DNS, CA trust and the tunnel
unchanged.

```sh
(
  set -eu
  sudo systemctl start lab-private-browser.service
  trap 'sudo systemctl stop lab-private-browser.service' EXIT
  chromium --user-data-dir="$profile" \
    --host-resolver-rules="MAP lab.actionable-internal.work 10.77.0.2" \
    https://lab.actionable-internal.work/app/operator/pilot
)
```

Use the approved enrollment or recovery path instead for those visits.
Check the browser's actual peer and the valid certificate for the HTTPS
name before entering anything. Stop on an unexpected peer, certificate
warning or stale sign-in. Never export session data. Quit Chromium when
finished. The shell requests closure on exit. After every visit, including
a crash or an interrupted shell, confirm the unit is inactive and
`sudo nft list table inet vm_lab` again blocks private HTTPS. If necessary,
run `sudo systemctl stop lab-private-browser.service`. If closure fails,
halt visits, reapply the original table with
`sudo nft -f /etc/lab-private-browser/closed.nft` and check it again.
Resolve any failure before continuing. A host stop or restart of
`lab.service` closes the exception. Rebooting inside the guest or
resetting it from the monitor can keep the QEMU process alive. Before
any reboot or reset, stop the browser unit and verify the closed table.
Return to the same profile without the mapping for normal Access. Sign
out and discard the private profile after the procedure.

### Accept the shared client

When the deployment procedure allows serving, start only
`stockhouse-proxy.service`. Use `sudo stockhouse-auth login --device` on
Hercules, approve the organization 1 grant with MFA and check
`sudo stockhouse-auth status`. The browser and client use the four
`/app/oauth/1/` endpoints. Require a signed copy of a retained closure
from the explicit loopback proxy into a new empty store. For each copy
trust only the original cache signers, require signatures and disable
other substituters and fallback. Compare hashes and references. Repeat after the
coordinated server restart with a second empty store.

Keep uploads off until the owner accepts both copies and the server checks.
After separate approval select **hercules-lab-shared**. This can immediately
renew leases and resume queued work. Verify normal substitution, log back
in for push group membership, test one small v2 upload and confirm its
signed copy in a third empty store. If a check fails, keep producers
paused and follow the deployment procedure. Rolling the client back to
the pilot cannot undo published server data.

## Check GPU headroom

On hercules check `gufo diagnose` and start this sampler before loading
models. It reports each new sampled peak in GiB per GPU.

```sh
while sleep 0.2; do
  for f in /sys/class/drm/card*/device/mem_info_gtt_used; do
    [ -r "$f" ] && printf '%s %s\n' "$f" "$(cat "$f")"
  done
done | awk '$2 > peak[$1] { peak[$1]=$2; printf "%s %.3f GiB\n", $1, $2/1073741824; fflush() }'
```

Keep lab busy and all resident models loaded. Drive all six coding sessions
concurrently near their configured context limit through prefill and decode.
Repeat across model switches, then stop with Ctrl-C. Compare the last peak
for the integrated GPU with 80 GiB and check `free -h` and the kernel
journal for memory pressure or allocation failures. Sampling can miss brief
spikes. Reduce concurrency or context if headroom is tight.
