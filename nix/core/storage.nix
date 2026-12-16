{
  lib,
  config,
  ...
}: let
  diskoLib = import ../lib/disko.nix {inherit lib;};
in {
  options.storage = {
    zfsArcMaxGiB = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "ZFS ARC limit in GiB, or null for automatic sizing.";
    };

    role = lib.mkOption {
      type = lib.types.enum ["workstation" "server-local" "server-remote"];
      default = "server-local";
      description = "Storage role informing Disko partition layout and swap profile.";
    };

    disks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "List of disk block devices for Disko.";
    };

    swap = {
      encryptedSize = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Size of encrypted swap partition.";
      };

      zfsEnd = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Partition end boundary for ZFS pool partition.";
      };

      hibernation = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to allocate plain swap for hibernation (workstation only).";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (config.storage.zfsArcMaxGiB != null) {
      boot.kernelParams = ["zfs.zfs_arc_max=${toString (config.storage.zfsArcMaxGiB * 1024 * 1024 * 1024)}"];
    })
    {
      assertions = [
        {
          assertion = config.storage.disks != [] || (config.disko.devices ? disk && config.disko.devices.disk != {});
          message = "storage.disks must be specified (or disko.devices.disk configured) for host '${config.networking.hostName}'";
        }
      ];
    }
    (lib.mkIf (config.storage.disks != []) {
      disko.devices = diskoLib.mkDiskLayout {
        inherit (config.storage) role disks;
        swap = lib.filterAttrs (_: v: v != null) config.storage.swap;
      };
      # /tmp is its own dataset (local/tmp), outside the root rollback; empty it at boot.
      boot.tmp.cleanOnBoot = true;
    })
  ];
}
