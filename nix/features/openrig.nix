{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  inherit (config.services.impermanence) user userPersistPath;
  inherit (config.features.openrig) runtime;
  agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
  hindsightEnabled = config.services.hindsight.enable or false;
  runtimePackage =
    {
      claude = agents.claude-code;
      inherit (agents) codex;
    }.${
      runtime
    };
  openrig = pkgs.callPackage ../packages/openrig {
    kernelProvider = runtime;
    hindsightMcpUrl =
      if hindsightEnabled
      then "http://127.0.0.1:8888/mcp/"
      else null;
  };
  state = "${userPersistPath}${config.users.users.${user}.home}/.openrig";
  daemonPath = lib.makeBinPath [openrig pkgs.nodejs_22 pkgs.tmux agents.herdr runtimePackage];
in {
  options.features.openrig.runtime = lib.mkOption {
    type = lib.types.enum ["claude" "codex"];
    description = "Coding agent to install and use for the OpenRig kernel.";
  };

  config = {
    # Herdr's viewer panes need tmux on the session PATH.
    environment.systemPackages = [openrig pkgs.tmux agents.herdr runtimePackage];

    nix.settings = {
      substituters = ["https://cache.numtide.com"];
      trusted-public-keys = ["niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="];
    };

    home-manager.users.${user} = {
      # Codex and Pi share the Agent Skills directory. Claude Code has its own.
      home.file =
        {
          ".agents/skills/rigs".source = "${openrig}/share/openrig/rigs";
          ".claude/skills/rigs".source = "${openrig}/share/openrig/rigs";
        }
        // lib.optionalAttrs hindsightEnabled {
          ".agents/skills/hindsight-memory".source = ./hindsight-memory;
          ".claude/skills/hindsight-memory".source = ./hindsight-memory;
        };

      xdg.configFile."tmux/tmux.conf".text = ''
        # Let a focused Herdr tile resize its seat on OpenRig's isolated server.
        if-shell -F '#{m:openrig-*,#{b:socket_path}}' 'set-option -s focus-events on'
      '';

      programs.bash = {
        shellAliases.openrig = "_openrig_view";
        initExtra = ''
          _openrig_view() {
            local session="''${HERDR_SESSION:-}"
            local -a options=(--provider herdr)
            if [[ "''${HERDR_ENV:-}" != 1 ]]; then
              options+=(--window)
            elif [[ -n "''${HERDR_SOCKET_PATH:-}" && ! -S "$HERDR_SOCKET_PATH" && -S "''${XDG_CONFIG_HOME:-$HOME/.config}/herdr/sessions/openrig/herdr.sock" ]]; then
              session=openrig
            fi
            if [[ -n "$session" ]]; then
              options+=(--session "$session")
            fi
            rig terminal open saved:kernel "''${options[@]}" "$@"
          }
        '';
      };

      systemd.user.services.openrig-daemon = {
        Unit.Description = "OpenRig daemon";
        Service = {
          Type = "exec";
          ExecStart = "${lib.getExe pkgs.nodejs_22} ${openrig}/lib/openrig/node_modules/@openrig/cli/daemon/dist/index.js";
          WorkingDirectory = "%h";
          Environment = [
            "PATH=${daemonPath}:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin"
            "OPENRIG_HOME=%h/.openrig"
            "OPENRIG_BIND_HOST=127.0.0.1"
            "OPENRIG_TMUX_SERVER=isolated"
            "OPENRIG_PROVIDER_SELECTED=${runtime}"
          ];
          UMask = "0077";
          Restart = "on-failure";
          RestartPreventExitStatus = 69;
          # Seats in tmux survive a daemon restart.
          KillMode = "process";
        };
        Install.WantedBy = ["default.target"];
      };
    };

    environment.persistence.${userPersistPath}.users.${user}.directories = lib.mkIf config.services.impermanence.enable [
      {
        directory = ".openrig";
        mode = "0700";
      }
    ];

    features.backup.exclude = ["${state}/run" "${state}/daemon.log"];
  };
}
