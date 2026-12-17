{lib, ...}: let
  /*
  Normalizes an OpenSSH public key string by returning only "<type> <base64>",
  stripping any trailing comments and extra whitespace.
  */
  normalizePubkey = keyStr: let
    parts = builtins.filter (s: s != "") (lib.strings.splitString " " (lib.strings.trim keyStr));
  in
    if builtins.length parts >= 2
    then "${builtins.elemAt parts 0} ${builtins.elemAt parts 1}"
    else lib.strings.trim keyStr;

  /*
  Reads an OpenSSH authorized_keys file and returns a list of trimmed, normalized key strings,
  ignoring empty lines and comment lines starting with #.
  */
  readKeyFile = path:
    if builtins.pathExists path
    then
      lib.pipe path [
        builtins.readFile
        (lib.strings.splitString "\n")
        (builtins.filter (line: line != "" && !(lib.hasPrefix "#" line)))
        (map normalizePubkey)
      ]
    else [];

  /*
  Reads the keys file for a given user from nix/users/<user>.keys.
  */
  readUserKeys = user: readKeyFile (../users + "/${user}.keys");

  /*
  Reads the master age recipients for a given user from nix/users/<user>.master-recipients.
  Every master-encrypted file (agenix sources, host key.age files) is encrypted to all of
  these. They are age recipients, not SSH keys, and are never used for SSH login.
  */
  readMasterRecipients = user: readKeyFile (../users + "/${user}.master-recipients");

  /*
  Non-secret plugin identity stubs for the master YubiKeys (nix/users/master-identities).
  */
  masterIdentityDir = ../users/master-identities;
  masterIdentityFiles = lib.pipe (builtins.readDir masterIdentityDir) [
    (lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".pub" name))
    builtins.attrNames
    (map (name: masterIdentityDir + "/${name}"))
  ];

  /*
  The offline backup master recipient (the only master recipient that is not a YubiKey).
  */
  backupMasterRecipient = lib.findFirst (r: !(lib.hasPrefix "age1yubikey1" r)) null (readMasterRecipients "tghanken");

  /*
  Fixed path agenix-rekey reads the backup identity from. rage aborts on a missing identity
  file, so the tooling always populates it: with $AGE_MASTER_IDENTITY when that is set
  (recovery), otherwise with a throwaway key that decrypts nothing.
  */
  backupIdentitySlot = "/home/tghanken/.cache/agenix-rekey/backup.identity";

  /*
  Writes a user's master recipients to a file usable with `rage -R`.
  */
  mkMasterRecipientsFile = pkgs: user:
    pkgs.writeText "master-recipients.txt" (
      lib.concatStringsSep "\n" (readMasterRecipients user) + "\n"
    );
in {
  inherit
    normalizePubkey
    readKeyFile
    readUserKeys
    readMasterRecipients
    masterIdentityDir
    masterIdentityFiles
    mkMasterRecipientsFile
    backupMasterRecipient
    backupIdentitySlot
    ;
}
