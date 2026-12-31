{inputs, ...}: {
  imports = [
    # Hardware additions
    inputs.nixos-hardware.nixosModules.framework-desktop-amd-ai-max-300-series

    # Role
    ../../roles/workstation.nix

    # Features
    ../../features/ai.nix
    ../../features/development.nix
    ../../features/gaming.nix
    ../../features/lab-vm.nix

    # Services
    ../../services/github-runner.nix
    ./models.nix
    ./bloomery-daemon.nix
  ];

  networking.hostId = "c1c4e9e4";
  system.stateVersion = "25.11";

  # Build trees keep far more dnodes than ZFS's defaults allow for: at an 8 GiB
  # limit they took 5.5 GB and pruning used a whole core. The memory sum that
  # bounds the ARC is in models.nix.
  storage.zfsArcMaxGiB = 16;
  storage.zfsArcDnodeLimitPercent = 60; # about 9.6 GiB
  storage.disks = [
    "/dev/disk/by-id/nvme-WD_BLACK_SN7100_1TB_25360M801190"
    "/dev/disk/by-id/nvme-WD_BLACK_SN7100_1TB_25360M801886"
  ];
  storage.swap = {
    zfsEnd = "-140G";
    encryptedSize = "10G";
  };

  # Desktop monitors: default to unpinned / auto-detect at native 100% scale
  display.monitors = [];

  features.vmUplink = "enp191s0";
  features.vms = {
    lab = {
      enable = true;
      subnet = 0;
      vcpu = 8;
      memMiB = 8192; # Peaks near 4.4 GiB; the rest was guest page cache.
      systemDiskGiB = 64;
      workDiskGiB = 128;
      allowModelProxy = true;
      # The cache's TLS listener for this host, once the guest serves it. First the
      # port (restarts the guest), then, when it answers, the name and its root:
      # hostPorts = [443];
      # hostNames = ["lab-cache.actionable-internal.work"];
      # hostRootCert = ./lab-root.crt;
    };
    web = {
      enable = true;
      subnet = 1;
      vcpu = 1;
      memMiB = 512;
      systemDiskGiB = 16;
    };
  };

  # Game saves persisted and backed up (registry in nix/features/gaming.nix)
  features.gaming.saves = [
    "crusader-kings-3"
    "hearts-of-iron-4"
    "victoria-3"
    "slay-the-spire-2"
    "melvor-idle"
    "melvor-idle-2"
    "star-traders-2"
    "motorsport-manager"
    "shapez-2"
    "voxel-tycoon"
    "space-idle"
    "battletech"
    "upload-labs"
    "startup-company"
    "menace"
  ];

  services.github-runner-containers = {
    enable = true;
    runners = [
      {
        owner = "tghanken";
        repo = "nixos-config";
        num = 4;
      }
      {
        owner = "tghanken";
        repo = "seneschal";
        num = 4;
      }
      {
        # Org-level: serves every actionable-work repository.
        owner = "actionable-work";
        num = 4;
      }
    ];
    extraLabels = ["nixos"];
  };

  # Lets agent sessions read system-service logs (the Bloomery daemon) without sudo.
  users.users.tghanken.extraGroups = ["systemd-journal"];
}
