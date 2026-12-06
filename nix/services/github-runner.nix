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

  niks3Substituter = "https://niks3.actionable-internal.work";
  niks3PublicKey = "actionable-niks3:A3EpGS6+W9zj0r6tY3KPoODoBRELq70j+dkbhhgi7aQ=";
  niks3UploadSecret = "niks3_upload_token";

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
      environment.systemPackages = optionals cfg.shareNixStore [pkgs.nix];
      environment.variables = optionalAttrs cfg.shareNixStore {
        NIX_REMOTE = "daemon";
        NIX_CONFIG = "experimental-features = nix-command flakes";
      };

      nix.settings = mkMerge [
        {
          experimental-features = [
            "nix-command"
            "flakes"
          ];
          trusted-users = [runnerUser];
          keep-outputs = true;
          keep-derivations = true;
        }
        (mkIf cfg.niks3.enable {
          substituters = [cfg.niks3.substituter];
          trusted-public-keys = [cfg.niks3.publicKey];
        })
      ];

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
  imports = [inputs.niks3.nixosModules.niks3-auto-upload];

  options.services.github-runner-containers = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Run GitHub Actions self-hosted runners in per-owner NixOS containers.";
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

    niks3 = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Add the actionable niks3 binary cache as a pull-only substituter.";
      };
      substituter = mkOption {
        type = types.str;
        default = niks3Substituter;
        description = "niks3 substituter URL.";
      };
      publicKey = mkOption {
        type = types.str;
        default = niks3PublicKey;
        description = "niks3 trusted public key.";
      };
      uploader = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Upload builds to niks3 via the niks3-hook auto-upload daemon
            (post-build-hook on the host nix-daemon). This uploads EVERY build on the
            host, not just runner jobs, unfiltered, so only enable it when everything
            built there may be public: the niks3 cache is readable without auth. Requires
            encrypted/niks3_upload_token.age and shareNixStore (see github-runner.md).
          '';
        };
        server = mkOption {
          type = types.str;
          default = niks3Substituter;
          description = "niks3 server URL for the auto-upload daemon.";
        };
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    userModule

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
        {
          assertion = !cfg.niks3.uploader.enable || cfg.shareNixStore;
          message = "services.github-runner-containers.niks3.uploader requires shareNixStore (host nix-daemon post-build-hook)";
        }
      ];

      # Host daemon performs substitutions when shareNixStore is on.
      # trusted-users implies allowed; do not set allowed-users (would risk
      # narrowing access if merged incorrectly).
      nix.settings = mkMerge [
        {
          trusted-users = [runnerUser];
        }
        (mkIf cfg.niks3.enable {
          substituters = [cfg.niks3.substituter];
          trusted-public-keys = [cfg.niks3.publicKey];
        })
      ];

      services.niks3-auto-upload = mkIf cfg.niks3.uploader.enable {
        enable = true;
        serverUrl = cfg.niks3.uploader.server;
        authTokenFile = config.age.secrets.${niks3UploadSecret}.path;
      };

      age.secrets =
        listToAttrs (
          map (owner:
            nameValuePair (secretNameForOwner owner) {
              rekeyFile = "${encryptedPath}/${secretNameForOwner owner}.age";
              mode = "0440";
            })
          owners
        )
        // optionalAttrs cfg.niks3.uploader.enable {
          ${niks3UploadSecret} = {
            rekeyFile = "${encryptedPath}/${niks3UploadSecret}.age";
            mode = "0440";
          };
        };

      containers = listToAttrs (
        mapAttrsToList (owner: runners:
          nameValuePair (containerNameForOwner owner) (mkOwnerContainer owner runners))
        runnersByOwner
      );
    }
  ]);
}
