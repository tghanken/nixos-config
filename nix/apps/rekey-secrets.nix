{
  pkgs,
  lib,
  agenix-rekey-pkg ? null,
}: let
  keysLib = import ../lib/keys.nix {inherit lib;};
  agenixBin =
    if agenix-rekey-pkg != null
    then "${agenix-rekey-pkg}/bin/agenix"
    else "agenix";
in
  pkgs.writeShellApplication {
    name = "rekey-secrets";
    runtimeInputs =
      [
        pkgs.rage
        pkgs.age-plugin-yubikey
        pkgs.openssh
        pkgs.coreutils
        pkgs.findutils
      ]
      ++ lib.optional (agenix-rekey-pkg != null) agenix-rekey-pkg;

    text = ''
      set -euo pipefail

      ${keysLib.shellHelpers}

      # `rekey-secrets edit <file>` runs `agenix edit` with the master identity slot prepared,
      # so it works with a YubiKey or with AGE_MASTER_IDENTITY set to the backup key.
      prepare_backup_identity_slot
      trap clear_backup_identity_slot EXIT INT TERM
      if [ "''${1:-}" = "edit" ]; then
        shift
        ${agenixBin} edit "$@"
        exit $?
      fi

      CHECK_ONLY=false
      PASSTHROUGH_ARGS=()
      for arg in "$@"; do
        if [ "$arg" = "--check-only" ]; then
          CHECK_ONLY=true
        else
          PASSTHROUGH_ARGS+=("$arg")
        fi
      done

      echo "============================================================"
      echo "==> Verifying host keys before rekeying..."
      echo "============================================================"

      TMP_DIR="$(mktemp -d -t nixos-rekey-verify.XXXXXXXXXX)"
      trap 'rm -rf "$TMP_DIR"; clear_backup_identity_slot' EXIT INT TERM
      chmod 700 "$TMP_DIR"

      CHECK_FAILED=false
      VERIFIED_COUNT=0

      for host_dir in nix/hosts/*; do
        [ -d "$host_dir" ] || continue
        host="$(basename "$host_dir")"
        key_age="$host_dir/key.age"
        key_pub="$host_dir/key.pub"

        if [ ! -f "$key_age" ]; then
          echo "[ERROR] $host: Missing encrypted private key ($key_age)!" >&2
          echo "  Run 'nix run .#ingest-host-keys -- $host' to ingest or generate." >&2
          CHECK_FAILED=true
          continue
        fi

        if [ ! -f "$key_pub" ]; then
          echo "[ERROR] $host: Missing public key ($key_pub)!" >&2
          CHECK_FAILED=true
          continue
        fi

        decrypted_key="$TMP_DIR/''${host}_priv"
        if ! master_decrypt "$key_age" "$decrypted_key"; then
          echo "[ERROR] $host: Failed to decrypt $key_age using available master identities!" >&2
          master_identity_hint
          CHECK_FAILED=true
          continue
        fi

        chmod 600 "$decrypted_key"

        if ! keys_match "$decrypted_key" "$key_pub"; then
          derived="$(derive_pubkey "$decrypted_key")"
          expected="$(normalize_pubkey "$key_pub")"
          echo "[ERROR] $host: key.pub does NOT match decrypted key.age!" >&2
          echo "  Derived from key.age: $derived" >&2
          echo "  Committed in key.pub: $expected" >&2
          CHECK_FAILED=true
          rm -f "$decrypted_key"
          continue
        fi

        rm -f "$decrypted_key"
        VERIFIED_COUNT=$((VERIFIED_COUNT + 1))
        echo "[OK] $host: key.age matches key.pub"
      done

      if [ "$CHECK_FAILED" = true ]; then
        echo "============================================================" >&2
        echo "FATAL: Host key verification failed! Aborting rekeying." >&2
        echo "Secrets will NOT be rekeyed until all key.pub values correspond to key.age." >&2
        echo "============================================================" >&2
        exit 1
      fi

      echo "==> All $VERIFIED_COUNT host key pairs verified successfully."

      if [ "$CHECK_ONLY" = true ]; then
        echo "==> Verification check passed (--check-only)."
        exit 0
      fi

      echo "==> Running agenix rekey..."
      echo "============================================================"

      if [ "''${#PASSTHROUGH_ARGS[@]}" -gt 0 ]; then
        ${agenixBin} rekey "''${PASSTHROUGH_ARGS[@]}"
      else
        ${agenixBin} rekey
      fi
    '';
  }
