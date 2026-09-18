{
  config,
  pkgs,
  lib,
  ...
}: let
  normalizeScale = s:
    if builtins.isString s
    then let
      clean =
        if builtins.match ".*%$" s != null
        then builtins.substring 0 (builtins.stringLength s - 1) s
        else s;
      val = builtins.fromJSON clean;
    in
      if val > 10
      then val / 100.0
      else val * 1.0
    else if builtins.isInt s
    then
      if s > 10
      then s / 100.0
      else s * 1.0
    else if builtins.isFloat s
    then
      if s > 10.0
      then s / 100.0
      else s
    else 1.0;

  formatScale = s:
    if builtins.isString s && (builtins.match ".*%$" s == null)
    then s
    else toString (normalizeScale s);

  mkLogicalMonitor = m: ''
    <logicalmonitor>
      <x>${toString m.x}</x>
      <y>${toString m.y}</y>
      <scale>${formatScale m.scale}</scale>
      <primary>${
      if m.primary
      then "yes"
      else "no"
    }</primary>
      <monitor>
        <monitorspec>
          <connector>${m.connector}</connector>
          <vendor>${m.vendor}</vendor>
          <product>${m.product}</product>
          <serial>${m.serial}</serial>
        </monitorspec>
        <mode>
          <width>${toString m.width}</width>
          <height>${toString m.height}</height>
          <rate>${toString m.rate}</rate>
        </mode>
      </monitor>
    </logicalmonitor>
  '';

  monitorsXml = ''
    <monitors version="2">
      <configuration>
        ${lib.concatMapStrings mkLogicalMonitor config.display.monitors}
      </configuration>
    </monitors>
  '';
in {
  imports = [
    ../core
  ];

  options.display = {
    monitors = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          connector = lib.mkOption {
            type = lib.types.str;
            description = "Monitor connector name (e.g. eDP-1, DP-1, HDMI-1)";
          };
          vendor = lib.mkOption {
            type = lib.types.str;
            default = "unknown";
            description = "Monitor vendor ID";
          };
          product = lib.mkOption {
            type = lib.types.str;
            default = "unknown";
            description = "Monitor product ID";
          };
          serial = lib.mkOption {
            type = lib.types.str;
            default = "0x00000000";
            description = "Monitor serial number";
          };
          width = lib.mkOption {
            type = lib.types.int;
            description = "Resolution width";
          };
          height = lib.mkOption {
            type = lib.types.int;
            description = "Resolution height";
          };
          rate = lib.mkOption {
            type = lib.types.either lib.types.float lib.types.int;
            default = 60.0;
            description = "Refresh rate in Hz";
          };
          scale = lib.mkOption {
            type = lib.types.either lib.types.str (lib.types.either lib.types.float lib.types.int);
            default = 1.0;
            description = "Scale factor as a percent (e.g. 100, 150, '150%') or float ratio (1.0, 1.5, 1.2512478828430176)";
          };
          primary = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Whether this is the primary monitor";
          };
          x = lib.mkOption {
            type = lib.types.int;
            default = 0;
            description = "X position in virtual desktop";
          };
          y = lib.mkOption {
            type = lib.types.int;
            default = 0;
            description = "Y position in virtual desktop";
          };
        };
      });
      default = [];
      description = "List of physical monitor configurations for Cinnamon/Muffin display management.";
    };
  };

  config = {
    # Storage role
    storage.role = "workstation";

    # Workstations (especially laptops) retain auto-upgrade when online
    system.autoUpgrade.enable = lib.mkDefault true;

    # Bluetooth
    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings = {
        General = {
          Experimental = true;
        };
        Policy = {
          AutoEnable = "true";
        };
      };
    };
    boot.kernelParams = [
      "btusb.enable_autosuspend=0"
    ];

    # Sound with pipewire
    services.pulseaudio.enable = false;
    security.rtkit.enable = true;
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };

    # Desktop environment for tghanken
    home-manager.users.tghanken = {
      xresources.properties = {
        "Xcursor.size" = 16;
      };

      dconf.settings = {
        "org/cinnamon/muffin" = {
          experimental-features = ["scale-monitor-framebuffer" "x11-randr-fractional-scaling"];
        };
      };

      xdg.configFile = lib.mkIf (config.display.monitors != []) {
        "cinnamon-monitors.xml" = {
          force = true;
          text = monitorsXml;
        };
        "monitors.xml" = {
          force = true;
          text = monitorsXml;
        };
      };

      programs.firefox = {
        enable = true;
        configPath = ".mozilla/firefox";
      };
      programs.chromium = {
        enable = true;
        extensions = [
          {id = "nngceckbapebfimnlniiiahkandclblb";} # Bitwarden
        ];
      };

      programs.ghostty = {
        enable = true;
        systemd.enable = true;
      };

      home.packages = with pkgs; [
        mission-center
        google-chrome
      ];
    };

    # Enable the X11 windowing system.
    services.xserver.enable = true;
    services.xserver.displayManager.lightdm.enable = true;
    services.xserver.desktopManager.cinnamon.enable = true;
    programs.gnome-terminal.enable = false;
    services.xserver.xkb = {
      layout = "us";
      variant = "";
    };

    # Enable CUPS to print documents.
    services.printing.enable = true;

    # YubiKey & Smartcard support
    services.pcscd.enable = true;
    services.udev.packages = [pkgs.yubikey-personalization];
    environment.systemPackages = with pkgs; [
      teams-for-linux
      zoom-us
      slack
      spotify
      yubikey-manager
      age-plugin-yubikey
    ];

    features.backup.enable = lib.mkDefault true;

    features.sync = {
      enable = lib.mkDefault true;
      folders = {
        documents = {
          path = "/home/tghanken/Documents";
          id = "user-documents";
        };
        pictures = {
          path = "/home/tghanken/Pictures";
          id = "user-pictures";
        };
      };
    };

    disko.devices.zpool.zroot.datasets."cache/build" = {
      type = "zfs_fs";
      mountpoint = "/home/tghanken/.cache";
      options."com.sun:auto-snapshot" = "false";
    };

    environment.persistence."/persist/host".directories = [
      "/var/lib/bluetooth"
    ];

    environment.persistence."/persist/user".users.tghanken = {
      directories = [
        # Browsers & Desktop GUI
        ".mozilla"
        ".config/spotify"
        ".config/google-chrome"
        ".config/chromium"
        ".config/ghostty"
        ".config/Slack"
        ".config/dconf"
        ".cinnamon"
        ".local/share/cinnamon"
        ".local/share/keyrings"
        ".config/pulse"

        # Antigravity IDE, agent brains, transcripts, and workspaces
        ".gemini"
        ".antigravity"
        ".antigravity-ide"
        ".config/Antigravity"
        ".config/Antigravity IDE"

        # Cloud, Kubernetes & Container Credentials
        ".cloudflared"
        ".kube"
        ".docker"
        ".config/gcloud"
        ".railway"
        ".talos"
        ".fly"

        # IDEs, Code Editors & Tooling
        ".vscode"
        ".vscode-shared"
        ".config/Code"
        ".cursor"
        ".config/Cursor"
        ".config/cursor"

        # CLI & Shell Navigation State
        ".local/share/zoxide"

        # AI Runtimes & Agent Models
        ".codex"
        ".pi"
        ".lmstudio"
        ".config/LM Studio"
        ".config/LM-Studio"
        ".config/opencode"
        ".local/share/opencode"
        ".local/share/kilo"

        # Communication & Meetings
        ".thunderbird"
        ".config/teams-for-linux"
        ".zoom"
      ];

      files = [
        # Desktop Mime Associations & Meeting Configs
        ".config/mimeapps.list"
        ".config/zoom.conf"
        ".config/zoomus.conf"
      ];
    };
  };
}
