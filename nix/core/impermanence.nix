{
  inputs,
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkOption mkIf mkDefault types;
  cfg = config.services.impermanence;
in {
  imports = [
    inputs.impermanence.nixosModules.impermanence
  ];

  options.services.impermanence = {
    enable = mkEnableOption "Impermanence root rollback and persistence" // {default = true;};
    hostPersistPath = mkOption {
      type = types.str;
      default = "/persist/host";
      description = "Root path where host-specific persistent files and directories are mounted.";
    };
    userPersistPath = mkOption {
      type = types.str;
      default = "/persist/user";
      description = "Root path where user-specific persistent files and directories are mounted.";
    };
    persistPath = mkOption {
      type = types.str;
      default = "/persist/host";
      description = "Alias/default for host-specific persistent root.";
    };
    user = mkOption {
      type = types.str;
      default = "tghanken";
      description = "Primary user whose home directory is managed under impermanence.";
    };
    rollback = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to roll back root dataset to @blank in initrd.";
      };
      rootDataset = mkOption {
        type = types.str;
        default = "zroot/local/root";
        description = "ZFS root dataset name to roll back to @blank.";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.enable || config.fileSystems ? "${cfg.hostPersistPath}";
        message = "Impermanence is enabled on '${config.networking.hostName}', but hostPersistPath '${cfg.hostPersistPath}' is not defined in fileSystems. Persistent state would be written to ephemeral root and lost on reboot!";
      }
      {
        assertion = !cfg.enable || !builtins.hasAttr "${cfg.userPersistPath}" config.environment.persistence || config.fileSystems ? "${cfg.userPersistPath}";
        message = "User persistence is configured under '${cfg.userPersistPath}' on '${config.networking.hostName}', but that mount point is not defined in fileSystems!";
      }
      {
        assertion = !cfg.rollback.enable || cfg.rollback.rootDataset != "";
        message = "Impermanence rollback is enabled on '${config.networking.hostName}', but rollback.rootDataset is empty!";
      }
    ];

    # Permit emergency shell access in initrd without requiring a root password
    boot.initrd.systemd.emergencyAccess = mkDefault true;

    # In systemd stage-1, roll back root dataset before mounting sysroot
    boot.initrd.systemd.services.initrd-rollback = mkIf cfg.rollback.enable {
      description = "Rollback ZFS root dataset to @blank";
      wantedBy = ["initrd.target"];
      after = ["zfs-import-zroot.service"];
      before = ["sysroot.mount"];
      path = [pkgs.zfs pkgs.coreutils];
      unitConfig.DefaultDependencies = "no";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        TARGET="${cfg.rollback.rootDataset}@blank"
        if zfs list -t snapshot -H -o name "$TARGET" >/dev/null 2>&1; then
          echo "==> Rolling back root dataset to $TARGET..."
          if ! zfs rollback -r "$TARGET"; then
            echo "WARNING: Failed to rollback root dataset to '$TARGET'! Continuing boot." >&2
          fi
        else
          echo "WARNING: Rollback target snapshot '$TARGET' does not exist! Skipping rollback to permit boot." >&2
        fi
      '';
    };

    # Filesystems used for persistent / ephemeral mounts must be marked neededForBoot
    fileSystems = {
      "/var".neededForBoot = mkIf (config.fileSystems ? "/var") (mkDefault true);
      "${cfg.hostPersistPath}".neededForBoot = mkIf (config.fileSystems ? "${cfg.hostPersistPath}") (mkDefault true);
      "${cfg.userPersistPath}".neededForBoot = mkIf (config.fileSystems ? "${cfg.userPersistPath}") (mkDefault true);
    };

    # Automatically derive directory ownership for filesystems mounted inside user home or /data
    systemd.tmpfiles.rules = let
      userHome = "/home/${cfg.user}";
      managedMounts = lib.filterAttrs (mp: _: (lib.hasPrefix userHome mp && mp != userHome) || mp == "/data/models") config.fileSystems;
    in
      [
        "d ${userHome} 0700 ${cfg.user} users -"
        "d ${cfg.hostPersistPath} 0755 root root -"
        "d ${cfg.userPersistPath} 0755 root root -"
        "d ${cfg.userPersistPath}${userHome} 0700 ${cfg.user} users -"
      ]
      ++ (lib.mapAttrsToList (mp: _: "d ${mp} 0755 ${cfg.user} users -") managedMounts);

    # Base OS persistent files and directories (Tier 3: Host Persistent)
    environment.persistence.${cfg.hostPersistPath} = {
      hideMounts = true;
      directories = [
        "/var/log"
        "/var/lib/nixos"
        "/var/lib/systemd"
      ];
      files = [
        "/etc/machine-id"
        "/etc/ssh/ssh_host_ed25519_key"
        "/etc/ssh/ssh_host_ed25519_key.pub"
      ];
    };

    # Hide bind mounts for user persistence from desktop file managers
    environment.persistence.${cfg.userPersistPath} = {
      hideMounts = true;
    };

    # Ensure agenix finds host keys regardless of mount state
    age.identityPaths = [
      "${cfg.hostPersistPath}/etc/ssh/ssh_host_ed25519_key"
      "/etc/ssh/ssh_host_ed25519_key"
    ];
  };
}
