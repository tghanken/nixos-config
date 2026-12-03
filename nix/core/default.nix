{config, ...}: {
  imports = [
    ./system.nix
    ./headless.nix
    ./tailscale.nix
    ./impermanence.nix
    ./secrets
    ./storage.nix
    ../features/backup.nix
    ../features/sync.nix
  ];

  # GitHub PAT for Nix rate limits
  config.age.secrets.github_pat.rekeyFile = ./secrets/secret_files/github_pat.age;

  config.system.activationScripts.nix-access-tokens = {
    text = ''
      # Readable by wheel: flake inputs are fetched by the user's nix client, not the daemon,
      # and `!include` silently skips a root-only file, leaving GitHub fetches unauthenticated.
      if [ -f "${config.age.secrets.github_pat.path}" ]; then
        mkdir -p /run/nix
        token=$(cat "${config.age.secrets.github_pat.path}")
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
