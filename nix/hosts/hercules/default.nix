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
    ../../features/openrig.nix

    # Services
    ../../services/github-runner.nix
    ../../services/hindsight.nix
    ./models.nix
  ];

  networking.hostId = "c1c4e9e4";
  system.stateVersion = "25.11";
  features.openrig.runtime = "claude";
  services.hindsight.enable = true;
  services.hindsight.controlPlane.enable = true;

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
    niks3.uploader = {
      # Off: the post-build hook uploads every build on this host, CI, OpenRig seats and
      # private work alike, unfiltered, and the niks3 cache is readable without auth.
      enable = false;
      server = "https://niks3-server.actionable-internal.work";
    };
  };
}
