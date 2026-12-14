{lib, ...}: rec {
  /*
  Sanitizes evaluated disko.devices attrset for clean JSON serialization,
  recursively stripping internal private attributes prefixed with `_`.
  */
  sanitizeDiskoDevices = val:
    if builtins.isAttrs val
    then
      builtins.mapAttrs (_: sanitizeDiskoDevices)
      (removeAttrs val (builtins.filter (k: builtins.substring 0 1 k == "_") (builtins.attrNames val)))
    else if builtins.isList val
    then map sanitizeDiskoDevices val
    else val;

  /*
  Generates a standardized disko ZFS configuration.

  Arguments:
  - role: "workstation" | "server-local" | "server-remote"
  - disks: list of device strings, e.g. [ "/dev/disk/by-id/..." ]
  - swap: optional swap overrides:
    - encryptedSize: string (e.g. "8G", "10G")
    - zfsEnd: string (e.g. "-58G", "-140G", "-4G")
    - hibernation: bool (default true for workstation)
  */
  mkDiskLayout = {
    role ? "server-local",
    disks,
    swap ? {},
  }: let
    isWorkstation = role == "workstation";
    isServerRemote = role == "server-remote";

    # Swap configuration defaults
    encryptedSwapSize =
      swap.encryptedSize or (
        if isWorkstation
        then "8G"
        else if isServerRemote
        then "4G"
        else null
      );
    zfsPartitionEnd =
      swap.zfsEnd or (
        if isWorkstation
        then "-58G"
        else if isServerRemote
        then "-4G"
        else null
      );
    hasHibernationSwap = isWorkstation && (swap.hibernation or true);

    primaryDiskDevice = builtins.elemAt disks 0;
    secondaryDiskDevices = lib.drop 1 disks;
    hasMultipleDisks = builtins.length disks > 1;

    espSize =
      if isServerRemote
      then "512M"
      else "1G";

    primaryDiskName =
      if hasMultipleDisks
      then "primary"
      else "boot";

    # Primary disk partition definition
    primaryPartitions =
      {
        ESP = {
          size = espSize;
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
          };
          priority = 1;
        };
        zfs =
          {
            priority = 2;
            content = {
              type = "zfs";
              pool = "zroot";
            };
          }
          // (
            if zfsPartitionEnd != null
            then {end = zfsPartitionEnd;}
            else {size = "100%";}
          );
      }
      // lib.optionalAttrs (encryptedSwapSize != null && (isServerRemote || hasHibernationSwap)) {
        encryptedSwap = {
          size =
            if isServerRemote
            then "100%"
            else encryptedSwapSize;
          priority = 100;
          content = {
            type = "swap";
            randomEncryption = true;
            priority = 100;
          };
        };
      }
      // lib.optionalAttrs hasHibernationSwap {
        plainSwap = {
          size = "100%";
          content = {
            type = "swap";
            discardPolicy = "both";
            resumeDevice = true;
          };
        };
      };

    # Primary disk configuration
    primaryDiskConfig = {
      type = "disk";
      device = primaryDiskDevice;
      content = {
        type = "gpt";
        partitions = primaryPartitions;
      };
    };

    # Secondary disks (for striped pools, e.g. hercules)
    namedSecondaryDisks =
      lib.imap1 (
        index: device: let
          name =
            if index == 1
            then "secondary"
            else "disk${toString (index + 1)}";
        in {
          inherit name;
          value = {
            type = "disk";
            inherit device;
            content = {
              type = "gpt";
              partitions = {
                zfs = {
                  size = "100%";
                  priority = 1;
                  content = {
                    type = "zfs";
                    pool = "zroot";
                  };
                };
              };
            };
          };
        }
      )
      secondaryDiskDevices;

    secondaryDiskMap = builtins.listToAttrs namedSecondaryDisks;

    allDisks =
      {
        ${primaryDiskName} = primaryDiskConfig;
      }
      // secondaryDiskMap;

    vdevMembers =
      if hasMultipleDisks
      then ["primary"] ++ (map (d: d.name) namedSecondaryDisks)
      else [primaryDiskName];
  in {
    disk = allDisks;
    zpool = {
      zroot = {
        type = "zpool";
        mode = {
          topology = {
            type = "topology";
            cache = [];
            vdev = [
              {
                members = vdevMembers;
              }
            ];
          };
        };
        rootFsOptions = {
          xattr = "sa";
          compression = "lz4";
          atime = "off";
          recordsize = "64K";
          "com.sun:auto-snapshot" = "false";
        };
        options = {
          ashift = "12";
          autotrim = "on";
        };
        mountpoint = null;
        datasets = {
          reserved = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              refreservation = "15G";
            };
          };
          local = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              "com.sun:auto-snapshot" = "false";
            };
          };
          "local/root" = {
            type = "zfs_fs";
            mountpoint = "/";
            options."com.sun:auto-snapshot" = "false";
            postCreateHook = "zfs list -t snapshot -H -o name | grep -E '^zroot/local/root@blank$' || zfs snapshot zroot/local/root@blank";
          };
          "local/nix" = {
            type = "zfs_fs";
            mountpoint = "/nix";
            options = {
              atime = "off";
              "com.sun:auto-snapshot" = "false";
            };
          };
          # Throwaway scratch datasets. Agent test gates run fsync-heavy suites in the
          # Nix sandbox (S3 servers, sqlite), which on local/nix wrote ~1.3 TB/day/drive,
          # doubled by the ZIL; agents also fill /tmp with repo copies and build output.
          # Nothing here must survive a crash, so skip sync writes and keep a single
          # copy of most metadata. On an existing host, create both before switching (-u: mount /tmp at next boot):
          #   zfs create -o mountpoint=/nix/var/nix/builds -o sync=disabled \
          #     -o redundant_metadata=most -o com.sun:auto-snapshot=false zroot/local/nix-builds
          #   zfs create -u -o mountpoint=/tmp -o sync=disabled \
          #     -o redundant_metadata=most -o com.sun:auto-snapshot=false zroot/local/tmp
          "local/nix-builds" = {
            type = "zfs_fs";
            mountpoint = "/nix/var/nix/builds";
            options = {
              sync = "disabled";
              redundant_metadata = "most";
              "com.sun:auto-snapshot" = "false";
            };
          };
          # Outside local/root, so the boot rollback no longer empties it:
          # storage.nix sets boot.tmp.cleanOnBoot instead.
          "local/tmp" = {
            type = "zfs_fs";
            mountpoint = "/tmp";
            options = {
              sync = "disabled";
              redundant_metadata = "most";
              "com.sun:auto-snapshot" = "false";
            };
          };
          "local/var" = {
            type = "zfs_fs";
            mountpoint = "/var";
            options."com.sun:auto-snapshot" = "false";
          };
          cache = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              "com.sun:auto-snapshot" = "false";
            };
          };
          safe = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              "com.sun:auto-snapshot" = "true";
            };
          };
          "safe/host" = {
            type = "zfs_fs";
            mountpoint = "/persist/host";
            options."com.sun:auto-snapshot" = "true";
          };
          "safe/user" = {
            type = "zfs_fs";
            mountpoint = "/persist/user";
            options."com.sun:auto-snapshot" = "true";
          };
        };
      };
    };
  };
}
