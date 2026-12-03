# Reminders to rotate secrets, from the repo-wide list in ./secrets/rotation.nix.
#
# Every host asserts that each secret it declares, and each file in secrets/secret_files, has an
# entry there. Hosts with secretRotation.warn (desktops) print every secret of the whole repo that
# is expired, due within warnDays, or "unknown" at the start of each interactive shell. The list
# is baked in at build time: after changing rotation.nix, rebuild to update the warnings.
{
  config,
  lib,
  ...
}: let
  cfg = config.secretRotation;
  rotation = import ./secrets/rotation.nix;

  secretFiles =
    map (lib.removeSuffix ".age") (builtins.filter (lib.hasSuffix ".age")
      (builtins.attrNames (builtins.readDir ./secrets/secret_files)));
  required = lib.unique (builtins.attrNames config.age.secrets ++ secretFiles);
  missing = builtins.filter (name: !(rotation ? ${name})) required;
  invalid = lib.filterAttrs (_: v: !(v == "never" || v == "unknown" || builtins.match "[0-9]{4}-[0-9]{2}-[0-9]{2}" v != null)) rotation;
  dated = lib.filterAttrs (_: v: v != "never") rotation;
in {
  options.secretRotation = {
    warn = lib.mkEnableOption "listing secrets due for rotation at the start of each interactive shell";
    warnDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 14;
      description = "Warn this many days before a secret expires.";
    };
  };

  config = {
    assertions = [
      {
        assertion = missing == [];
        message = "Secrets without a rotation entry in nix/core/secrets/rotation.nix: ${lib.concatStringsSep ", " missing}. Run `just set-secret-expiry <name>` for each.";
      }
      {
        assertion = invalid == {};
        message = "Invalid entries in nix/core/secrets/rotation.nix (use \"YYYY-MM-DD\", \"never\" or \"unknown\"): ${lib.concatStringsSep ", " (builtins.attrNames invalid)}.";
      }
    ];

    environment.interactiveShellInit = lib.mkIf (cfg.warn && dated != {}) ''
      __secret_rotation() {
        local today horizon entry name expires lines=""
        today=$(date +%F)
        horizon=$(date -d "+${toString cfg.warnDays} days" +%F)
        for entry in ${lib.escapeShellArgs (lib.mapAttrsToList (n: v: "${n} ${v}") dated)}; do
          name=''${entry% *} expires=''${entry#* }
          if [ "$expires" = unknown ]; then
            lines+="  $name: expiry not recorded (just set-secret-expiry $name)"$'\n'
          elif [[ $expires < $today || $expires = "$today" ]]; then
            lines+="  $name: expired $expires, rotate it now"$'\n'
          elif [[ $expires < $horizon || $expires = "$horizon" ]]; then
            lines+="  $name: expires $expires, rotate it"$'\n'
          fi
        done
        if [ -n "$lines" ]; then
          printf '\e[33mSecrets to rotate (just edit-secret <name> && just rekey-secrets):\e[0m\n%s' "$lines"
        fi
      }
      __secret_rotation
      unset -f __secret_rotation
    '';
  };
}
