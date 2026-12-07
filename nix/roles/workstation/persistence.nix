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
      # Browser and mail profiles. Thunderbird must stay at .thunderbird, not ~/.config:
      # it only picks that path when the folder already exists (impermanence creates it at
      # boot, before Thunderbird starts); on a fresh start with no such folder it creates a
      # new profile in ~/.config/thunderbird instead, which is not persisted.
      ".mozilla"
      ".thunderbird"
      ".config/google-chrome"
      ".config/chromium"

      # Communication & media app sessions. Element stores the login session
      # and the encryption keys in .config/Element: losing it means logging in
      # again and losing access to encrypted message history.
      ".config/Slack"
      ".config/Element"
      ".config/teams-for-linux"
      ".zoom"
      ".config/spotify"

      # Launchers and icons apps create for themselves (Steam game shortcuts, Claude Code's
      # login callback handler). mimeapps.list inside stays owned by home-manager.
      ".local/share/applications"
      ".local/share/icons"

      # GNOME keyring (secrets stored by desktop apps)
      ".local/share/keyrings"

      # Nix CLI: flake nixConfig values accepted as trusted (trusted-settings.json), repl history
      ".local/share/nix"
    ];
  };

  # Persisted, but not uploaded: Chromium-based caches are downloaded or rebuilt again.
  # Profiles, sessions, IndexedDB, extensions and their settings stay. Installed extensions
  # (Extensions/) must be backed up: Chrome does not re-download missing extension files, it
  # marks the extension corrupted.
  features.backup.exclude = let
    apps = [".config/google-chrome" ".config/chromium" ".config/Slack" ".config/Element" ".config/teams-for-linux"];
    # Thunderbird's IMAP offline-sync copies live on the server; Local Folders (Mail/) do not,
    # so only ImapMail is excluded.
    thunderbirdImapMail = ["/persist/user/home/tghanken/.thunderbird/*/ImapMail"];
    caches = [
      "Cache"
      "Code Cache"
      "GPUCache"
      "DawnGraphiteCache"
      "DawnWebGPUCache"
      "Service Worker/CacheStorage"
      "Service Worker/ScriptCache"
      "GrShaderCache"
      "ShaderCache"
      "component_crx_cache"
      "extensions_crx_cache"
      # Components Chromium downloads on its own (models, TTS engine, block lists)
      "screen_ai"
      "optimization_guide_model_store"
      "WasmTtsEngine"
      "Safe Browsing"
      "CertificateRevocation"
      # Diagnostics nobody restores
      "Crash Reports"
      "logs"
    ];
  in
    thunderbirdImapMail
    ++ builtins.concatMap (app: map (c: "/persist/user/home/tghanken/${app}/**/${c}") caches) apps;
}
