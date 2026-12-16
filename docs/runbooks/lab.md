# Running lab on hercules

Hercules runs QEMU/KVM with 8 vCPUs and 16 GiB RAM. OVMF keeps its variables
in persistent `/var/lib/lab/OVMF_VARS.fd`. The guest owns its EFI system
partition, bootloader, Nix store and generations. Only the deployment machine
evaluates the guest flake. Host changes can restart QEMU, so schedule them
around guest workloads.

## Prepare hercules

The `labVm` feature in `nix/features/lab-vm.nix` requires an uplink for
forwarding and NAT. `nix/hosts/hercules/default.nix` sets
`features.labVm.uplink` to `enp191s0`. Verify that `ip -4 route get 1.1.1.1`
uses that interface. If it differs, update the host option before rebuilding.

Set BIOS UMA to **512 MiB**. On an existing host, check free space and
create the following
once as root. Disko creates them on new hosts. Stop if these names already
exist. The two zvols reserve space and inherit disabled automatic snapshots.

```sh
zfs list -r zroot
zfs create -o mountpoint=none -o com.sun:auto-snapshot=false zroot/vm
zfs create -V 64G -o volmode=dev zroot/vm/lab
zfs create -V 128G -o volmode=dev zroot/vm/lab-work
```

From this repo run `colmena apply --impure --on hercules boot`. Reboot
hercules for the 80 GiB GTT and 8 GiB ARC limits and the zvol permissions.
The unit skips startup until an ISO or the persistent EFI variables exist.

## Install once

On hercules, put a verified x86_64 NixOS minimal installer ISO at the path
given by `$ISO`. As root, start the paused VM and attach the serial console.

```sh
install -m 0644 "$ISO" /run/lab.iso
systemctl start lab
socat -,raw,echo=0,escape=0x1d UNIX-CONNECT:/run/lab/serial
```

In a second root shell on hercules run the following. QEMU keeps the open
ISO for this session and boots from CD only once. Subsequent starts use disk.

```sh
rm /run/lab.iso
echo cont | socat - UNIX-CONNECT:/run/lab/monitor
```

Select the installer’s **Serial** entry. Use `sudo -i` and identify the
virtio NIC with `ip -br link`. Set `nic` to its name. Configure the live
system and paste only the deployment machine’s public key into `cat`,
ending with Ctrl-D.

```sh
ip link set "$nic" up
ip addr replace 10.77.0.2/30 dev "$nic"
ip route replace default via 10.77.0.1
printf 'nameserver 1.1.1.1\n' > /etc/resolv.conf
install -d -m 700 /root/.ssh
cat > /root/.ssh/authorized_keys
systemctl start sshd
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
lsblk
```

On the deployment machine, use the primary host account for the existing
`hercules` SSH alias. Add this stanza to `~/.ssh/config`.

```sshconfig
Host lab
  HostName 10.77.0.2
  User root
  ProxyJump hercules
```

Check the installer fingerprint with `ssh lab`. In the separate guest flake,
configure Disko for a GPT with FAT EFI partition mounted at `/boot` and root
on `/dev/vda` (64 GiB), plus `/work` on `/dev/vdb` (128 GiB). Enable
systemd-boot, writable EFI variables and a five-second loader timeout. Include
`virtio_pci` and `virtio_blk` in the initrd, `console=ttyS0,115200n8` in
kernel parameters, key-only root SSH and the same static IPv4 settings and
public DNS as above. Keep previous generations for recovery.

**Installation repartitions both guest disks.** Confirm the sizes and SSH
target before running this from the guest flake directory. The live ISO is
already NixOS, so skip kexec.

```sh
nixos-anywhere --flake .#lab --phases disko,install,reboot --target-host root@lab
```

Verify the installed SSH fingerprint via the serial console before replacing
the installer’s entry in known_hosts. Use Ctrl-] to detach. For updates run

```sh
nixos-rebuild switch --flake .#lab --target-host root@lab
ssh lab 'findmnt /work && readlink -f /run/current-system'
```

## Recovery

On hercules inspect `journalctl -u lab`. Attach with the same serial command
and reboot from the guest. If hung, send `echo system_reset | socat -
UNIX-CONNECT:/run/lab/monitor` as root only as a last resort. This is a hard
reset. Press Space during boot, select an older NixOS generation with the
arrow keys and press Enter. Check `readlink -f /run/booted-system`, then
deploy a corrected configuration before rebooting again.

## Network policy

The only guest on `br-lab` is `10.77.0.2/30`. It can initiate host traffic
only to the model proxy at `http://10.77.0.1:8080/v1`. Treat it as a trusted
model client. SSH goes from host to guest. OUTPUT permits TCP 22 from root
and the primary host account (including ProxyJump), plus model replies.
Other UIDs, including shared-network runner users, cannot connect directly.
This assumes jobs cannot elevate to host root.

Only guest IPv4 internet traffic through the configured uplink is masqueraded.
Forwarding blocks Tailscale, Docker bridges, RFC1918 LANs, shared address
space, link-local, loopback, benchmarking, multicast and reserved high
addresses. Only established or related returns from the uplink can be
forwarded into the bridge. IPv6 forwarding is blocked for lab. Inspect
`nft list table inet lab` as root while the unit is running.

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
