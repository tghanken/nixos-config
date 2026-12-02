{
  pkgs,
  lib,
  nixos-anywhere,
  agenix-rekey-pkg ? null,
}: let
  keysLib = import ../lib/keys.nix {inherit lib;};
  masterRecipientsFile = keysLib.mkMasterRecipientsFile pkgs "tghanken";
in
  pkgs.writeShellApplication {
    name = "reimage-host";
    runtimeInputs =
      [
        pkgs.rage
        pkgs.age-plugin-yubikey
        pkgs.openssh
        pkgs.coreutils
        pkgs.git
        pkgs.restic
        pkgs.jq
        pkgs.syncthing
        nixos-anywhere
      ]
      ++ lib.optional (agenix-rekey-pkg != null) agenix-rekey-pkg;

    text = ''
      set -euo pipefail

      ${keysLib.shellHelpers}

      usage() {
        cat <<'EOF'
      Usage: reimage-host <host> [target] [options] [-- <extra nixos-anywhere args...>]

      Idempotently re-images a host while preserving its SSH host identity and
      agenix-rekey decryption capability across full disk wipes. Automatically
      detects and restores the latest Restic backup into /persist/host and
      /persist/user if available.

      Arguments:
        host              Name of the host in self.nixosConfigurations (e.g. arges, hercules)
        target            Target SSH connection string (default: root@<host>)

      Options:
        --new-key         Generate a new host keypair even if key.pub exists in repo
        --no-kexec        Skip kexec phase (use if target is already booted in an installer)
                          (equivalent to --phases disko,install,reboot)
        --kexec           Enable kexec phase (default: kexec,disko,install,reboot)
        --phases <p>      Explicit nixos-anywhere phases (default: kexec,disko,install,reboot)
        --no-restore      Do not attempt to restore Restic backups
        --ssh-timeout <t> Set SSH connect and command timeout in seconds (default: 10)
        --dry-run         Print commands and inspect staged keys without executing
        --debug           Enable bash xtrace and pass --debug to nixos-anywhere
        -h, --help        Show this help message
      EOF
      }

      if [ $# -eq 0 ]; then
        usage
        exit 1
      fi

      HOST=""
      TARGET=""
      PHASES="kexec,disko,install,reboot"
      NO_RESTORE=false
      DRY_RUN=false
      DEBUG=false
      NEW_KEY=false
      SSH_TIMEOUT="10"
      EXTRA_ARGS=()

      while [ $# -gt 0 ]; do
        case "$1" in
          -h|--help)
            usage
            exit 0
            ;;
          --new-key)
            NEW_KEY=true
            shift
            ;;
          --no-kexec)
            PHASES="disko,install,reboot"
            shift
            ;;
          --kexec)
            PHASES="kexec,disko,install,reboot"
            shift
            ;;
          --phases)
            PHASES="$2"
            shift 2
            ;;
          --no-restore)
            NO_RESTORE=true
            shift
            ;;
          --dry-run)
            DRY_RUN=true
            shift
            ;;
          --debug)
            DEBUG=true
            shift
            ;;
          --ssh-timeout)
            SSH_TIMEOUT="$2"
            shift 2
            ;;
          --)
            shift
            EXTRA_ARGS=("$@")
            break
            ;;
          -*)
            echo "ERROR: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
          *)
            if [ -z "$HOST" ]; then
              HOST="$1"
            elif [ -z "$TARGET" ]; then
              TARGET="$1"
            else
              EXTRA_ARGS+=("$1")
            fi
            shift
            ;;
        esac
      done

      if [ -z "$HOST" ]; then
        echo "ERROR: Missing required argument <host>." >&2
        exit 1
      fi

      if [ -z "$TARGET" ]; then
        TARGET="root@$HOST"
      fi

      TARGET_HOST="''${TARGET#*@}"
      TARGET_HOST="''${TARGET_HOST%%:*}"

      # Disallow re-imaging directly over Tailscale
      TARGET_IP=$(getent ahostsv4 "$TARGET_HOST" 2>/dev/null | awk '{print $1; exit}' || echo "")
      if [[ "$TARGET_IP" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] || [[ "$TARGET_HOST" =~ \.ts\.net$ ]]; then
        echo "ERROR: Target '$TARGET' resolves to Tailscale address ($TARGET_IP)." >&2
        echo "Re-imaging cannot be performed over Tailscale:" >&2
        echo "  1. Tailscale SSH automatically accepts auth without credentials, causing" >&2
        echo "     'upload install ssh keys' (ssh-copy-id) in nixos-anywhere to hang indefinitely." >&2
        echo "  2. The target loses Tailscale connectivity as soon as disko formats disks or kexec runs." >&2
        echo "" >&2
        echo "Please specify the physical LAN IP of the target:" >&2
        echo "  just reimage $HOST root@<LAN-IP>" >&2
        exit 1
      fi

      # Standard SSH timeout options passed to nixos-anywhere
      SSH_TIMEOUT_ARGS=(
        --ssh-option "ConnectTimeout=$SSH_TIMEOUT"
        --ssh-option "ServerAliveInterval=10"
        --ssh-option "ServerAliveCountMax=3"
      )

      # Pre-flight reachability check
      if [ "$DRY_RUN" = false ]; then
        echo "==> Pre-flight check: Verifying SSH reachability to $TARGET (timeout: ''${SSH_TIMEOUT}s)..."
        if ! timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -o StrictHostKeyChecking=accept-new "$TARGET" "exit 0" 2>/dev/null; then
          echo "WARNING: Pre-flight SSH check to $TARGET failed or timed out." >&2
          echo "If the target is offline or requires password/kexec, verify connectivity before continuing." >&2
        else
          echo "==> Pre-flight check: Connection to $TARGET verified."
        fi
      fi

      if [ "$DEBUG" = true ]; then
        set -x
      fi

      HOST_DIR="nix/hosts/$HOST"
      if [ ! -d "$HOST_DIR" ]; then
        echo "ERROR: Host directory '$HOST_DIR' not found!" >&2
        echo "Valid hosts in repo:" >&2
        for d in nix/hosts/*/; do
          basename "$d" >&2
        done
        exit 1
      fi

      KEY_AGE="$HOST_DIR/key.age"
      KEY_PUB="$HOST_DIR/key.pub"

      # Native tmpdir tooling with secure permissions
      STAGING_DIR="$(mktemp -d -t nixos-reimage.XXXXXXXXXX)"
      trap 'rm -rf "$STAGING_DIR"' EXIT INT TERM
      chmod 700 "$STAGING_DIR"

      PRIV_KEY="$STAGING_DIR/id_ed25519"
      PUB_KEY="$STAGING_DIR/id_ed25519.pub"

      # ------------------------------------------------------------
      # Phase 1: Identity Resolution & Key Decryption
      # ------------------------------------------------------------
      if [ -f "$KEY_AGE" ] && [ "$NEW_KEY" = false ]; then
        echo "==> Decrypting existing host private key from $KEY_AGE..."

        if ! master_decrypt "$KEY_AGE" "$PRIV_KEY"; then
          echo "FATAL ERROR: Failed to decrypt '$KEY_AGE' with any master identity!" >&2
          master_identity_hint
          echo "Refusing to overwrite existing host identity without the matching decryption key." >&2
          exit 1
        fi

        chmod 600 "$PRIV_KEY"

        # Verify decrypted private key against key.pub if present
        if [ -f "$KEY_PUB" ]; then
          if ! keys_match "$PRIV_KEY" "$KEY_PUB"; then
            echo "FATAL ERROR: Decrypted key does not match public key in '$KEY_PUB'!" >&2
            echo "  Decrypted: $(derive_pubkey "$PRIV_KEY")" >&2
            echo "  Expected:  $(normalize_pubkey "$KEY_PUB")" >&2
            exit 1
          fi
          echo "==> Verified: Private key matches committed $KEY_PUB"
          cp "$KEY_PUB" "$PUB_KEY"
          chmod 644 "$PUB_KEY"
        else
          ssh-keygen -y -f "$PRIV_KEY" > "$PUB_KEY"
          chmod 644 "$PUB_KEY"
          cp "$PUB_KEY" "$KEY_PUB"
          echo "==> Generated missing $KEY_PUB from decrypted private key."
        fi

      elif [ -f "$KEY_PUB" ] && [ "$NEW_KEY" = false ]; then
        echo "==> Found $KEY_PUB but missing $KEY_AGE. Attempting live ingestion from $TARGET..."
        FETCHED_KEY="$STAGING_DIR/fetched_host_key"
        if timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -o StrictHostKeyChecking=accept-new "$TARGET" "cat /etc/ssh/ssh_host_ed25519_key" > "$FETCHED_KEY" 2>/dev/null; then
          if keys_match "$FETCHED_KEY" "$KEY_PUB"; then
            echo "==> Ingested matching host key from running node $TARGET."
            cp "$FETCHED_KEY" "$PRIV_KEY"
            chmod 600 "$PRIV_KEY"
            cp "$KEY_PUB" "$PUB_KEY"
            chmod 644 "$PUB_KEY"
            rage -R "${masterRecipientsFile}" -o "$KEY_AGE" "$PRIV_KEY"
            echo "==> Encrypted and saved active host key to $KEY_AGE."
          else
            echo "FATAL ERROR: Fetched remote key from $TARGET does not match $KEY_PUB!" >&2
            echo "  Remote:   $(derive_pubkey "$FETCHED_KEY")" >&2
            echo "  Expected: $(normalize_pubkey "$KEY_PUB")" >&2
            echo "Pass --new-key to explicitly generate a new host identity." >&2
            exit 1
          fi
        else
          echo "FATAL ERROR: Found public key '$KEY_PUB' but missing encrypted private key '$KEY_AGE'," >&2
          echo "and could not reach $TARGET over SSH to ingest the active key." >&2
          echo "Pass --new-key if you want to generate a fresh identity for this host." >&2
          exit 1
        fi

      else
        echo "==> Initializing new host identity for $HOST..."
        ssh-keygen -t ed25519 -N "" -f "$PRIV_KEY" -C "root@$HOST"
        chmod 600 "$PRIV_KEY"
        chmod 644 "$PUB_KEY"

        cp "$PUB_KEY" "$KEY_PUB"
        echo "==> Wrote new public key to $KEY_PUB"

        rage -R "${masterRecipientsFile}" -o "$KEY_AGE" "$PRIV_KEY"
        echo "==> Encrypted new private key to $KEY_AGE with master recipients."

        # Workstation Syncthing identity pregeneration
        if [ -f "nix/hosts/$HOST/default.nix" ] && grep -q "roles/workstation.nix" "nix/hosts/$HOST/default.nix"; then
          ST_DIR="nix/hosts/$HOST/syncthing"
          mkdir -p "$ST_DIR"
          ST_KEY_AGE="$ST_DIR/key.age"
          ST_CERT="$ST_DIR/cert.pem"
          ST_ID="$ST_DIR/id"
          if [ ! -f "$ST_KEY_AGE" ] || [ ! -f "$ST_CERT" ] || [ ! -f "$ST_ID" ]; then
            echo "==> Pregenerating Syncthing identity for workstation $HOST..."
            ST_TMP=$(mktemp -d)
            syncthing generate --home "$ST_TMP" >/dev/null 2>&1
            ST_DEV_ID=$(syncthing --home "$ST_TMP" device-id 2>/dev/null | tr -d '\r\n')
            echo "$ST_DEV_ID" > "$ST_ID"
            chmod 644 "$ST_ID"
            cp "$ST_TMP/cert.pem" "$ST_CERT"
            chmod 644 "$ST_CERT"
            rage -R "${masterRecipientsFile}" -o "$ST_KEY_AGE" "$ST_TMP/key.pem"
            chmod 644 "$ST_KEY_AGE"
            rm -rf "$ST_TMP"
            echo "==> Wrote Syncthing identity ($ST_DEV_ID) and encrypted key for $HOST."
          fi
        fi

        if command -v agenix >/dev/null 2>&1; then
          echo "==> Running agenix rekey for new host..."
          prepare_backup_identity_slot
          agenix rekey || echo "WARNING: agenix rekey failed. Run 'just rs' manually before deployment." >&2
          clear_backup_identity_slot
        fi
      fi

      # Stage keys into standard and impermanence paths
      mkdir -p "$STAGING_DIR/etc/ssh"
      mkdir -p "$STAGING_DIR/persist/host/etc/ssh"
      cp "$PRIV_KEY" "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key"
      cp "$PUB_KEY" "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key.pub"
      cp "$PRIV_KEY" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key"
      cp "$PUB_KEY" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key.pub"
      chmod 600 "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key"
      chmod 644 "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key.pub" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key.pub"

      echo "==> Staged SSH host keys in $STAGING_DIR"

      # ------------------------------------------------------------
      # Phase 2: Check for Backup Restoration Support
      # ------------------------------------------------------------
      BACKUP_ENABLED=$(nix eval .#nixosConfigurations."$HOST".config.features.backup.enable 2>/dev/null || echo false)
      BACKUP_REPO=$(nix eval --raw .#nixosConfigurations."$HOST".config.features.backup.repository 2>/dev/null || echo "")

      if [ "$BACKUP_ENABLED" = "true" ] && [ -n "$BACKUP_REPO" ] && [ "$NO_RESTORE" = false ]; then
        echo "==> Host $HOST has features.backup enabled ($BACKUP_REPO)."
        echo "==> Executing phased re-imaging with automated Restic restore..."

        # Step 1: Disko phase (partition and mount target datasets)
        DISKO_PHASES="disko"
        if [[ "$PHASES" == *"kexec"* ]]; then
          DISKO_PHASES="kexec,disko"
        fi

        DISKO_CMD=(
          nixos-anywhere
          --flake ".#$HOST"
          --phases "$DISKO_PHASES"
          "''${SSH_TIMEOUT_ARGS[@]}"
        )
        if [ "$DEBUG" = true ]; then DISKO_CMD+=(--debug); fi
        if [ ''${#EXTRA_ARGS[@]} -gt 0 ]; then DISKO_CMD+=("''${EXTRA_ARGS[@]}"); fi
        DISKO_CMD+=("$TARGET")

        if [ "$DRY_RUN" = true ]; then
          echo "==> [DRY RUN] Step 1 (Disko): ''${DISKO_CMD[*]}"
        else
          echo "==> Running Disko partitioning..."
          "''${DISKO_CMD[@]}"
        fi

        # Step 2: Restic restore into $STAGING_DIR
        RESTIC_PASSWORD_FILE="nix/core/secrets/secret_files/restic_password.age"
        RESTIC_ENV_FILE="nix/core/secrets/secret_files/restic_r2_env.age"
        RESTIC_PW=""
        if [ -f "$RESTIC_PASSWORD_FILE" ]; then
          if ! master_decrypt "$RESTIC_PASSWORD_FILE" "$STAGING_DIR/.restic_password"; then
            echo "FATAL ERROR: Could not decrypt $RESTIC_PASSWORD_FILE, so the backup cannot be restored." >&2
            master_identity_hint
            echo "Pass --no-restore to deliberately re-image without restoring state." >&2
            exit 1
          fi
          RESTIC_PW=$(cat "$STAGING_DIR/.restic_password")
          rm -f "$STAGING_DIR/.restic_password"
        fi

        if [ -f "$RESTIC_ENV_FILE" ]; then
          if ! master_decrypt "$RESTIC_ENV_FILE" "$STAGING_DIR/.restic_env"; then
            echo "FATAL ERROR: Could not decrypt $RESTIC_ENV_FILE (backup repository credentials)." >&2
            master_identity_hint
            exit 1
          fi
          set -a
          # shellcheck disable=SC1091
          . "$STAGING_DIR/.restic_env"
          set +a
          rm -f "$STAGING_DIR/.restic_env"
        fi

        if [ "$DRY_RUN" = true ]; then
          echo "==> [DRY RUN] Step 2 (Restore): Would check $BACKUP_REPO for snapshots and restore into $STAGING_DIR"
        elif [ -n "$RESTIC_PW" ]; then
          echo "==> Checking for existing host snapshots for $HOST in $BACKUP_REPO..."
          HOST_SNAPS=$(RESTIC_PASSWORD="$RESTIC_PW" restic -r "$BACKUP_REPO" snapshots --host "$HOST" --tag host --json 2>/dev/null || true)
          if [ -n "$HOST_SNAPS" ] && echo "$HOST_SNAPS" | jq -e 'length > 0' >/dev/null 2>&1; then
            echo "==> Found host snapshots! Restoring latest host snapshot into $STAGING_DIR..."
            if RESTIC_PASSWORD="$RESTIC_PW" restic -r "$BACKUP_REPO" restore latest --host "$HOST" --tag host --target "$STAGING_DIR"; then
              echo "==> Host state restore complete."
            else
              echo "WARNING: Failed to restore host snapshot for $HOST from $BACKUP_REPO; continuing with fresh state." >&2
            fi
          else
            echo "==> No host snapshots found for $HOST in $BACKUP_REPO. Continuing with fresh /persist/host."
          fi

          echo "==> Checking for user snapshots for $HOST in $BACKUP_REPO..."
          USER_SNAPS=$(RESTIC_PASSWORD="$RESTIC_PW" restic -r "$BACKUP_REPO" snapshots --host "$HOST" --tag user --json 2>/dev/null || true)
          if [ -n "$USER_SNAPS" ] && echo "$USER_SNAPS" | jq -e 'length > 0' >/dev/null 2>&1; then
            echo "==> Found user snapshots! Restoring latest user snapshot into $STAGING_DIR..."
            if RESTIC_PASSWORD="$RESTIC_PW" restic -r "$BACKUP_REPO" restore latest --host "$HOST" --tag user --target "$STAGING_DIR"; then
              echo "==> User state restore complete."
            else
              echo "WARNING: Failed to restore user snapshot for $HOST from $BACKUP_REPO; continuing." >&2
            fi
          else
            echo "==> No user snapshots found for $HOST in $BACKUP_REPO."
          fi

          # Re-apply staged SSH host keys over any restored older keys
          mkdir -p "$STAGING_DIR/etc/ssh" "$STAGING_DIR/persist/host/etc/ssh"
          cp "$PRIV_KEY" "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key"
          cp "$PUB_KEY" "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key.pub"
          cp "$PRIV_KEY" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key"
          cp "$PUB_KEY" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key.pub"
          chmod 600 "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key"
          chmod 644 "$STAGING_DIR/etc/ssh/ssh_host_ed25519_key.pub" "$STAGING_DIR/persist/host/etc/ssh/ssh_host_ed25519_key.pub"
        fi

        # Step 3: Install & Reboot
        INSTALL_CMD=(
          nixos-anywhere
          --extra-files "$STAGING_DIR"
          --flake ".#$HOST"
          --phases "install,reboot"
          "''${SSH_TIMEOUT_ARGS[@]}"
        )
        # nixos-anywhere copies --extra-files as root. Hand each restored home under
        # /persist/user back to its owner, using the uid/gid maps restored with the host
        # state (/var/lib/nixos), so ids match what NixOS will assign on first boot.
        UID_MAP="$STAGING_DIR/persist/host/var/lib/nixos/uid-map"
        GID_MAP="$STAGING_DIR/persist/host/var/lib/nixos/gid-map"
        if [ -d "$STAGING_DIR/persist/user/home" ]; then
          for home_dir in "$STAGING_DIR"/persist/user/home/*/; do
            [ -d "$home_dir" ] || continue
            user_name="$(basename "$home_dir")"
            user_uid=""
            user_gid=""
            if [ -f "$UID_MAP" ] && [ -f "$GID_MAP" ]; then
              user_uid="$(jq -r --arg u "$user_name" '.[$u] // empty' "$UID_MAP")"
              user_gid="$(jq -r '.users // empty' "$GID_MAP")"
            fi
            if [ -z "$user_uid" ] || [ -z "$user_gid" ]; then
              echo "FATAL ERROR: Restored /persist/user/home/$user_name, but cannot determine its uid/gid" >&2
              echo "from the restored /var/lib/nixos maps. Refusing to install a root-owned home." >&2
              exit 1
            fi
            echo "==> Restored home /home/$user_name will be owned by $user_uid:$user_gid"
            INSTALL_CMD+=(--chown "/persist/user/home/$user_name" "$user_uid:$user_gid")
          done
        fi

        if [ "$DEBUG" = true ]; then INSTALL_CMD+=(--debug); fi
        if [ ''${#EXTRA_ARGS[@]} -gt 0 ]; then INSTALL_CMD+=("''${EXTRA_ARGS[@]}"); fi
        INSTALL_CMD+=("$TARGET")

        if [ "$DRY_RUN" = true ]; then
          echo "==> [DRY RUN] Step 3 (Install & Reboot): ''${INSTALL_CMD[*]}"
          echo "==> [DRY RUN] Staged files:"
          ls -laR "$STAGING_DIR"
          exit 0
        fi

        echo "==> Installing NixOS..."
        "''${INSTALL_CMD[@]}"

      else
        # Single-shot deployment when restic restore is not configured or disabled
        ANYWHERE_CMD=(
          nixos-anywhere
          --extra-files "$STAGING_DIR"
          --flake ".#$HOST"
          --phases "$PHASES"
          "''${SSH_TIMEOUT_ARGS[@]}"
        )
        if [ "$DEBUG" = true ]; then ANYWHERE_CMD+=(--debug); fi
        if [ ''${#EXTRA_ARGS[@]} -gt 0 ]; then ANYWHERE_CMD+=("''${EXTRA_ARGS[@]}"); fi
        ANYWHERE_CMD+=("$TARGET")

        if [ "$DRY_RUN" = true ]; then
          echo "==> [DRY RUN] Command that would be executed:"
          echo "    ''${ANYWHERE_CMD[*]}"
          echo "==> [DRY RUN] Extra-files staged:"
          ls -laR "$STAGING_DIR"
          exit 0
        fi

        echo "==> Executing nixos-anywhere..."
        "''${ANYWHERE_CMD[@]}"
      fi

      echo "============================================================"
      echo "==> Host $HOST re-imaging complete!"
      echo "==> The host is rebooting with its original SSH identity."
      echo "============================================================"
    '';
  }
