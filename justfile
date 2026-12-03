_default:
    @just --list

[confirm("Are you sure you want to delete all result folders?")]
[group("Utility")]
clean:
    @echo "Cleaning up..."
    @rm -rf result
    @rm -rf result-*

[group("Secrets")]
rekey-secrets *ARGS="":
    @nix run .#rekey-secrets -- {{ ARGS }}

# Edit a secret, then record when it expires (nix/core/secrets/rotation.nix)
[group("Secrets")]
edit-secret SECRET:
    @nix run .#rekey-secrets -- edit nix/core/secrets/secret_files/{{ SECRET }}.age
    @just set-secret-expiry {{ SECRET }}

# Record when a secret expires: a date ("2027-03-01", "90 days", "next year"), "never" or "unknown".
# Prompts when EXPIRES is not given.
[group("Secrets")]
set-secret-expiry SECRET EXPIRES="":
    #!/usr/bin/env bash
    set -euo pipefail
    file=nix/core/secrets/rotation.nix
    name={{ quote(SECRET) }}
    value={{ quote(EXPIRES) }}
    current=$(sed -nE "s/^  $name = \"([^\"]*)\";$/\1/p" "$file")
    while true; do
      if [ -z "$value" ]; then
        prompt="When does $name expire? Date (e.g. 2027-03-01, 90 days), never or unknown"
        [ -n "$current" ] && prompt+=" [keep $current]"
        read -rp "$prompt: " value
        if [ -z "$value" ] && [ -n "$current" ]; then
          echo "$name: kept $current"
          exit 0
        fi
      fi
      case $value in
        never | unknown) break ;;
        "") ;;
        *)
          if parsed=$(date -d "$value" +%F 2>/dev/null); then
            value=$parsed
            break
          fi
          echo "Not a date: $value" >&2 ;;
      esac
      value=""
      [ -t 0 ] || exit 1
    done
    # Rewrite the entry block: header lines, the entries sorted with this one set, closing brace.
    {
      sed -n '1,/^{$/p' "$file"
      { grep -E '^  [A-Za-z0-9_-]+ = "' "$file" | grep -vE "^  $name = " || true
        printf '  %s = "%s";\n' "$name" "$value"; } | LC_ALL=C sort
      echo "}"
    } > "$file.new"
    mv "$file.new" "$file"
    echo "$name: expires $value (rebuild desktops to update their warnings)"

# When every secret in the repo expires, soonest first
[group("Secrets")]
secret-expiry:
    @grep -E '^  [A-Za-z0-9_-]+ = "' nix/core/secrets/rotation.nix | sed -E 's/^  (.*) = "(.*)";$/\2 \1/' | LC_ALL=C sort | column -t

alias rs := rekey-secrets
alias es := edit-secret

[group("Deployment")]
reimage HOST TARGET="" *FLAGS="":
    @nix run .#reimage-host -- {{ HOST }} {{ TARGET }} {{ FLAGS }}

[group("Deployment")]
ingest-keys *HOSTS="":
    @nix run .#ingest-host-keys -- {{ HOSTS }}

[group("Deployment")]
pregenerate-syncthing-keys *HOSTS="":
    @nix run .#pregenerate-syncthing-keys -- {{ HOSTS }}

alias psk := pregenerate-syncthing-keys

[group("Deployment")]
ingest-syncthing-ids *HOSTS="":
    @nix run .#ingest-syncthing-ids -- {{ HOSTS }}

alias isi := ingest-syncthing-ids

[group("Deployment")]
deploy TARGET="@server":
    @colmena apply --impure --on "{{ TARGET }}"

[group("Deployment")]
deploy-all:
    @colmena apply --impure

[group("Deployment")]
deploy-dry TARGET="@server":
    @colmena build --impure --on "{{ TARGET }}"

[group("Storage")]
update-disk-layouts:
    @nix run .#update-disk-layouts

alias udl := update-disk-layouts
