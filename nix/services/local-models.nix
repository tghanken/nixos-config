# Local model serving with Gufo (https://github.com/gufo-org/gufo), for AMD Strix Halo hosts.
#
# Gufo serves one model per process. llama-swap (the nixpkgs module) puts them all behind one
# OpenAI-compatible address, starts each `gufo serve` on demand and routes requests by their
# `model` field. Groups decide what may be loaded together; see `groups` below. Gufo's model-sync
# module installs the files its extensions pin (revision, size and SHA-256) into `directory`.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.localModels;
  system = pkgs.stdenv.hostPlatform.system;
  user = config.services.gufo-model-sync.user;
  group = config.services.gufo-model-sync.group;
  home = config.users.users.${user}.home;

  groupType = lib.types.submodule {
    options = {
      swap = lib.mkOption {
        type = lib.types.bool;
        description = "Only one member loaded at a time: loading one unloads the others.";
      };
      exclusive = lib.mkOption {
        type = lib.types.bool;
        description = "Loading a member unloads the models of every other group that isn't persistent.";
      };
      persistent = lib.mkOption {
        type = lib.types.bool;
        description = "Other groups never unload this group's models.";
      };
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What the group is for.";
      };
    };
  };

  modelType = lib.types.submodule ({name, ...}: {
    options = {
      model = lib.mkOption {
        type = lib.types.str;
        example = "qwen4-35b-a3b-q4";
        description = "Gufo model ID (`gufo model list`), installed by model sync and served under the attribute name.";
      };
      modality = lib.mkOption {
        type = lib.types.enum ["llm" "embedding" "rerank" "decision"];
        default = "llm";
        description = "`gufo serve` subcommand.";
      };
      group = lib.mkOption {
        type = lib.types.str;
        description = "Entry of `services.localModels.groups` the model belongs to.";
      };
      preload = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Load when llama-swap starts rather than on the first request.";
      };
      ttl = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 0;
        description = "Seconds idle before llama-swap unloads the model; 0 keeps it loaded.";
      };
      concurrencyLimit = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = ''
          Requests llama-swap passes to the model at once; more get 429 at once. Null keeps
          llama-swap's default of 10. Set it above the model's sessions plus queue so Gufo queues.
        '';
      };
      listed = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether /v1/models lists it. Unlisted models still answer requests that name them.";
      };
      diskCacheBytes = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 17179869184;
        description = ''
          Size cap of a disk prompt cache (`--cache-disk`) in `cacheDirectory`/<name>, or null for
          none. It keeps conversation checkpoints that no longer fit in RAM, and across restarts
          and model swaps, at the cost of SSD writes.
        '';
      };
      options = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {};
        example = {
          sessions = 2;
          speculative = "mtp";
        };
        description = ''
          Further arguments for Gufo's `lib.mkGufoServe` (camelCase CLI options, such as
          `sessions`, `context` or `dflashModel`). It checks them against the package's
          extension metadata at evaluation time.
        '';
      };
      command = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        description = "The `gufo serve` command line llama-swap runs.";
        default = inputs.gufo.lib.mkGufoServe ({
            inherit system;
            gufo = cfg.package;
            inherit (config.services.localModels.models.${name}) modality model;
            host = "127.0.0.1";
            port = "\${PORT}"; # a llama-swap macro, passed through unquoted
            servedModelName = name;
          }
          // lib.optionalAttrs (config.services.localModels.models.${name}.diskCacheBytes != null) {
            cacheDisk = "${cfg.cacheDirectory}/${name}";
            cacheDiskBytes = config.services.localModels.models.${name}.diskCacheBytes;
          }
          // config.services.localModels.models.${name}.options);
      };
    };
  });

  members = groupName: lib.attrNames (lib.filterAttrs (_: m: m.group == groupName) cfg.models);
in {
  imports = [inputs.gufo.nixosModules.model-sync];

  options.services.localModels = {
    package = lib.mkOption {
      type = lib.types.package;
      default = inputs.gufo.packages.${system}.release;
      description = "Gufo package: the release build with the official extensions.";
    };

    directory = lib.mkOption {
      type = lib.types.str;
      default = "/data/models/gufo";
      description = "Gufo model store (GUFO_MODELS_DIR), on the unsnapshotted models dataset.";
    };

    cacheDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/data/models/gufo-cache";
      description = ''
        Parent of the per-model disk prompt caches (see `models.<name>.diskCacheBytes`). Kept out
        of `directory` so model sync never sees it; same unsnapshotted dataset.
      '';
    };

    bridges = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Bridge interfaces mapped to their IPv4 proxy addresses.";
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "llama-swap's bind address. Neither it nor Gufo authenticates, so keep it on loopback.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "llama-swap's port: the one address for every model.";
    };

    groups = lib.mkOption {
      type = lib.types.attrsOf groupType;
      description = ''
        llama-swap groups. The defaults cover the usual split on a single-GPU machine:

        - `resident`: small helpers (embeddings, reranking) that stay loaded beside anything.
        - `chat`: large generation models that take turns. Loading one unloads the other chat
          models and every non-persistent group, so a second model that needs most of the
          machine can join and swap with the first on demand.
      '';
      default = {
        resident = {
          swap = false;
          exclusive = false;
          persistent = true;
          description = "Small models that stay loaded beside any other.";
        };
        chat = {
          swap = true;
          exclusive = true;
          persistent = false;
          description = "Large generation models: one at a time.";
        };
      };
    };

    models = lib.mkOption {
      type = lib.types.attrsOf modelType;
      default = {};
      description = "Models by API ID (the `model` field clients send).";
    };

    codingModel = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "qwen4-35b-a3b";
      description = "Entry of `models` that Zed and pi use by default.";
    };

    endpoint = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://${cfg.listenAddress}:${toString cfg.port}";
      description = "Base URL of llama-swap, without /v1.";
    };
  };

  config = lib.mkIf (cfg.models != {}) {
    assertions =
      [
        {
          assertion = cfg.codingModel == null || (cfg.models ? ${cfg.codingModel} && cfg.models.${cfg.codingModel}.modality == "llm");
          message = "services.localModels.codingModel is \"${toString cfg.codingModel}\", which is not an llm entry of services.localModels.models.";
        }
      ]
      ++ lib.mapAttrsToList (name: m: {
        assertion = cfg.groups ? ${m.group};
        message = "services.localModels.models.${name}.group is \"${m.group}\", which is not in services.localModels.groups.";
      })
      cfg.models
      ++ lib.mapAttrsToList (name: g: {
        assertion = !g.swap || lib.length (lib.filter (m: cfg.models.${m}.preload) (members name)) <= 1;
        message = "services.localModels.groups.${name} swaps its members, so at most one of them can be preloaded.";
      })
      cfg.groups;

    services.gufo-model-sync = {
      enable = true;
      inherit (cfg) package directory;
      models = lib.unique (lib.mapAttrsToList (_: m: m.model) cfg.models);
    };

    # Bind to the device too, even when another interface is trusted by the firewall.
    networking.firewall.interfaces = lib.mapAttrs (_: _: {allowedTCPPorts = [cfg.port];}) cfg.bridges;
    systemd.sockets = lib.mapAttrs' (interface: address:
      lib.nameValuePair "local-models-${interface}" {
        # The bridge appears after sockets.target during network setup.
        wantedBy = ["multi-user.target"];
        unitConfig.DefaultDependencies = false;
        before = ["shutdown.target"];
        conflicts = ["shutdown.target"];
        socketConfig = {
          ListenStream = "${address}:${toString cfg.port}";
          BindToDevice = interface;
          FreeBind = true;
        };
      })
    cfg.bridges;
    services.llama-swap = {
      enable = true;
      inherit (cfg) listenAddress port;
      settings = {
        # Seconds to wait for a model to report /ready; large models load from disk slowly.
        healthCheckTimeout = 600;
        startPort = 18100;
        models = lib.mapAttrs (_: m:
          {
            cmd = m.command;
            checkEndpoint = "/ready"; # Gufo answers 503 here until the model has loaded
            inherit (m) ttl;
            unlisted = !m.listed;
          }
          // lib.optionalAttrs (m.concurrencyLimit != null) {
            inherit (m) concurrencyLimit;
          })
        cfg.models;
        groups = lib.mapAttrs (name: g: {
          inherit (g) swap exclusive persistent;
          members = members name;
        }) (lib.filterAttrs (name: _: members name != []) cfg.groups);
        hooks.on_startup.preload = lib.attrNames (lib.filterAttrs (_: m: m.preload) cfg.models);
      };
    };

    # Model sync writes files 0640 gufo:gufo; let the primary user read them.
    users.users.${config.services.impermanence.user}.extraGroups = [group];

    # The store sits on the models dataset, which belongs to the primary user. Create it for gufo,
    # and hand it anything written there by hand (a manual `gufo model install`).
    systemd.tmpfiles.rules = [
      "d ${cfg.directory} 0750 ${user} ${group} -"
      "Z ${cfg.directory} - ${user} ${group} -"
      "d ${cfg.cacheDirectory} 0750 ${user} ${group} -"
    ];

    systemd.services =
      lib.mapAttrs' (interface: _:
        lib.nameValuePair "local-models-${interface}" {
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${cfg.listenAddress}:${toString cfg.port}";
          };
        })
      cfg.bridges
      // {
        gufo-model-sync.unitConfig.RequiresMountsFor = [cfg.directory];

        llama-swap = {
          # Install missing or newly pinned files first. Gufo's sync unit otherwise runs only from its
          # timer; starting llama-swap (at boot, or after a package change) pulls it in.
          wants = ["gufo-model-sync.service"];
          after = ["gufo-model-sync.service"];
          unitConfig.RequiresMountsFor = [cfg.directory];
          # Inherited by every `gufo serve` llama-swap starts.
          environment = {
            GUFO_MODELS_DIR = cfg.directory;
            HOME = home;
          };
          serviceConfig = {
            # Run as gufo, which owns the model store, instead of the module's dynamic user.
            DynamicUser = lib.mkForce false;
            User = user;
            Group = group;
            SupplementaryGroups = ["render" "video"];
            StateDirectory = "gufo";
            StateDirectoryMode = "0750";
            # Gufo's install guide: unlimited locked memory, or GPU work can stall for seconds while
            # the kernel compacts memory.
            LimitMEMLOCK = "infinity";
            # The module mounts the file system read-only (ProtectSystem=strict); the disk caches write.
            ReadWritePaths = [cfg.cacheDirectory];
            # Gufo exits on a stalled GPU (--stall-timeout-ms); llama-swap starts it again on the next
            # request. Give model loads and unloads time to finish on stop.
            TimeoutStopSec = 60;
          };
        };
      };

    # The gufo CLI (diagnose, model management) for the primary user, pointed at the same store
    # as the server.
    home-manager.users.${config.services.impermanence.user} = {
      home.packages = [cfg.package];
      home.sessionVariables.GUFO_MODELS_DIR = cfg.directory;
      programs.zed-editor.userSettings = lib.mkIf (cfg.codingModel != null) (let
        m = cfg.models.${cfg.codingModel};
      in {
        # Zed's llama.cpp provider, with discovery off: discovery needs llama.cpp's router API.
        language_models."llama.cpp" = {
          api_url = cfg.endpoint;
          auto_discover = false;
          available_models = [
            {
              name = cfg.codingModel;
              display_name = "${cfg.codingModel} (gufo)";
              max_tokens = m.options.context or 262144;
              supports_tools = true;
              supports_images = true;
              supports_thinking = true;
            }
          ];
        };
        agent.default_model = {
          provider = "llama.cpp";
          model = cfg.codingModel;
          enable_thinking = true;
        };
      });
    };
  };
}
