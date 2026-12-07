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
  # A launch_wrapper that gives each Codex seat its own Hindsight bank. Copied from
  # actionable-work/openrig-pipelines pipeline/hindsight/codex-hindsight-wrapper; keep in step.
  codexHindsightWrapper = pkgs.writeShellScriptBin "codex-hindsight-wrapper" (builtins.readFile ./codex-hindsight-wrapper.sh);

  # The daemon's PATH. OpenRig finds a bare launch_wrapper command on it. Seats don't
  # inherit it: OpenRig gives them their own PATH (a seat-bin folder, then the user
  # profile and /run/current-system/sw/bin), so tools seats run go in systemPackages.
  daemonPath =
    lib.makeBinPath ([openrig pkgs.nodejs_22 pkgs.tmux agents.herdr runtimePackage]
      ++ lib.optional hindsightEnabled codexHindsightWrapper);

  # OpenRig's default port; nothing here overrides it.
  daemonPort = 7433;
  # Shared by the daemon and `rig start`, which must find the same home and tmux server.
  daemonEnvironment = [
    "PATH=${daemonPath}:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin"
    "OPENRIG_HOME=%h/.openrig"
    "OPENRIG_BIND_HOST=127.0.0.1"
    "OPENRIG_TMUX_SERVER=isolated"
    "OPENRIG_PROVIDER_SELECTED=${runtime}"
  ];

  # GitHub token for seats: a fine-grained PAT for every actionable-work repository.
  # Create it with: just edit-secret openrig_gh_token && just rekey-secrets
  ghTokenAge = ../core/secrets/secret_files/openrig_gh_token.age;
  hasGhToken = builtins.pathExists ghTokenAge;

  # Seats have no session bus, so gh cannot read its keyring login there. Inside a seat
  # (OPENRIG_NODE_ID is set) this gh reads the seat token instead; elsewhere it is plain gh.
  # git's credential helper runs this gh too. Seats find it in the per-user profile, a path
  # that does not change, so running seats get it without restarting OpenRig's tmux server.
  ghForSeats = pkgs.symlinkJoin {
    name = "gh-openrig-${pkgs.gh.version}";
    paths = [pkgs.gh];
    nativeBuildInputs = [pkgs.makeWrapper];
    postBuild = ''
      wrapProgram "$out/bin/gh" --run ${lib.escapeShellArg ''
        if [ -z "''${GH_TOKEN:-}" ] && [ -n "''${OPENRIG_NODE_ID:-}" ] && [ -r ${config.age.secrets.openrig_gh_token.path} ]; then
          GH_TOKEN=$(< ${config.age.secrets.openrig_gh_token.path})
          export GH_TOKEN
        fi''}
    '';
    meta.mainProgram = "gh";
  };

  # Inside a seat, git reaches GitHub over HTTPS, so it authenticates with the seat token
  # through gh's credential helper instead of the personal SSH key; jj runs git, so it
  # follows. Elsewhere it is plain git. OpenRig gives seats a curated environment that
  # drops GIT_CONFIG_* set on the daemon, so the rewrite is added here, per call.
  gitForSeats = pkgs.symlinkJoin {
    name = "git-openrig-${pkgs.git.version}";
    paths = [pkgs.git];
    nativeBuildInputs = [pkgs.makeWrapper];
    postBuild = ''
      wrapProgram "$out/bin/git" --run ${lib.escapeShellArg ''
        if [ -n "''${OPENRIG_NODE_ID:-}" ]; then
          n=''${GIT_CONFIG_COUNT:-0}
          export "GIT_CONFIG_KEY_$n=url.https://github.com/.insteadOf" "GIT_CONFIG_VALUE_$n=git@github.com:"
          n=$((n + 1))
          export "GIT_CONFIG_KEY_$n=url.https://github.com/.insteadOf" "GIT_CONFIG_VALUE_$n=ssh://git@github.com/"
          export GIT_CONFIG_COUNT=$((n + 1))
        fi''}
    '';
    meta.mainProgram = "git";
  };
in {
  options.features.openrig.runtime = lib.mkOption {
    type = lib.types.enum ["claude" "codex"];
    description = "Coding agent to install and use for the OpenRig kernel.";
  };

  config = {
    # Herdr's viewer panes need tmux on the session PATH. Seats need python3: OpenRig's
    # refocus hook runs it by name, and so do the pipeline scripts seats run.
    environment.systemPackages = [openrig pkgs.tmux agents.herdr runtimePackage pkgs.python3];

    nix.settings = {
      substituters = ["https://cache.numtide.com"];
      trusted-public-keys = ["niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="];
    };

    home-manager.users.${user} = {
      programs.gh.package = lib.mkIf hasGhToken ghForSeats;
      programs.git.package = lib.mkIf hasGhToken gitForSeats;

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
          Environment = daemonEnvironment;
          UMask = "0077";
          Restart = "on-failure";
          RestartPreventExitStatus = 69;
          # Seats in tmux survive a daemon restart.
          KillMode = "process";
        };
        Install.WantedBy = ["default.target"];
      };

      # Bring back every rig that was running before a reboot. `--last` leaves rigs stopped on
      # purpose (rig down, rig seat stop) down, and skips rigs that are already running, so a
      # rerun (e.g. after a daemon restart) is harmless. The kernel is the daemon's own job.
      systemd.user.services.openrig-restore = {
        Unit = {
          Description = "Restore OpenRig rigs that were last running";
          Requires = ["openrig-daemon.service"];
          After = ["openrig-daemon.service"];
        };
        Service = {
          Type = "oneshot";
          RemainAfterExit = true;
          WorkingDirectory = "%h";
          Environment = daemonEnvironment;
          UMask = "0077";
          # rig start starts a daemon of its own when it reads the last boot's daemon.json as
          # stale, so wait until the systemd daemon answers before running it.
          ExecStartPre = "${lib.getExe pkgs.curl} --fail --silent --show-error --output /dev/null --max-time 5 --retry 60 --retry-delay 2 --retry-connrefused --retry-all-errors http://127.0.0.1:${toString daemonPort}/healthz";
          ExecStart = "${openrig}/bin/rig start --last";
          # Restores run one at a time; each seat can take a while to come back.
          TimeoutStartSec = "30min";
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

    age.secrets.openrig_gh_token = lib.mkIf hasGhToken {
      rekeyFile = ghTokenAge;
      owner = user;
      group = "users";
      mode = "0400";
    };

    features.backup.exclude = ["${state}/run" "${state}/daemon.log"];
  };
}
