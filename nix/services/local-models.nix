{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.localModels;
  modelFile = lib.types.submodule {
    options = {
      file = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9._+-]+[.]gguf";
        description = "GGUF filename in the Hugging Face repository.";
      };
      sha256 = lib.mkOption {
        type = lib.types.strMatching "[a-f0-9]{64}";
        description = "Hexadecimal SHA-256 of the GGUF file.";
      };
    };
  };
  modelPath = model: artifact: "${cfg.directory}/llama-cpp/${model.repository}/${model.revision}/${artifact.file}";
  fetch = model: artifact:
    lib.escapeShellArgs [
      "https://huggingface.co/${model.repository}/resolve/${model.revision}/${artifact.file}"
      artifact.sha256
      "${cfg.directory}/${model.repository}/${artifact.file}"
      (modelPath model artifact)
    ];
in {
  options.services.localModels = {
    directory = lib.mkOption {
      type = lib.types.path;
      default = "/data/models";
      description = "Mounted model dataset for downloaded weights and existing GGUF files.";
    };

    models = lib.mkOption {
      default = {};
      description = "Pinned GGUF models to serve. Each attribute name is its API model ID.";
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          repository = lib.mkOption {
            type = lib.types.strMatching "[A-Za-z0-9_-][A-Za-z0-9._-]*/[A-Za-z0-9_-][A-Za-z0-9._-]*";
            description = "Hugging Face repository containing the GGUF files.";
          };
          revision = lib.mkOption {
            type = lib.types.strMatching "[a-f0-9]{40}";
            description = "Hugging Face commit ID.";
          };
          weights = lib.mkOption {
            type = modelFile;
            description = "GGUF model weights.";
          };
          projector = lib.mkOption {
            type = lib.types.nullOr modelFile;
            default = null;
            description = "Optional GGUF projector for image input.";
          };
          preset = lib.mkOption {
            type = lib.types.attrsOf (lib.types.oneOf [lib.types.str lib.types.int lib.types.bool]);
            default = {};
            description = "llama-server options for the model's router preset.";
          };
        };
      });
    };
  };

  config = lib.mkIf (cfg.models != {}) {
    services.llama-cpp = {
      enable = true;
      modelsPreset = lib.mapAttrs (_: model:
        model.preset
        // {model = modelPath model model.weights;}
        // lib.optionalAttrs (model.projector != null) {mmproj = modelPath model model.projector;})
      cfg.models;
    };

    systemd.services.llama-cpp = {
      requires = ["llama-cpp-models.service"];
      after = ["llama-cpp-models.service"];
      environment.XDG_CACHE_HOME = "/var/cache/llama-cpp";
      serviceConfig.SupplementaryGroups = ["render"];
    };

    systemd.services.llama-cpp-models = {
      description = "Download and verify declared llama.cpp models";
      wants = ["network-online.target"];
      after = ["network-online.target"];
      unitConfig.RequiresMountsFor = [cfg.directory];
      path = [pkgs.coreutils pkgs.curl];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "30min";
        User = config.services.impermanence.user;
        UMask = "0022";
      };
      script = ''
        set -euo pipefail

        matches_checksum() {
          local filename=$1 checksum=$2
          [[ -f "$filename" ]] && printf '%s  %s\n' "$checksum" "$filename" | sha256sum --check --status
        }

        fetch_model() (
          local url=$1 checksum=$2 existing=$3 destination=$4
          if matches_checksum "$destination" "$checksum"; then
            return
          fi

          local directory scratch
          directory=$(dirname -- "$destination")
          mkdir -p -- "$directory"
          scratch=$(mktemp -d "$directory/.download.XXXXXXXX")
          trap 'rm -rf -- "$scratch"' EXIT

          if matches_checksum "$existing" "$checksum"; then
            ln -T -- "$existing" "$scratch/model.gguf" || cp --reflink=auto -- "$existing" "$scratch/model.gguf"
          else
            echo "Downloading $url"
            curl --fail --silent --show-error --location --retry 5 --retry-all-errors --connect-timeout 15 \
              --output "$scratch/model.gguf" "$url"
          fi

          if ! matches_checksum "$scratch/model.gguf" "$checksum"; then
            echo "Checksum mismatch for $url" >&2
            return 1
          fi
          mv -fT -- "$scratch/model.gguf" "$destination"
        )

        ${lib.concatMapStringsSep "\n" (model:
          lib.concatMapStringsSep "\n" (artifact: "fetch_model ${fetch model artifact}")
          ([model.weights] ++ lib.optional (model.projector != null) model.projector))
        (lib.attrValues cfg.models)}
      '';
    };
  };
}
