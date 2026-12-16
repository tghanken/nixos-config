/*
GitHub Actions self-hosted runners: one NixOS container per GitHub owner.

Each owner gets its own container and agenix PAT so tokens are not shared
across personal vs org boundaries. See github-runner.md for auth setup.

  just es github_runner_<owner>

Token file must be exactly one line with no trailing newline.
*/
top @ {
  config,
  lib,
  pkgs,
  inputs,
  ...
}: let
  inherit (lib) types mkOption mkIf mkMerge listToAttrs nameValuePair optionalAttrs optionals unique groupBy mapAttrsToList concatMap range;
  cfg = config.services.github-runner-containers;

  # GitHub refuses runners a few releases behind ("Runner version ... is deprecated and cannot
  # receive messages"), and nixpkgs disables self-update. Track nixos-unstable for the runner
  # only; bump it with `nix flake update nixpkgs-unstable` when runners go offline.
  runnerPackage = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.github-runner;

  runnerUser = "github-runner";
  encryptedPath = ../core/secrets/secret_files;

  sanitizeSecret = s: lib.replaceStrings ["-" "."] ["_" "_"] s;
  # nixos-containers disallow underscores in names
  sanitizeContainer = s: lib.replaceStrings ["_" "."] ["-" "-"] s;
  # Poor man's zero-padding for indices up to 99 (matches github-nix-ci).
  paddedNum = n:
    if n < 10
    then "0${toString n}"
    else toString n;
  secretNameForOwner = owner: "github_runner_${sanitizeSecret owner}";
  containerNameForOwner = owner: "github-runners-${sanitizeContainer owner}";
  # repo = null registers the runner for the whole organization.
  runnerScope = runner:
    if runner.repo == null
    then "org"
    else runner.repo;
  runnerServiceName = runner: index: "${sanitizeSecret runner.owner}-${sanitizeSecret (runnerScope runner)}-${paddedNum index}";
  runnerGithubName = runner: index: "${runner.owner}-${runnerScope runner}-${hostName}-${paddedNum index}";
  runnerUrl = runner:
    if runner.repo == null
    then "https://github.com/${runner.owner}"
    else "https://github.com/${runner.owner}/${runner.repo}";
  # Expand each declaration into `num` concrete runner instances.
  expandRunners = runners:
    concatMap (
      runner:
        map (index: {inherit runner index;}) (range 1 runner.num)
    )
    runners;

  owners = unique (map (r: r.owner) cfg.runners);
  runnersByOwner = groupBy (r: r.owner) cfg.runners;

  health = cfg.healthCheck;
  healthUnits = makeUnit:
    listToAttrs (map (owner: let
      container = containerNameForOwner owner;
      units = map ({
        runner,
        index,
      }: "github-runner-${runnerServiceName runner index}.service")
      (expandRunners runnersByOwner.${owner});
    in
      nameValuePair "${container}-health" (makeUnit container units))
    owners);

  healthCheck = pkgs.writeShellApplication {
    name = "github-runner-health";
    runtimeInputs = [pkgs.systemd pkgs.util-linux pkgs.gawk pkgs.coreutils];
    text = ''
      container=$1
      shift
      : "''${1:?expected runner units}"
      window=${toString health.windowSec}
      stamp="$STATE_DIRECTORY/last-restart"

      decide() {
        local leader units
        # machined knows the leader even when systemctl -M cannot reach the bus.
        if ! leader=$(machinectl show "$container" -p Leader --value) || [[ ! $leader =~ ^[1-9][0-9]*$ ]]; then
          echo "suppressed - query failed - cannot determine container leader"
          return
        fi
        if ! units=$(nsenter --target "$leader" --all -- systemctl show "$@" --all \
          -p Id,LoadState,ActiveState,ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic,NRestarts,Result); then
          echo "suppressed - query failed - cannot read runner units"
          return
        fi

        # Both clocks are monotonic. NRestarts alone includes old and successful jobs.
        awk -v names="$*" -v cutoff="$(( (BASH_MONOSECONDS - window) * 1000000 ))" '
          BEGIN {
            RS = ""; FS = "\n"; allDown = 1
            expected = split(names, ids, " ")
            for (i in ids) wanted[ids[i]] = 1
            split("Id LoadState ActiveState Result ActiveEnterTimestampMonotonic InactiveExitTimestampMonotonic NRestarts", fields, " ")
          }
          {
            delete p
            for (i = 1; i <= NF; i++) {
              split($i, pair, "=")
              p[pair[1]] = pair[2]
            }
            id = p["Id"]
            if (!id) reason = "missing field Id on unit #" NR
            else if (!(id in wanted)) reason = "unexpected unit " id
            else if (id in starts) reason = "duplicate unit " id
            else {
              for (i in fields) {
                field = fields[i]
                if (p[field] == "") reason = "missing field " field " on unit " id
                else if (field ~ /Monotonic$|^NRestarts$/ && p[field] !~ /^[0-9]+$/)
                  reason = "invalid field " field " on unit " id
              }
              if (!reason && p["LoadState"] != "loaded") reason = "unit " id " is " p["LoadState"]
            }
            state = p["ActiveState"]
            entered = p["ActiveEnterTimestampMonotonic"]
            starts[id] = started = p["InactiveExitTimestampMonotonic"]
            retries = p["NRestarts"]
            if (state == "active") {
              active = 1
              if (entered > 0 && entered <= cutoff) stable = 1
            }
            if (state != "failed" && state != "activating") allDown = 0
            if (state == "failed" || p["Result"] != "success") failure = 1
            if (retries > 0 && started > 0 && started >= cutoff) recent = 1
          }
          END {
            if (NR != expected) { print "suppressed - unit count " NR " != expected " expected; exit }
            if (reason) { print "suppressed - " reason; exit }
            if (stable || (!allDown && !recent)) print "healthy"
            else if (active) print "listening"
            else if (allDown && !failure) print "starting"
            else print "unhealthy"
            for (id in starts) print id, starts[id]
          }
        ' <<< "$units"
      }

      # A young listener can already be working. Wait for it to exit or mature.
      # One new start per unit is normal after an ephemeral job. Count changes
      # by unit ID, regardless of query order, and let any stable peer veto
      # recovery through the final sample.
      declare -A previous=() changes=()
      looping=0
      deadline=$((BASH_MONOSECONDS + window))
      while true; do
        sample=$(decide "$@")
        {
          read -r decision
          while read -r id started; do
            lastStart=''${previous[$id]:-0}
            if (( started > lastStart )); then
              if (( lastStart > 0 )); then
                changes[$id]=$(( ''${changes[$id]:-0} + 1 ))
                if (( changes[$id] >= 2 )); then looping=1; fi
              fi
              previous[$id]=$started
            fi
          done
        } <<< "$sample"
        case "$decision" in
          "suppressed - "*)
            echo "<4>$container $decision" >&2
            exit 0
            ;;
          healthy) echo "$container healthy"; exit 0 ;;
          unhealthy) break ;;
          listening|starting)
            if (( BASH_MONOSECONDS >= deadline )); then
              if [[ "$decision" == starting ]] || (( looping )); then break; fi
              echo "$container suppressed - active listener"
              exit 0
            fi
            sleep 10
            ;;
          *) echo "Unexpected health decision: $decision" >&2; exit 2 ;;
        esac
      done

      if [[ -e "$stamp" ]]; then
        last=$(stat -c %Y "$stamp")
        if (( EPOCHSECONDS - last < ${toString health.cooldownSec} )); then
          echo "$container suppressed - restart cooldown"
          exit 0
        fi
      fi
      touch "$stamp"
      echo "$container restarting - runner units unhealthy"
      systemctl try-restart "container@$container.service"
    '';
  };

  hostDockerGid = config.users.groups.docker.gid or null;
  hostName = config.networking.hostName;

  userModule = {
    users.users.${runnerUser} = {
      isSystemUser = true;
      group = runnerUser;
      home = "/var/lib/github-runner";
      createHome = true;
      description = "GitHub Actions runner";
      extraGroups = optionals cfg.dockerSocket ["docker"];
    };
    users.groups.${runnerUser} = {};
  };

  # nix-fast-build defaults --eval-workers to nproc and always passes
  # --workers through to nix-eval-jobs. There is no env var for that
  # count, but it does honor NIX_FAST_BUILD_EVAL_JOBS as the binary
  # (PATH alone is not enough: nix-fast-build prefixes its own copy).
  # Clamp --workers here so CI YAML does not have to change.
  nixEvalJobsCapped = pkgs.writeShellApplication {
    name = "nix-eval-jobs";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      cap=${toString cfg.evalWorkersMax}
      fallback=${lib.getExe pkgs.nix-eval-jobs}

      self_dir=$(dirname "$(readlink -f -- "$0")")
      filtered=()
      IFS=':' read -ra path_parts <<< "$PATH"
      for p in "''${path_parts[@]}"; do
        if [[ "$p" != "$self_dir" && -n "$p" ]]; then
          filtered+=("$p")
        fi
      done
      old_ifs=$IFS
      IFS=:
      PATH="''${filtered[*]}"
      IFS=$old_ifs
      export PATH

      args=()
      while (( $# > 0 )); do
        case "$1" in
          --workers)
            if (( $# < 2 )); then
              args+=("$1")
              shift
              break
            fi
            n="$2"
            shift 2
            if [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n > cap )); then
              n="$cap"
            fi
            args+=(--workers "$n")
            ;;
          --workers=*)
            n="''${1#--workers=}"
            shift
            if [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n > cap )); then
              n="$cap"
            fi
            args+=(--workers "$n")
            ;;
          --)
            args+=("$@")
            break
            ;;
          *)
            args+=("$1")
            shift
            ;;
        esac
      done

      if command -v nix-eval-jobs >/dev/null 2>&1; then
        exec nix-eval-jobs "''${args[@]}"
      fi
      exec "$fallback" "''${args[@]}"
    '';
  };

  runnerSubmodule = types.submodule {
    options = {
      owner = mkOption {
        type = types.str;
        description = "GitHub owner (user or organization).";
        example = "tghanken";
      };
      repo = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Repository name. Null registers organization-level runners that serve
          every repository the org's runner group allows (organizations only;
          personal accounts cannot have account-level runners).
        '';
        example = "nixos-config";
      };
      extraLabels = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Extra labels for this runner (merged with module defaults).";
      };
      num = mkOption {
        type = types.ints.positive;
        default = 1;
        description = ''
          Number of parallel ephemeral runners to register for this repository.
          Each instance gets a unique name suffix (`-01`, `-02`, …).
        '';
      };
    };
  };

  mkOwnerContainer = owner: runners: let
    tokenFile = config.age.secrets.${secretNameForOwner owner}.path;
  in {
    autoStart = true;
    ephemeral = false;
    privateUsers = "no";

    bindMounts =
      {
        ${tokenFile} = {
          hostPath = tokenFile;
          isReadOnly = true;
        };
      }
      // optionalAttrs cfg.dockerSocket {
        "/var/run/docker.sock" = {
          hostPath = "/var/run/docker.sock";
          isReadOnly = false;
        };
      }
      // optionalAttrs cfg.shareNixStore {
        "/nix/store" = {
          hostPath = "/nix/store";
          isReadOnly = true;
        };
        # Read-only so the container cannot replace the host's daemon socket.
        "/nix/var/nix/daemon-socket" = {
          hostPath = "/nix/var/nix/daemon-socket";
          isReadOnly = true;
        };
      };

    config = {pkgs, ...}: {
      imports = [userModule];

      system.stateVersion = top.config.system.stateVersion;

      networking.hostName = containerNameForOwner owner;

      programs.nix-ld.enable = true;

      # Never run a container-local nix-daemon against the shared host socket —
      # that replaces the host socket and breaks Nix for everyone on the machine.
      # With nix.enable=false, NixOS does not write /etc/nix/nix.conf, so the
      # client CLI would lack experimental-features unless we set NIX_CONFIG.
      nix.enable = !cfg.shareNixStore;
      # The runner puts nix.package before extraPackages on PATH. Evaluation
      # happens in that client, even when the daemon is shared.
      nix.package = mkIf cfg.shareNixStore top.config.nix.package;
      environment.systemPackages = optionals cfg.shareNixStore [top.config.nix.package];
      environment.variables = optionalAttrs cfg.shareNixStore {
        NIX_REMOTE = "daemon";
        NIX_CONFIG = "experimental-features = nix-command flakes";
      };

      nix.settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        trusted-users = [runnerUser];
        keep-outputs = true;
        keep-derivations = true;
      };

      users.groups.docker = mkIf cfg.dockerSocket (
        mkIf (hostDockerGid != null) {
          gid = hostDockerGid;
        }
      );

      services.github-runners = listToAttrs (
        map ({
          runner,
          index,
        }: let
          labels =
            cfg.extraLabels
            ++ [hostName]
            ++ runner.extraLabels;
        in
          nameValuePair (runnerServiceName runner index) {
            enable = true;
            name = runnerGithubName runner index;
            url = runnerUrl runner;
            extraPackages = [nixEvalJobsCapped pkgs.nix-eval-jobs] ++ cfg.extraPackages;
            package = runnerPackage;
            user = runnerUser;
            group = runnerUser;
            inherit tokenFile;
            replace = true;
            ephemeral = true;
            extraLabels = labels;
            extraEnvironment =
              {
                NIX_FAST_BUILD_EVAL_JOBS = lib.getExe nixEvalJobsCapped;
              }
              // optionalAttrs cfg.shareNixStore {
                NIX_REMOTE = "daemon";
                # Jobs inherit this; required because shareNixStore disables
                # container nix.conf generation (nix.enable = false).
                NIX_CONFIG = "experimental-features = nix-command flakes";
              };
            serviceOverrides = {
              PrivateUsers = false;
              RestrictNamespaces = false;
              # nixpkgs ships Restart=on-success, which only covers the
              # ephemeral exit-after-job flow. A failed start (e.g. a
              # transient network error during registration in ExecStartPre)
              # would otherwise leave the runner dead until the next deploy.
              # serviceOverrides merges at the same priority as the module's
              # own definitions, so Restart needs mkForce.
              Restart = lib.mkForce "always";
              RestartSec = "1min";
              SupplementaryGroups = optionals cfg.dockerSocket ["docker"];
              BindPaths =
                (optionals cfg.dockerSocket ["/var/run/docker.sock"])
                ++ (optionals cfg.shareNixStore ["/nix/var/nix/daemon-socket"]);
              BindReadOnlyPaths = optionals cfg.shareNixStore ["/nix/store"];
            };
          })
        (expandRunners runners)
      );
    };
  };
in {
  options.services.github-runner-containers = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Run GitHub Actions self-hosted runners in per-owner NixOS containers.";
    };

    healthCheck = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Check runner health and restart unhealthy owner containers.";
      };
      intervalSec = mkOption {
        type = types.ints.positive;
        default = 600;
        description = "Seconds between host health checks, before jitter.";
      };
      windowSec = mkOption {
        type = types.ints.positive;
        default = 300;
        description = "Seconds of continuous activity required for stability and lookback for restarts.";
      };
      cooldownSec = mkOption {
        type = types.ints.positive;
        default = 3600;
        description = "Minimum seconds between automatic restart attempts per container.";
      };
    };

    runners = mkOption {
      type = types.listOf runnerSubmodule;
      default = [];
      description = ''
        Runners to register. Grouped by `owner` into one container each.
        Each entry may set `num` (default 1) for parallel ephemeral runners.
        Each owner needs encrypted/github_runner_<owner>.age
        (hyphens/dots become underscores). See github-runner.md.
      '';
      example = [
        {
          owner = "tghanken";
          repo = "nixos-config";
          num = 2;
        }
        {
          owner = "actionable-work";
          repo = null; # whole organization
        }
      ];
    };

    dockerSocket = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Bind-mount the host Docker socket into every runner container so
        workflows can use `container:` jobs. Off by default: any job could then
        control the host Docker daemon, which is effectively root on the host.
      '';
    };

    shareNixStore = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Bind-mount the host `/nix/store` (read-only) and nix-daemon socket
        (read-only) into each container, disable the in-container nix-daemon,
        and set `NIX_REMOTE=daemon` so builds reuse the host store and daemon.
      '';
    };

    extraLabels = mkOption {
      type = types.listOf types.str;
      default = ["nixos"];
      description = "Extra runner labels applied to every runner (plus hostname).";
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = with pkgs;
        [
          git
          which
          coreutils
          cachix
          # Many JavaScript actions (e.g. DeterminateSystems/update-flake-lock)
          # shell out to `node`, which is otherwise not on PATH in the
          # runner container.
          nodejs
        ]
        # Without the socket the Docker CLI has nothing to talk to.
        ++ optionals cfg.dockerSocket [docker];
      description = "Packages available to GitHub Actions jobs on the runner.";
    };

    evalWorkersMax = mkOption {
      type = types.ints.positive;
      default = 8;
      description = ''
        Cap for `nix-eval-jobs --workers`. nix-fast-build defaults
        `--eval-workers` to nproc and always forwards it; this wrapper
        clamps the value so CI workflows do not need `--eval-workers`.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    userModule

    (mkIf health.enable {
      systemd.timers = healthUnits (container: _: {
        description = "Periodically check ${container}";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "${toString health.intervalSec}s";
          OnUnitActiveSec = "${toString health.intervalSec}s";
          RandomizedDelaySec = "30s";
          AccuracySec = "1s";
        };
      });
      systemd.services = healthUnits (container: units: {
        description = "Check runner health in ${container}";
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "${container}-health";
          ExecStart = "${lib.getExe healthCheck} ${container} ${lib.concatStringsSep " " units}";
        };
      });
    })

    {
      assertions = [
        {
          assertion = cfg.runners != [];
          message = "services.github-runner-containers.runners must be non-empty when enable = true";
        }
        {
          assertion = !cfg.dockerSocket || config.virtualisation.docker.enable;
          message = "services.github-runner-containers.dockerSocket requires virtualisation.docker.enable";
        }
      ];

      # Host daemon performs substitutions when shareNixStore is on.
      # trusted-users implies allowed; do not set allowed-users (would risk
      # narrowing access if merged incorrectly).
      nix.settings.trusted-users = [runnerUser];

      age.secrets = listToAttrs (
        map (owner:
          nameValuePair (secretNameForOwner owner) {
            rekeyFile = "${encryptedPath}/${secretNameForOwner owner}.age";
            mode = "0440";
          })
        owners
      );

      containers = listToAttrs (
        mapAttrsToList (owner: runners:
          nameValuePair (containerNameForOwner owner) (mkOwnerContainer owner runners))
        runnersByOwner
      );
    }
  ]);
}
