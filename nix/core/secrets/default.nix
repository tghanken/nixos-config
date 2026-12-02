{
  inputs,
  pkgs,
  self,
  config,
  lib,
  ...
}: let
  keysLib = import ../../lib/keys.nix {inherit lib;};
in {
  imports = [
    inputs.agenix.nixosModules.default
    inputs.agenix-rekey.nixosModules.default
  ];

  config.age = {
    identityPaths = ["/etc/ssh/ssh_host_ed25519_key"];

    rekey = {
      storageMode = "local";
      localStorageDir = self + "/nix/core/secrets/rekeyed/${config.networking.hostName}";
      # Master identities (recipients listed in nix/users/tghanken.master-recipients):
      #  - the offline backup key, read from a fixed slot that the tooling fills from
      #    $AGE_MASTER_IDENTITY during recovery (otherwise it holds a throwaway key).
      #    Its pubkey is pinned so secrets are always encrypted to the real backup key.
      #  - the master YubiKeys. Each stub carries its "Recipient:" comment, so agenix-rekey
      #    encrypts to every key and decrypts with whichever is plugged in.
      # See docs/runbooks/recover-with-backup-key.md.
      masterIdentities =
        [
          {
            identity = keysLib.backupIdentitySlot;
            pubkey = keysLib.backupMasterRecipient;
          }
        ]
        ++ keysLib.masterIdentityFiles;
      agePlugins = [pkgs.age-plugin-yubikey];
    };
  };
}
