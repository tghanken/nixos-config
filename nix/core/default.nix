{config, ...}: {
  imports = [
    ./system.nix
    ../services/stockhouse.nix
    ./headless.nix
    ./tailscale.nix
    ./impermanence.nix
    ./secrets
    ./storage.nix
    ./secret-rotation.nix
    ../features/backup.nix
    ../features/sync.nix
  ];

  # Read-only GitHub token for Nix fetches (flake inputs, avoids API rate limits).
  # Fine-grained PAT: public repositories, read-only, no permissions. Not for gh or runners,
  # which have their own tokens (gh_token_tghanken, github_runner_*).
  # Rotate with: just edit-secret nix_gh_read_pat && just rekey-secrets
  config.age.secrets.nix_gh_read_pat.rekeyFile = ./secrets/secret_files/nix_gh_read_pat.age;

  config.system.activationScripts.nix-access-tokens = {
    text = ''
      # Readable by wheel: flake inputs are fetched by the user's nix client, not the daemon,
      # and `!include` silently skips a root-only file, leaving GitHub fetches unauthenticated.
      if [ -f "${config.age.secrets.nix_gh_read_pat.path}" ]; then
        mkdir -p /run/nix
        token=$(cat "${config.age.secrets.nix_gh_read_pat.path}")
        install -m 0440 -o root -g wheel /dev/null /run/nix/access-tokens.conf
        if [[ "$token" =~ ^access-tokens ]]; then
          echo "$token" > /run/nix/access-tokens.conf
        else
          echo "access-tokens = github.com=$token" > /run/nix/access-tokens.conf
        fi
      fi
    '';
    deps = ["agenix"];
  };

  config.features.backup.r2 = {
    accountId = "ecf2d0cc2eba1847c713428ff3f8d616";
    bucket = "nixos-config-backups";
  };

  config.nix.extraOptions = ''
    !include /run/nix/access-tokens.conf
  '';
}
