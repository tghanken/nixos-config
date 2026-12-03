{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.features.gaming;

  # Known games and where they keep local saves, relative to the home directory.
  # Only add games whose saves are not already synced by Steam Cloud or the game itself,
  # and keep paths as narrow as possible (saves, not caches or shader data).
  saveRegistry = {
    # Paradox (saves, settings and local mods live together under each game's folder)
    crusader-kings-3 = [".local/share/Paradox Interactive/Crusader Kings III"];
    hearts-of-iron-4 = [".local/share/Paradox Interactive/Hearts of Iron IV"];
    victoria-3 = [".local/share/Paradox Interactive/Victoria 3"];

    slay-the-spire-2 = [".local/share/SlayTheSpire2"];
    melvor-idle = [".config/Melvor Idle"];
    melvor-idle-2 = [".local/share/Games By Malcs/Melvor Idle 2"];

    # Sim / strategy
    star-traders-2 = [".config/startraders2" ".config/startraders2_mods"];
    motorsport-manager = [".config/unity3d/Playsport Games/Motorsport Manager"];
    shapez-2 = [".config/unity3d/tobspr Games/shapez 2"];
    voxel-tycoon = [".config/unity3d/VoxelTycoon/VoxelTycoon"];
    space-idle = [".local/share/godot/app_userdata/SpaceIdle"];
    battletech = [".config/unity3d/Harebrained Schemes/BATTLETECH" "My Games/BattleTech"];
    upload-labs = [".local/share/Upload Labs"];
    startup-company = [".config/unity3d/2Awesome Partners/Startup Company"];
    menace = [".config/unity3d/Overhype Studios/Menace"];
  };
in {
  options.features.gaming.saves = mkOption {
    type = types.listOf (types.enum (builtins.attrNames saveRegistry));
    default = [];
    example = ["slay-the-spire-2" "victoria-3"];
    description = ''
      Games whose local saves are persisted (and backed up) under /persist/user.
      Names come from the save registry in nix/features/gaming.nix; add new games there.
    '';
  };

  config = {
    programs.steam = {
      enable = true;
      remotePlay.openFirewall = true;
      dedicatedServer.openFirewall = true;
      localNetworkGameTransfers.openFirewall = true;
      protontricks.enable = true;
    };

    disko.devices.zpool.zroot.datasets."cache/steam" = {
      type = "zfs_fs";
      mountpoint = "/home/tghanken/.local/share/Steam";
      options."com.sun:auto-snapshot" = "false";
    };

    desktop.pinnedApps = lib.mkAfter ["steam.desktop"];

    # ~/.steam holds registry.vdf (AutoLoginUser, RememberPassword) and the runtime symlinks
    # into ~/.local/share/Steam. Without it Steam forgets who to log in as after every boot.
    environment.persistence."/persist/user".users.tghanken.directories =
      [".steam"]
      ++ lib.concatMap (game: saveRegistry.${game}) cfg.saves;

    # Persisted, but not uploaded: the games rebuild these themselves.
    features.backup.exclude = map (d: "/persist/user/home/tghanken/.local/share/Paradox Interactive/*/${d}") [
      "shadercache"
      ".launcher-cache"
      "logs"
    ];
  };
}
