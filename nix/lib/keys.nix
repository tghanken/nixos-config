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

  /*
  Reusable POSIX/Bash shell helper functions for key normalization and verification.
  Used consistently across ingest-host-keys, reimage-host, and deployment tools.
  */
  shellHelpers = ''
    # Decrypts a master-encrypted file with whichever master identity is available:
    #   1. $AGE_MASTER_IDENTITY: a plain age identity file (the offline backup key)
    #   2. any connected master YubiKey (needs pcscd and age-plugin-yubikey)
    # Usage: master_decrypt <encrypted-file> <output-file>
    master_decrypt() {
      local in="$1" out="$2" stub recipient connected
      if [ -n "''${AGE_MASTER_IDENTITY:-}" ] && [ -f "$AGE_MASTER_IDENTITY" ]; then
        if rage -d -i "$AGE_MASTER_IDENTITY" -o "$out" "$in" 2>/dev/null; then
          return 0
        fi
      fi
      if command -v age-plugin-yubikey >/dev/null 2>&1; then
        connected="$(age-plugin-yubikey --list 2>/dev/null | grep -Eo 'age1yubikey1[0-9a-z]+' || true)"
        for stub in ${lib.concatMapStringsSep " " (f: ''"${f}"'') masterIdentityFiles}; do
          recipient="$(grep -Eo 'age1yubikey1[0-9a-z]+' "$stub" | head -n1)"
          if [ -n "$recipient" ] && printf '%s\n' "$connected" | grep -qx "$recipient"; then
            if rage -d -i "$stub" -o "$out" "$in"; then
              return 0
            fi
          fi
        done
      fi
      return 1
    }

    # Populates the agenix-rekey backup identity slot (see backupIdentitySlot in nix/lib/keys.nix).
    # With $AGE_MASTER_IDENTITY set, copies the real backup key in; call clear_backup_identity_slot
    # afterwards. Otherwise ensures a throwaway key is there so rage does not abort.
    prepare_backup_identity_slot() {
      local slot="${backupIdentitySlot}"
      mkdir -p "$(dirname "$slot")"
      chmod 700 "$(dirname "$slot")"
      if [ -n "''${AGE_MASTER_IDENTITY:-}" ]; then
        install -m 600 "$AGE_MASTER_IDENTITY" "$slot"
      elif [ ! -f "$slot" ] || ! grep -q '^# throwaway' "$slot"; then
        { echo "# throwaway placeholder: decrypts nothing (see nix/lib/keys.nix)"; rage-keygen 2>/dev/null; } > "$slot.tmp"
        chmod 600 "$slot.tmp"
        mv "$slot.tmp" "$slot"
      fi
    }

    clear_backup_identity_slot() {
      local slot="${backupIdentitySlot}"
      if [ -f "$slot" ] && ! grep -q '^# throwaway' "$slot"; then
        rm -f "$slot"
        AGE_MASTER_IDENTITY="" prepare_backup_identity_slot
      fi
    }

    master_identity_hint() {
      echo "No master identity could decrypt the file. Plug in a master YubiKey" >&2
      echo "(with pcscd running), or export AGE_MASTER_IDENTITY=/path/to/backup-key.txt" >&2
      echo "holding the offline backup key from Bitwarden." >&2
      echo "See docs/runbooks/recover-with-backup-key.md." >&2
    }

    normalize_pubkey() {
      if [ $# -gt 0 ] && [ "$1" != "-" ]; then
        awk '{print $1, $2}' "$1"
      else
        awk '{print $1, $2}'
      fi
    }

    derive_pubkey() {
      ssh-keygen -y -f "$1" 2>/dev/null | normalize_pubkey
    }

    keys_match() {
      local priv_file="$1"
      local pub_file="$2"
      local derived expected
      derived=$(derive_pubkey "$priv_file")
      expected=$(normalize_pubkey "$pub_file")
      [ -n "$derived" ] && [ -n "$expected" ] && [ "$derived" = "$expected" ]
    }
  '';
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
    shellHelpers
    ;
}
