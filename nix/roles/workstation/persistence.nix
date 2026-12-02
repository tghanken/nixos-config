_: {
  # Build cache dataset on ZFS pool
  disko.devices.zpool.zroot.datasets."cache/build" = {
    type = "zfs_fs";
    mountpoint = "/home/tghanken/.cache";
    options."com.sun:auto-snapshot" = "false";
  };

  # Persisted user state for the desktop applications this role installs (apps.nix, desktop.nix).
  #
  # Rules for everything under /persist/user:
  #  - Only state of software NixOS installs: profiles, sessions, history, databases.
  #  - Never configuration: that comes from home-manager. Where an app keeps config and state
  #    in one folder, persist the folder and let home-manager own the config files inside it.
  #  - Never credentials: those are agenix secrets (or a fresh login after boot).
  # Each feature module persists its own tools' state next to where it installs them.
  environment.persistence."/persist/user".users.tghanken = {
    directories = [
      # Browser profiles
      ".mozilla"
      ".config/google-chrome"
      ".config/chromium"

      # Communication & media app sessions
      ".config/Slack"
      ".config/teams-for-linux"
      ".zoom"
      ".config/spotify"

      # GNOME keyring (secrets stored by desktop apps)
      ".local/share/keyrings"
    ];
  };
}
