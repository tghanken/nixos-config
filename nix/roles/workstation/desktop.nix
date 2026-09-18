{
  config,
  lib,
  ...
}: {
  options.desktop = {
    pinnedApps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "nemo.desktop"
        "google-chrome.desktop"
        "com.mitchellh.ghostty.desktop"
        "dev.zed.Zed.desktop"
        "antigravity-ide.desktop"
        "slack.desktop"
        "spotify.desktop"
      ];
      description = "List of .desktop application IDs pinned to the Cinnamon desktop panel.";
    };

    favoriteApps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = config.desktop.pinnedApps;
      description = "List of .desktop application IDs pinned to the Cinnamon start menu favorites.";
    };
  };

  config = {
    # Enable the X11 windowing system with Cinnamon desktop.
    services.xserver = {
      enable = true;
      displayManager.lightdm.enable = true;
      desktopManager.cinnamon.enable = true;
      xkb = {
        layout = "us";
        variant = "";
      };
    };

    # Suppress default GNOME terminal in favor of Ghostty
    programs.gnome-terminal.enable = false;

    home-manager.users.tghanken = {
      xresources.properties = {
        "Xcursor.size" = 16;
      };

      dconf.settings = {
        "org/cinnamon" = {
          favorite-apps = config.desktop.favoriteApps;
        };
      };

      xdg.configFile."cinnamon/spices/grouped-window-list@cinnamon.org/2.json" = {
        force = true;
        text = builtins.toJSON {
          pinned-apps = {
            type = "generic";
            default = [
              "nemo.desktop"
              "firefox.desktop"
              "org.gnome.Terminal.desktop"
            ];
            value = config.desktop.pinnedApps;
          };
        };
      };
    };
  };
}
