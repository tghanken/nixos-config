{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  uplink = config.features.vmUplink;
  enabled = lib.filterAttrs (_: vm: vm.enable) config.features.vms;
  vms = lib.mapAttrs (name: vm:
    vm
    // {
      host = "10.77.${toString vm.subnet}.1";
      guest = "10.77.${toString vm.subnet}.2";
      mac = "52:54:00:77:${lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString vm.subnet))}:02";
      disks =
        {${name} = vm.systemDiskGiB;}
        // lib.optionalAttrs (vm.workDiskGiB != null) {
          "${name}-work" = vm.workDiskGiB;
        };
    })
  enabled;
  subnets = lib.mapAttrsToList (_: vm: vm.subnet) vms;
  proxyPort = toString config.services.localModels.port;

  # Independent hooks run before Docker, Tailscale and the iptables filter.
  # Replace the rules atomically and leave them in place across unit stops.
  rules = name: vm: browser: let
    # Only the manual Hercules browser unit uses the open variant. Keep
    # the guest's own pre-start file identical across profile changes.
    desktop = config.services.impermanence.user;
    request = lib.optionalString browser "\n    oifname \"br-${name}\" ip saddr ${vm.host} ip daddr ${vm.guest} tcp dport 443 meta skuid \"${desktop}\" ct direction original ct state { new, established } accept";
    reply = lib.optionalString browser "\n    iifname \"br-${name}\" ip saddr ${vm.guest} ip daddr ${vm.host} tcp sport 443 ct direction reply ct state established accept";
  in
    pkgs.writeText "${name}.nft" ''
      table inet vm_${name}
      flush table inet vm_${name}
      table inet vm_${name} {
        chain input {
          type filter hook input priority -10; policy accept;
          ${lib.optionalString vm.allowModelProxy ''iifname "br-${name}" ip saddr ${vm.guest} ip daddr ${vm.host} tcp dport ${proxyPort} accept''}${lib.concatMapStrings (port: "\n    iifname \"br-${name}\" ip saddr ${vm.guest} tcp sport ${toString port} ct state established accept") vm.hostPorts}
          iifname "br-${name}" ip saddr ${vm.guest} tcp sport 22 ct state established accept${reply}
          iifname "br-${name}" drop
        }
        chain forward {
          type filter hook forward priority -10; policy accept;
          oifname "br-${name}" iifname "${uplink}" ip daddr ${vm.guest} ct state established,related accept
          oifname "br-${name}" drop
          iifname "br-${name}" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } drop
          iifname "br-${name}" ip saddr ${vm.guest} oifname "${uplink}" accept
          iifname "br-${name}" drop
        }
        chain output {
          type filter hook output priority -10; policy accept;
          ${lib.optionalString vm.allowModelProxy ''ip daddr ${vm.guest} tcp sport ${proxyPort} ct direction reply ct state established accept''}
          ip daddr ${vm.guest} tcp dport 22 meta skuid { 0, "${desktop}" } accept${lib.concatMapStrings (port: "\n    ip daddr ${vm.guest} tcp dport ${toString port} meta skuid \"stockhouse\" accept") vm.hostPorts}${request}
          ip daddr ${vm.guest} drop
          oifname "br-${name}" drop
        }
      }
    '';
in {
  options.features = {
    vmUplink = mkOption {
      type = types.strMatching "[a-zA-Z0-9_.-]+";
      description = "Shared interface for VM forwarding and NAT.";
    };
    vms = mkOption {
      default = {};
      type = types.attrsOf (types.submodule ({options, ...}: {
        options = {
          enable = lib.mkEnableOption "persistent QEMU guest";
          vcpu = mkOption {type = types.ints.positive;};
          memMiB = mkOption {type = types.ints.positive;};
          systemDiskGiB = mkOption {type = types.ints.positive;};
          workDiskGiB = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
          };
          subnet = mkOption {
            type = types.ints.u8;
            description = "Third octet of 10.77.x.0/30 (host .1, guest .2).";
          };
          allowModelProxy = lib.mkEnableOption "access to the local model proxy";
          hostPorts = mkOption {
            type = types.listOf types.port;
            default = [];
            description = "TCP ports of the guest that the stockhouse user may connect to.";
          };
          hostNames = mkOption {
            type = types.listOf types.str;
            default = [];
            description = ''
              Names the host resolves to the guest's bridge address, to reach a
              service there directly. No fallback: remove the name to go back.
              Needs hostRootCert.
            '';
          };
          hostRootCert = mkOption {
            type = types.path;
            description = ''
              The public root certificate of the guest's private authority. Only
              the Stockhouse services that talk to the cache trust it.
            '';
          };
          hasHostRootCert = mkOption {
            type = types.bool;
            internal = true;
            readOnly = true;
            default = options.hostRootCert.isDefined;
          };
        };
      }));
    };
  };

  config = lib.mkIf (vms != {}) {
    assertions = [
      {
        assertion = lib.all (name: builtins.match "[a-z][a-z0-9_]{0,10}" name != null) (lib.attrNames vms);
        message = "VM names must start with a lowercase letter and contain up to 11 lowercase letters, digits or underscores.";
      }
      {
        assertion = lib.length subnets == lib.length (lib.unique subnets);
        message = "Each enabled VM needs its own subnet.";
      }
      {
        assertion = lib.all (vm: vm.hostNames == [] || vm.hasHostRootCert) (lib.attrValues vms);
        message = "features.vms.<name>.hostNames needs hostRootCert, the guest's public root certificate.";
      }
      {
        # The port rules name the user; without it they would not load and the guest would not start.
        assertion = lib.all (vm: vm.hostPorts == []) (lib.attrValues vms) || config.users.users ? stockhouse;
        message = "features.vms.<name>.hostPorts needs the stockhouse user.";
      }
    ];

    disko.devices.zpool.zroot.datasets =
      {
        vm = {
          type = "zfs_fs";
          options = {
            mountpoint = "none";
            "com.sun:auto-snapshot" = "false";
          };
        };
      }
      // lib.concatMapAttrs (_: vm:
        lib.mapAttrs' (disk: size:
          lib.nameValuePair "vm/${disk}" {
            type = "zfs_volume";
            size = "${toString size}G";
            options.volmode = "dev";
          })
        vm.disks)
      vms;

    # systemd-udevd reapplies interface sysctls as each bridge appears.
    boot.kernel.sysctl =
      lib.concatMapAttrs (name: _: {
        "net.ipv4.conf.br-${name}.arp_ignore" = 1;
        "net.ipv4.conf.br-${name}.arp_announce" = 2;
      })
      vms;

    networking = {
      networkmanager.unmanaged = lib.concatMap (name: ["interface-name:br-${name}" "interface-name:tap-${name}"]) (lib.attrNames vms);
      interfaces =
        lib.concatMapAttrs (name: vm: {
          "tap-${name}" = {
            virtual = true;
            virtualType = "tap";
            virtualOwner = name;
            useDHCP = false;
          };
          "br-${name}" = {
            useDHCP = false;
            ipv4.addresses = [
              {
                address = vm.host;
                prefixLength = 30;
              }
            ];
          };
        })
        vms;
      bridges = lib.mapAttrs' (name: _: lib.nameValuePair "br-${name}" {interfaces = ["tap-${name}"];}) vms;
      nat = {
        enable = true;
        externalInterface = uplink;
        internalInterfaces = lib.mapAttrsToList (name: _: "br-${name}") vms;
      };
    };

    networking.hosts = lib.mapAttrs' (_: vm: lib.nameValuePair vm.guest vm.hostNames) (lib.filterAttrs (_: vm: vm.hostNames != []) vms);

    services.localModels.bridges =
      lib.mapAttrs' (name: vm: lib.nameValuePair "br-${name}" vm.host)
      (lib.filterAttrs (_: vm: vm.allowModelProxy) vms);
    users.groups = lib.mapAttrs (_: _: {}) vms;
    users.users =
      lib.mapAttrs (name: _: {
        isSystemUser = true;
        group = name;
        extraGroups = ["kvm"];
      })
      vms;
    services.udev.extraRules = lib.concatStrings (lib.mapAttrsToList (name: vm:
      lib.concatMapStrings (disk: ''
        SUBSYSTEM=="block", SYMLINK=="zvol/zroot/vm/${disk}", GROUP="${name}", MODE="0660"
      '') (lib.attrNames vm.disks))
    vms);
    environment.persistence."/persist/host".directories =
      lib.mapAttrsToList (name: _: {
        directory = "/var/lib/${name}";
        user = name;
        group = name;
        mode = "0700";
      })
      vms;
    environment.systemPackages = [pkgs.nftables pkgs.socat];

    system.build = lib.mkIf (vms ? lab) {
      labBrowserOpen = rules "lab" vms.lab true;
      labBrowserClosed = rules "lab" vms.lab false;
    };

    systemd.services =
      lib.mapAttrs (name: vm: {
        description = "QEMU guest ${name}";
        wantedBy = ["multi-user.target"];
        requires = ["network-addresses-br-${name}.service"];
        after = ["network-addresses-br-${name}.service" "zfs-import.target" "firewall.service"];
        unitConfig = {
          RequiresMountsFor = "/var/lib/${name}";
          ConditionPathExists = ["|/run/${name}.iso" "|/var/lib/${name}/OVMF_VARS.fd"];
        };
        serviceConfig = {
          User = name;
          RuntimeDirectory = name;
          RuntimeDirectoryMode = "0700";
          ExecStartPre = "+${pkgs.nftables}/bin/nft -f ${rules name vm false}";
          Restart = "on-failure";
          RestartSec = 10;
          TimeoutStopSec = 90;
          ExecStop = pkgs.writeShellScript "${name}-poweroff" ''
            echo system_powerdown | ${pkgs.socat}/bin/socat - UNIX-CONNECT:/run/${name}/monitor
            while kill -0 "$MAINPID" 2>/dev/null; do sleep 1; done
          '';
        };
        script = ''
          vars=/var/lib/${name}/OVMF_VARS.fd
          if ! test -e "$vars"; then
            install -m600 ${pkgs.OVMF.variables} "$vars"
          fi
          memory=${toString vm.memMiB}
          media=()
          if test -f /run/${name}.iso; then
            memory=${toString (lib.max 2048 vm.memMiB)}
            media=(-cdrom /run/${name}.iso -boot once=d -S)
          fi
          exec ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 \
            -machine q35,accel=kvm -cpu host -smp ${toString vm.vcpu} -m "$memory" \
            -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.firmware} \
            -drive if=pflash,format=raw,file="$vars" \
            -drive if=virtio,format=raw,cache=none,discard=unmap,file=/dev/zvol/zroot/vm/${name} \
            ${lib.optionalString (vm.workDiskGiB != null) "-drive if=virtio,format=raw,cache=none,discard=unmap,file=/dev/zvol/zroot/vm/${name}-work"} \
            -nic tap,ifname=tap-${name},script=no,downscript=no,model=virtio-net-pci,mac=${vm.mac} \
            -device virtio-balloon-pci,free-page-reporting=on,deflate-on-oom=on \
            -display none -vga none -serial unix:/run/${name}/serial,server=on,wait=off \
            -monitor unix:/run/${name}/monitor,server=on,wait=off "''${media[@]}"
        '';
      })
      vms;
  };
}
