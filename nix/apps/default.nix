{inputs, ...}: {
  perSystem = {
    pkgs,
    inputs',
    config,
    ...
  }: let
    inherit (pkgs) lib;
    keys = import ../lib/keys.nix {inherit lib;};
    cli = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.nxcli;
    agenix = config.agenix-rekey.package;
    keyTools = [pkgs.rage pkgs.age-plugin-yubikey pkgs.gawk];
    tools = {
      ingest-host-keys = keyTools ++ [pkgs.openssh];
      ingest-syncthing-ids = [pkgs.openssh pkgs.gnugrep];
      pregenerate-syncthing-keys = keyTools ++ [agenix pkgs.syncthing pkgs.git pkgs.gnugrep];
      reimage-host =
        keyTools
        ++ [
          agenix
          inputs'.nixos-anywhere.packages.default
          pkgs.bash
          pkgs.openssh
          pkgs.git
          pkgs.restic
          pkgs.jq
          pkgs.syncthing
        ];
      rekey-secrets = keyTools ++ [agenix pkgs.openssh pkgs.findutils];
      update-disk-layouts = [pkgs.nix];
    };
    packages = lib.mapAttrs (name: deps:
      pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = [pkgs.coreutils] ++ deps;
        runtimeEnv = {
          NXCLI_MASTER_RECIPIENTS = keys.mkMasterRecipientsFile pkgs "tghanken";
          NX_IDENTITIES = "${keys.masterIdentityDir}";
          NX_SLOT = keys.backupIdentitySlot;
        };
        text = ''
          exec ${cli}/bin/nxcli ${name} "$@"
        '';
      })
    tools;
  in {
    inherit packages;
    apps = lib.genAttrs (builtins.attrNames packages) (name: {
      type = "app";
      program = "${packages.${name}}/bin/${name}";
    });
  };
}
