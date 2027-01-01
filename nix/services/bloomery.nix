{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.bloomery-daemon;
  packages = inputs.bloomery.packages.${pkgs.stdenv.hostPlatform.system};
  socketDir = dirOf cfg.socketPath;
  daemonConfig = (pkgs.formats.toml {}).generate "bloomery-daemon.toml" cfg.settings;
in {
  options.services.bloomery-daemon = {
    enable = lib.mkEnableOption "Bloomery machine admission";
    socketPath = lib.mkOption {
      type = lib.types.str;
      default = "/run/bloomery/daemon.sock";
      description = "Unix socket shared by the daemon and local clients.";
    };
    settings = lib.genAttrs ["admission" "pressure"] (section:
      lib.mkOption {
        type = lib.types.attrsOf lib.types.ints.positive;
        description = "Host-specific ${section} settings for Bloomery.";
      });
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [packages.bloomery-wrapped];
    # PAM supplies the login default to graphical sessions and their children too.
    environment.sessionVariables.BLOOMERY_DAEMON_SOCKET = lib.mkDefault cfg.socketPath;

    users.groups.bloomery = {};
    users.users.bloomery-daemon = {
      isSystemUser = true;
      group = "bloomery";
      description = "Bloomery admission daemon";
    };
    users.users.tghanken.extraGroups = ["bloomery"];

    # A persistent directory, not RuntimeDirectory: the runner containers bind-mount it,
    # and a directory recreated on every daemon restart would leave their mounts stale.
    systemd.tmpfiles.settings."10-bloomery-daemon".${socketDir}.d = {
      user = "bloomery-daemon";
      group = "bloomery";
      mode = "0750";
    };

    systemd.sockets.bloomery-daemon = {
      wantedBy = ["sockets.target"];
      after = ["systemd-tmpfiles-setup.service"];
      listenStreams = [cfg.socketPath];
      socketConfig = {
        SocketUser = "bloomery-daemon";
        SocketGroup = "bloomery";
        SocketMode = "0660";
      };
    };

    systemd.services.bloomery-daemon = {
      description = "Bloomery machine admission daemon";
      documentation = ["https://github.com/actionable-work/bloomery/blob/main/.bloomery/specs/CLI/DAEMON/design/overview.md"];
      requires = ["bloomery-daemon.socket"];
      serviceConfig = {
        User = "bloomery-daemon";
        Group = "bloomery";
        ExecStart = "${packages.bloomery}/bin/bloomery daemon serve --socket ${cfg.socketPath} --config ${daemonConfig}";
        Restart = "on-failure";
        RestartSec = 2;

        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = ["AF_UNIX"];
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
