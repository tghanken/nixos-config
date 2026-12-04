{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.hindsight;
  backup = config.features.backup;
  inherit (config.services.impermanence) hostPersistPath;
  stateDir = "${hostPersistPath}/var/lib/hindsight";
  useModel = cfg.llm != null || cfg.lmStudioModel != null;
  useHostNetwork = useModel || cfg.reranker.enable;
  controlPlane = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.hindsight-control-plane;
  docker = lib.getExe config.virtualisation.docker.package;
  exportMemory = pkgs.writeShellScript "hindsight-restic-export" ''
    set -e
    ${lib.getExe pkgs.curl} --fail --silent --show-error --output /dev/null \
      --max-time 5 --retry 15 --retry-connrefused --retry-delay 2 http://127.0.0.1:8888/health
    exec ${docker} exec hindsight sh -ec '
      umask 077
      scratch=$(mktemp -d)
      trap "rm -rf -- \"$scratch\"" EXIT
      hindsight-admin backup "$scratch/hindsight.zip" >&2
      test -s "$scratch/hindsight.zip"
      cat "$scratch/hindsight.zip"
    '
  '';
in {
  options.services.hindsight = {
    enable = lib.mkEnableOption "the local Hindsight memory server";
    controlPlane.enable = lib.mkEnableOption "the local Hindsight Control Plane web UI";

    llm = lib.mkOption {
      default = null;
      description = "Optional local OpenAI-compatible endpoint for extraction and reflection.";
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          baseUrl = lib.mkOption {
            type = lib.types.str;
            description = "OpenAI-compatible API base URL ending in /v1.";
          };
          model = lib.mkOption {
            type = lib.types.str;
            description = "Model ID exposed by the local endpoint.";
          };
        };
      });
    };

    lmStudioModel = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional model ID served by LM Studio on localhost:1234 for extraction and reflection.";
    };

    reranker = {
      enable = lib.mkEnableOption "a Cohere-compatible reranker with Hindsight's local model as fallback";
      url = lib.mkOption {
        type = lib.types.str;
        description = "Full URL of the local rerank endpoint.";
      };
      model = lib.mkOption {
        type = lib.types.str;
        description = "Reranker model ID exposed by the endpoint.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.virtualisation.docker.enable && config.virtualisation.oci-containers.backend == "docker";
        message = "services.hindsight requires Docker and the Docker OCI container backend.";
      }
      {
        assertion = config.fileSystems ? ${hostPersistPath};
        message = "services.hindsight requires the persistent host dataset.";
      }
      {
        assertion = backup.enable && backup.backend == "r2";
        message = "services.hindsight requires the existing Restic R2 backups to be enabled.";
      }
    ];

    # The pinned image runs as UID/GID 1000 and keeps its embedded database here.
    systemd.tmpfiles.rules = ["d ${stateDir} 0700 1000 1000 -"];

    virtualisation.oci-containers = {
      backend = lib.mkDefault "docker";
      containers.hindsight = {
        image = "images.hindsight.ai/hindsight-api:1.3.1@sha256:2554420f9daf62d49deaddcd43ccc5a1cfd23f2a694a5ee3c113e31f0fce4794";
        ports = lib.optional (!useHostNetwork) "127.0.0.1:8888:8888";
        volumes = ["${stateDir}:/home/hindsight/.pg0"];
        environment =
          {
            HINDSIGHT_API_DATABASE_URL = "pg0";
            HINDSIGHT_API_HOST =
              if useHostNetwork
              then "127.0.0.1"
              else "0.0.0.0";
            HINDSIGHT_API_LLM_PROVIDER =
              if cfg.llm != null
              then "openai"
              else if cfg.lmStudioModel != null
              then "lmstudio"
              else "none";
          }
          // lib.optionalAttrs (cfg.llm != null) {
            HINDSIGHT_API_LLM_BASE_URL = cfg.llm.baseUrl;
            HINDSIGHT_API_LLM_MODEL = cfg.llm.model;
            HINDSIGHT_API_LLM_API_KEY = "local";
            HINDSIGHT_API_RETAIN_MAX_COMPLETION_TOKENS = "8192";
            HINDSIGHT_API_REFLECT_MAX_COMPLETION_TOKENS = "4096";
          }
          // lib.optionalAttrs (cfg.llm == null && cfg.lmStudioModel != null) {
            HINDSIGHT_API_LLM_BASE_URL = "http://127.0.0.1:1234/v1";
            HINDSIGHT_API_LLM_MODEL = cfg.lmStudioModel;
          }
          // lib.optionalAttrs cfg.reranker.enable {
            HINDSIGHT_API_RERANKER_PROVIDER = "cohere";
            HINDSIGHT_API_RERANKER_COHERE_BASE_URL = cfg.reranker.url;
            HINDSIGHT_API_RERANKER_COHERE_MODEL = cfg.reranker.model;
            HINDSIGHT_API_RERANKER_COHERE_API_KEY = "local";
            HINDSIGHT_API_RERANKER_COHERE_MAX_CONCURRENT = "1";
            HINDSIGHT_API_RERANKER_MAX_TOKENS_PER_CANDIDATE = "1024";
            HINDSIGHT_API_RERANKER_MAX_RETRIES = "0";
            HINDSIGHT_API_RERANKER_1_PROVIDER = "local";
          };
        extraOptions = ["--shm-size=1g" "--stop-timeout=75"] ++ lib.optional useHostNetwork "--network=host";
      };
    };
    systemd.services.docker-hindsight.unitConfig.RequiresMountsFor = [stateDir];

    systemd.services.hindsight-control-plane = lib.mkIf cfg.controlPlane.enable {
      description = "Hindsight Control Plane";
      wantedBy = ["multi-user.target"];
      wants = ["docker-hindsight.service"];
      after = ["docker-hindsight.service"];
      serviceConfig = {
        DynamicUser = true;
        ExecStart = "${lib.getExe controlPlane} --hostname 127.0.0.1 --port 9999 --api-url http://127.0.0.1:8888";
        Restart = "on-failure";
        RestartSec = "3s";
      };
    };

    # Back up a consistent database export in its own job so an export failure
    # doesn't block the host snapshot. Never copy the live database files.
    services.restic.backups = {
      host-state.exclude = [stateDir];
      hindsight = {
        inherit (backup) repository passwordFile environmentFile timerConfig;
        command = ["${exportMemory}"];
        extraBackupArgs = ["--tag" "hindsight" "--stdin-filename" "hindsight.zip" "--retry-lock 2h"];
        initialize = true;
      };
    };
    systemd.services.restic-backups-hindsight = {
      requires = ["docker-hindsight.service"];
      after = ["docker-hindsight.service"];
    };
  };
}
