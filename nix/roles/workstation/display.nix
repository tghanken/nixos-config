{
  config,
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

  resolveScale = m: let
    s = m.scale;
  in
    # Handle Framework 13 2256x1504 panel exact Mutter/Muffin fractional scales
    # (Mutter requires integer logical dimensions: 1504 / 1002 = 1.5009980201721191)
    if m.width == 2256 && m.height == 1504
    then
      if s == 150 || s == "150%" || s == 1.5 || s == "1.5" || s == "1.500000"
      then "1.5009980201721191"
      else if s == 125 || s == "125%" || s == 1.25 || s == "1.25" || s == "1.250000"
      then "1.2512478828430176"
      else if s == 175 || s == "175%" || s == 1.75 || s == "1.75" || s == "1.750000"
      then "1.7488372325897217"
      else formatScale s
    else formatScale s;

  resolveRate = m: let
    r = m.rate;
  in
    if builtins.isString r
    then r
    else if m.width == 2256 && m.height == 1504 && (r == 60 || r == 60.0 || r == 59.998512268066406)
    then "59.998512268066406"
    else toString r;

  mkLogicalMonitor = m: ''
    <logicalmonitor>
      <x>${toString m.x}</x>
      <y>${toString m.y}</y>
      <scale>${resolveScale m}</scale>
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
          <rate>${resolveRate m}</rate>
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
            type = lib.types.either lib.types.str (lib.types.either lib.types.float lib.types.int);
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
    home-manager.users.tghanken = {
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
    };
  };
}
