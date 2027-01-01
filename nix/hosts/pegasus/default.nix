{inputs, ...}: {
  imports = [
    # Hardware additions
    inputs.nixos-hardware.nixosModules.framework-amd-ai-300-series

    # Role
    ../../roles/workstation.nix

    # Features
    ../../features/development.nix
    ../../features/gaming.nix
    ../../services/bloomery.nix
  ];

  services.bloomery-daemon = {
    enable = true;
    settings.admission = {
      maxBuildJobs = 12; # One job per hardware thread.
      maxSlotsPerLease = 6; # One run can use six cores and leave half the slots free.
      maxEvalUnits = 8; # Room for two concurrent plans.
      plannerEvalWeight = 4; # Each plan consumes half the evaluation budget.
    };
    settings.pressure = {
      availableLowPercent = 15; # Throttle with about 7.2 GiB left for the desktop.
      availableHighPercent = 20; # Recover above 9.6 GiB to avoid rapid toggling.
    };
  };

  networking.hostId = "8561a55b";
  system.stateVersion = "25.11";

  storage.disks = [
    "/dev/disk/by-id/nvme-eui.e8238fa6bf530001001b448b42733398"
  ];
  storage.swap = {
    zfsEnd = "-58G";
    encryptedSize = "8G";
  };

  # Framework 13 Laptop Display (150% scaling)
  display.monitors = [
    {
      connector = "eDP-1";
      vendor = "BOE";
      product = "0x0bca";
      serial = "0x00000000";
      width = 2256;
      height = 1504;
      rate = "59.998512268066406";
      scale = 150; # 150% scaling
      primary = true;
    }
  ];
}
