# Home-manager module for the pi coding agent's configuration in ~/.pi/agent.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.pi;
  json = pkgs.formats.json {};
  agentDir = "${config.home.homeDirectory}/.pi/agent";

  # Merge declared keys into a JSON file pi also writes itself, leaving its other keys alone.
  # The file is written in place, so it keeps its mode; a new one is created with `mode`.
  mergeInto = name: mode: values: ''
    piFile=${lib.escapeShellArg "${agentDir}/${name}"}
    if [[ -v DRY_RUN ]]; then
      echo "Would merge pi defaults into $piFile"
    elif ! piMerged=$( (cat -- "$piFile" 2>/dev/null || echo '{}') \
        | ${lib.getExe pkgs.jq} --slurpfile defaults ${json.generate "pi-${name}" values} '(. // {}) * $defaults[0]'); then
      warnEcho "Could not merge pi defaults into $piFile; left unchanged"
    else
      mkdir -p -- "$(dirname -- "$piFile")"
      [[ -e "$piFile" ]] || install -m ${mode} /dev/null "$piFile"
      printf '%s\n' "$piMerged" > "$piFile"
    fi
  '';
in {
  options.programs.pi = {
    models = lib.mkOption {
      inherit (json) type;
      default = {};
      description = ''
        Contents of ~/.pi/agent/models.json: custom providers and overrides for built-in ones.
        Home-manager owns the file wherever this module is imported (an empty object when
        nothing is declared); pi only reads it. Keep secrets out: an apiKey can be "$NAME" or
        "!command" instead of a literal key.
      '';
    };

    settings = lib.mkOption {
      inherit (json) type;
      default = {};
      description = ''
        Keys merged into ~/.pi/agent/settings.json on every switch. Pi writes that file itself
        (changelog version, /settings changes, Ctrl+S defaults), so it is not owned by
        home-manager; a switch resets only the keys declared here.
      '';
    };

    credentials = lib.mkOption {
      inherit (json) type;
      default = {};
      example = {
        "llama.cpp" = {
          type = "api_key";
          env.LLAMA_BASE_URL = "http://127.0.0.1:8080";
        };
      };
      description = ''
        Provider entries merged into ~/.pi/agent/auth.json on every switch, as `/login` would
        store them. Pi keeps its own logins (OAuth tokens, keys) in that file, so it stays
        private (0600) and is never owned by home-manager. Declare no secrets here: the values
        land in the Nix store.
      '';
    };
  };

  config = lib.mkMerge [
    {
      home.file.".pi/agent/models.json" = {
        source = json.generate "pi-models.json" cfg.models;
        force = true; # replaces the file pi created before it was managed
      };
    }

    (lib.mkIf (cfg.settings != {}) {
      home.activation.piSettings = lib.hm.dag.entryAfter ["writeBoundary"] (mergeInto "settings.json" "644" cfg.settings);
    })

    (lib.mkIf (cfg.credentials != {}) {
      home.activation.piCredentials = lib.hm.dag.entryAfter ["writeBoundary"] (mergeInto "auth.json" "600" cfg.credentials);
    })
  ];
}
