{
  self,
  inputs,
  ...
}: let
  vmInstaller = inputs.nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ({
        lib,
        modulesPath,
        pkgs,
        ...
      }: {
        imports = ["${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix"];

        # QEMU provides the hardware, and nixos-anywhere supplies the closure.
        hardware.enableAllHardware = lib.mkForce false;
        hardware.enableRedistributableFirmware = false;
        system.installer.channel.enable = false;
        documentation.enable = lib.mkForce false;
        documentation.nixos.enable = lib.mkForce false;
        boot.initrd.availableKernelModules = ["virtio_pci" "virtio_blk" "ahci" "sr_mod"];
        boot.kernelModules = ["virtio_net"];
        boot.loader.timeout = lib.mkForce 2;
        boot.kernelParams = ["console=tty0" "console=ttyS0,115200n8"];
        isoImage.forceTextMode = true;
        isoImage.squashfsCompression = "zstd -Xcompression-level 9";
        services.getty.helpLine = lib.mkForce "VM installer. SSH access requires a deployment key.";

        # Show the ephemeral host fingerprint on serial without console input.
        systemd.services.sshd-keygen.serviceConfig.StandardOutput = "journal+console";
        services.openssh = {
          enable = true;
          hostKeys = [
            {
              type = "ed25519";
              path = "/etc/ssh/ssh_host_ed25519_key";
            }
          ];
          settings = {
            PermitRootLogin = "prohibit-password";
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
          };
        };
        users.users.root.openssh.authorizedKeys.keys =
          (import ../lib/keys.nix {inherit lib;}).readUserKeys "tghanken";

        networking.networkmanager.enable = lib.mkForce false;
        networking.useDHCP = false;
        networking.nameservers = ["1.1.1.1"];

        # Each guest has a single Ethernet NIC (ARPHRD_ETHER = 1).
        systemd.services.vm-network = {
          wantedBy = ["multi-user.target"];
          after = ["network-pre.target"];
          before = ["sshd.service"];
          path = [pkgs.iproute2 pkgs.iputils];
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = 30;
            StandardOutput = "journal+console";
          };
          script = ''
            while true; do
              for device in /sys/class/net/*; do
                if [[ $(<"$device/type") == 1 ]] &&
                  ${pkgs.systemd}/bin/udevadm wait --timeout=2 "$device"; then
                  nic=''${device##*/}
                  break 2
                fi
              done
              sleep 0.2
            done
            ip link set "$nic" up
            mac=$(<"$device/address")
            subnets=(0 1)
            if [[ $mac =~ ^52:54:00:77:([[:xdigit:]]{2}): ]]; then
              subnets=("$((16#''${BASH_REMATCH[1]}))")
            fi

            for subnet in "''${subnets[@]}"; do
              net=10.77.$subnet
              ip addr replace "$net.2/30" dev "$nic"
              # A known MAC fixes the subnet even if the gateway is slow.
              if arping -q -f -I "$nic" -c 3 -w 4 "$net.1"; then
                break
              fi
              echo "No ARP reply from $net.1 on $nic" >&2
              if [[ $subnet != "''${subnets[-1]}" ]]; then
                ip addr del "$net.2/30" dev "$nic"
              fi
            done
            ip route replace default via "$net.1" dev "$nic"
            echo "VM installer on $nic ($mac): $net.2/30 via $net.1"
          '';
        };
      })
    ];
  };
in {
  perSystem = {
    pkgs,
    config,
    ...
  }: {
    packages = {
      flake-check = import ../lib/flake-check-tier.nix {
        inherit pkgs;
        flakeSrc = pkgs.lib.cleanSource self;
        name = "flake-check";
      };
      node-bootstrap-iso = import ./node-bootstrap-iso.nix {
        inherit inputs self;
      };
      vm-installer-iso = vmInstaller.config.system.build.isoImage;
      formatter = config.treefmt.build.wrapper;
    };
  };
}
