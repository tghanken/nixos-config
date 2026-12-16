{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.features.labVm) uplink;
  proxyPort = toString config.services.localModels.port;
  volume = size: {
    type = "zfs_volume";
    inherit size;
    options.volmode = "dev";
  };

  # Independent hooks run before Docker, Tailscale and the iptables filter.
  # Replace the rules atomically and leave them in place across unit stops.
  rules = pkgs.writeText "lab.nft" ''
    table inet lab
    flush table inet lab
    table inet lab {
      chain input {
        type filter hook input priority -10; policy accept;
        iifname "br-lab" ip saddr 10.77.0.2 ip daddr 10.77.0.1 tcp dport ${proxyPort} accept
        iifname "br-lab" ip saddr 10.77.0.2 tcp sport 22 ct state established accept
        iifname "br-lab" drop
      }
      chain forward {
        type filter hook forward priority -10; policy accept;
        oifname "br-lab" iifname "${uplink}" ip daddr 10.77.0.2 ct state established,related accept
        oifname "br-lab" drop
        iifname "br-lab" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } drop
        iifname "br-lab" ip saddr 10.77.0.2 oifname "${uplink}" accept
        iifname "br-lab" drop
      }
      chain output {
        type filter hook output priority -10; policy accept;
        ip daddr 10.77.0.2 tcp sport ${proxyPort} ct direction reply ct state established accept
        ip daddr 10.77.0.2 tcp dport 22 meta skuid { 0, "${config.services.impermanence.user}" } accept
        ip daddr 10.77.0.2 drop
        oifname "br-lab" drop
      }
    }
  '';
in {
  options.features.labVm.uplink = lib.mkOption {
    type = lib.types.strMatching "[a-zA-Z0-9_.-]+";
    description = "Host network interface used for lab VM forwarding and NAT.";
  };

  config = {
    disko.devices.zpool.zroot.datasets = {
      vm = {
        type = "zfs_fs";
        options = {
          mountpoint = "none";
          "com.sun:auto-snapshot" = "false";
        };
      };
      "vm/lab" = volume "64G";
      "vm/lab-work" = volume "128G";
    };

    networking = {
      networkmanager.unmanaged = ["interface-name:br-lab" "interface-name:tap-lab"];
      interfaces.tap-lab = {
        virtual = true;
        virtualType = "tap";
        virtualOwner = "lab";
        useDHCP = false;
      };
      bridges.br-lab.interfaces = ["tap-lab"];
      interfaces.br-lab = {
        useDHCP = false;
        ipv4.addresses = [
          {
            address = "10.77.0.1";
            prefixLength = 30;
          }
        ];
      };
      nat = {
        enable = true;
        externalInterface = uplink;
        internalInterfaces = ["br-lab"];
      };
    };

    users.groups.lab = {};
    users.users.lab = {
      isSystemUser = true;
      group = "lab";
      extraGroups = ["kvm"];
    };
    services.udev.extraRules = ''
      SUBSYSTEM=="block", SYMLINK=="zvol/zroot/vm/lab", GROUP="lab", MODE="0660"
      SUBSYSTEM=="block", SYMLINK=="zvol/zroot/vm/lab-work", GROUP="lab", MODE="0660"
    '';
    environment.persistence."/persist/host".directories = [
      {
        directory = "/var/lib/lab";
        user = "lab";
        group = "lab";
        mode = "0700";
      }
    ];
    environment.systemPackages = [pkgs.nftables pkgs.socat];

    systemd.services.lab = {
      description = "Lab QEMU guest";
      wantedBy = ["multi-user.target"];
      requires = ["network-addresses-br-lab.service"];
      after = ["network-addresses-br-lab.service" "zfs-import.target" "firewall.service"];
      unitConfig = {
        RequiresMountsFor = "/var/lib/lab";
        ConditionPathExists = ["|/run/lab.iso" "|/var/lib/lab/OVMF_VARS.fd"];
      };
      serviceConfig = {
        User = "lab";
        RuntimeDirectory = "lab";
        RuntimeDirectoryMode = "0700";
        ExecStartPre = "+${pkgs.nftables}/bin/nft -f ${rules}";
        Restart = "on-failure";
        RestartSec = 10;
        TimeoutStopSec = 90;
        ExecStop = pkgs.writeShellScript "lab-poweroff" ''
          echo system_powerdown | ${pkgs.socat}/bin/socat - UNIX-CONNECT:/run/lab/monitor
          while kill -0 "$MAINPID" 2>/dev/null; do sleep 1; done
        '';
      };
      script = ''
        vars=/var/lib/lab/OVMF_VARS.fd
        if ! test -e "$vars"; then
          install -m600 ${pkgs.OVMF.variables} "$vars"
        fi
        media=()
        if test -f /run/lab.iso; then
          media=(-cdrom /run/lab.iso -boot once=d -S)
        fi
        exec ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 \
          -machine q35,accel=kvm -cpu host -smp 8 -m 16G \
          -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.firmware} \
          -drive if=pflash,format=raw,file="$vars" \
          -drive if=virtio,format=raw,cache=none,discard=unmap,file=/dev/zvol/zroot/vm/lab \
          -drive if=virtio,format=raw,cache=none,discard=unmap,file=/dev/zvol/zroot/vm/lab-work \
          -nic tap,ifname=tap-lab,script=no,downscript=no,model=virtio-net-pci \
          -display none -vga none -serial unix:/run/lab/serial,server=on,wait=off \
          -monitor unix:/run/lab/monitor,server=on,wait=off "''${media[@]}"
      '';
    };
  };
}
