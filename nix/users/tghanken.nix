{
  lib,
  config,
  options,
  ...
}: let
  email = "tghanken@gmail.com";
  workEmail = "taylor.hanken@actionable.work";
  name = "Taylor Hanken";
  home = "/home/tghanken";

  # This module is also imported by the node bootstrap ISO, which has neither the storage
  # nor the agenix modules, so both are looked up defensively.
  isWorkstation = (config.storage.role or null) == "workstation";
  hasAgenix = options ? age;

  # Per-host user SSH key (nix/hosts/<host>/user-ssh/id_ed25519.age). It is an ordinary login
  # key listed in tghanken.keys, never a master key, so a compromised host exposes only itself.
  userSshKeyAge = ../hosts + "/${config.networking.hostName}/user-ssh/id_ed25519.age";
  hasUserSshKey = hasAgenix && builtins.pathExists userSshKeyAge;

  # Long-lived GitHub token for the gh CLI (fine-grained PAT, user scopes).
  # Create it with: just edit-secret gh_token_tghanken && just rekey-secrets
  ghTokenAge = ../core/secrets/secret_files/gh_token_tghanken.age;
  hasGhToken = hasAgenix && isWorkstation && builtins.pathExists ghTokenAge;
in {
  config = lib.mkMerge [
    {
      # NixOS User
      users.users.tghanken = {
        isNormalUser = true;
        description = "Taylor Hanken";
        extraGroups = [
          "networkmanager"
          "wheel"
          "docker"
        ];
        hashedPassword = "$6$aVX13r8lw5yvxWJZ$TrXrqKub2dJArKGyZ75l5AQC.yIh8ysgigZniYT.ZkvQRvjgb45oFNUnFIUd5xTfE0JXzFzPHwMWdJcdth9Tj1";
        openssh.authorizedKeys.keys =
          (import ../lib/keys.nix {inherit lib;}).readUserKeys "tghanken";
      };

      nix.settings.trusted-users = ["tghanken"];

      # Home Manager User
      home-manager.users.tghanken = {
        home.username = "tghanken";
        home.homeDirectory = home;

        programs.git = {
          enable = true;
          lfs.enable = true;
          settings = {
            beads.role = "maintainer";
            user = {
              inherit name email;
            };
          };
          # actionable-work repositories are public and their history uses the work address.
          includes =
            map (url: {
              condition = "hasconfig:remote.*.url:${url}";
              contents.user.email = workEmail;
            }) [
              "git@github.com:actionable-work/**"
              "https://github.com/actionable-work/**"
            ];
        };

        programs.jujutsu = {
          enable = true;
          settings = {
            user = {
              inherit name email;
            };
            # jj cannot match on remotes; every actionable-work checkout lives here.
            "--scope" = [
              {
                "--when".repositories = ["~/Repos/actionable"];
                user.email = workEmail;
              }
            ];
            revset-aliases = {
              "closest_merge(to)" = "heads(::to & merges())";
            };
            aliases = {
              l = ["log" "-r" "(trunk()..@):: | (trunk()..@)-- | trunk()"];
              lwb = ["log" "-r" "ancestors(roots(trunk()..tracked_remote_bookmarks()),2) | ancestors(tracked_remote_bookmarks(),2) | trunk()"];
              lub = ["log" "-r" "ancestors(roots(trunk()..untracked_remote_bookmarks()),2) | ancestors(untracked_remote_bookmarks(),2) | trunk()"];
              stack = ["rebase" "--after" "trunk()" "--before" "megamerge" "--revisions"];
              stage = ["stack" "megamerge+:: ~ empty()"];
              restack = ["rebase" "--destination" "trunk()" "--source" "roots(trunk()..) & mutable()"];
              clean = ["abandon" "empty() & mutable() ~ merges() ~ bookmarks()"];
            };
            ui = {
              paginate = "never";
            };
          };
        };

        # ~/.ssh is fully managed: config from here, the private key from agenix (read in place
        # from /run/agenix), and known_hosts kept in persisted state.
        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          settings."*" =
            {
              UserKnownHostsFile = "${home}/.local/state/ssh/known_hosts";
            }
            // lib.optionalAttrs hasUserSshKey {
              IdentityFile = config.age.secrets.tghanken_ssh_key.path;
            };
        };

        # Shell history lives in a persisted directory (bash replaces the history file by rename,
        # which does not work on a bind-mounted single file).
        programs.bash.historyFile = "${home}/.local/state/bash/history";

        programs.bash.initExtra = lib.mkIf hasGhToken ''
          # An OpenRig seat already has its own GH_TOKEN; keep it.
          if [ -z "''${GH_TOKEN:-}" ] && [ -r ${config.age.secrets.gh_token_tghanken.path} ]; then
            GH_TOKEN="$(< ${config.age.secrets.gh_token_tghanken.path})"
            export GH_TOKEN
          fi
        '';

        home.stateVersion = "25.11";
        programs.home-manager.enable = true;

        # Disable manual manpages to prevent Determinate Nix "options.json without a proper context" warnings:
        # https://github.com/nix-community/home-manager/issues/7935
        manual.manpages.enable = false;
      };

      environment.persistence."/persist/user".users.tghanken.directories =
        [
          ".local/state/ssh" # known_hosts
          ".local/state/bash" # shell history
          ".config/jj/repos" # per-repo config (jj config set --repo), kept outside .jj since jj 0.3x
        ]
        ++ lib.optionals isWorkstation [
          "Documents"
          "Downloads"
          "Pictures"
          "Repos"
        ];
    }

    # Repos are backed up without their gitignored build output and dependencies, except
    # files that cannot be fetched again.
    (lib.optionalAttrs (options ? features && options.features ? backup) {
      features.backup = lib.mkIf isWorkstation {
        gitignoreRoots = ["/persist/user${home}/Repos"];
        gitignoreKeep = [
          "*/.env*" # local credentials, until they move to agenix
          "*token"
          "*/bloomery/benchmarks/results*"
          "*/bloomery/benchmarks/.work*"
        ];
      };
    })

    (lib.optionalAttrs hasAgenix {
      age.secrets = {
        tghanken_ssh_key = lib.mkIf hasUserSshKey {
          rekeyFile = userSshKeyAge;
          owner = "tghanken";
          group = "users";
          mode = "0400";
        };
        gh_token_tghanken = lib.mkIf hasGhToken {
          rekeyFile = ghTokenAge;
          owner = "tghanken";
          group = "users";
          mode = "0400";
        };
      };
    })
  ];
}
