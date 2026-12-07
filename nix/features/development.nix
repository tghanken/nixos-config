{
  inputs,
  lib,
  pkgs,
  ...
}: let
  llm-agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
  unstable = import inputs.nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
  };

  # On Linux pi copies only through wl-copy, xclip or xsel, found by name on PATH. The desktop
  # is X11, so give pi xclip itself: that reaches every pi process (terminals, Zed's pi-acp and
  # OpenRig seats, which get a curated PATH). Suffixed, so a clipboard tool already on PATH wins.
  pi = pkgs.symlinkJoin {
    name = "pi-${llm-agents.pi.version}";
    paths = [llm-agents.pi];
    nativeBuildInputs = [pkgs.makeWrapper];
    postBuild = ''
      wrapProgram $out/bin/pi --suffix PATH : ${lib.makeBinPath [pkgs.xclip]}
    '';
    inherit (llm-agents.pi) meta;
  };
in {
  # System development tooling
  virtualisation.docker = {
    enable = true;
    rootless = {
      enable = false;
      setSocketVariable = true;
    };
    storageDriver = "zfs";
    autoPrune = {
      enable = true;
      flags = [];
    };
  };

  programs.nix-ld.enable = true;

  # User development environment for tghanken
  home-manager.users.tghanken = {
    imports = [./pi.nix]; # pi itself is installed below

    programs.zed-editor = {
      enable = true;
      package = unstable.zed-editor;
      extensions = [
        "nix"
        "toml"
        "rust"
        "dockerfile"
        "markdown"
        "svelte"
        "vue"
        "astro"
        "html"
        "css"
        "terraform"
        "sql"
      ];
      userSettings = {
        autosave.after_delay.milliseconds = 1000;
        semantic_tokens = "combined";
        project_panel.default_width = 300.0;
        project_panel.dock = "left";
        proxy = "";
        cli_default_open_behavior = "new_window";
        agent.profiles = {};
        agent.favorite_models = [];
        agent.model_parameters = [];
        agent_servers = {
          "pi-acp".type = "registry";
          dirac.default_config_options.mode = "auto";
          dirac.default_config_options.reasoning_effort = "none";
          dirac.type = "registry";
        };
        base_keymap = "VSCode";
        load_direnv = "direct";
        theme = "One Dark";
      };
    };

    programs.direnv = {
      enable = true;
      enableBashIntegration = true;
      nix-direnv.enable = true;
    };

    programs.gh = {
      enable = true;
      settings = {
        # config.yml is a read-only home-manager file: `gh auth login` cannot change this,
        # so choose the same protocol (SSH) when it asks.
        git_protocol = "ssh";
        aliases.co = "pr checkout";
      };
    };
    # ~/.config/gh is persisted (for hosts.yml), and gh writes its own config.yml there whenever
    # it finds none. Replace that file instead of failing the whole home-manager activation.
    xdg.configFile."gh/config.yml".force = true;

    home.packages = with pkgs;
      [
        nil
        nixd
        # Language servers
        rust-analyzer
        typescript-language-server
        nodejs_22 # required by typescript-language-server
        python3Packages.python-lsp-server
        gopls
      ]
      ++ [pi];
  };

  disko.devices.zpool.zroot.datasets = {
    "cache/docker" = {
      type = "zfs_fs";
      mountpoint = "/var/lib/docker";
      options."com.sun:auto-snapshot" = "false";
    };
    "cache/cargo" = {
      type = "zfs_fs";
      mountpoint = "/home/tghanken/.cargo";
      options."com.sun:auto-snapshot" = "false";
    };
    "cache/pnpm" = {
      type = "zfs_fs";
      mountpoint = "/home/tghanken/.local/share/pnpm";
      options."com.sun:auto-snapshot" = "false";
    };
    "cache/bun" = {
      type = "zfs_fs";
      mountpoint = "/home/tghanken/.bun";
      options."com.sun:auto-snapshot" = "false";
    };
  };

  # State for the development tools installed above (config comes from home-manager).
  environment.persistence."/persist/user".users.tghanken.directories = [
    ".local/share/direnv" # allowed .envrc list
    ".local/share/zed" # zed workspace db, installed extensions
    ".pi" # pi agent sessions
    ".config/gh" # hosts.yml (logged-in accounts; the token itself is in the GNOME keyring)
  ];

  # Persisted, but not uploaded: zed downloads these again on demand.
  features.backup.exclude = map (d: "/persist/user/home/tghanken/.local/share/zed/${d}") [
    "extensions"
    "languages"
    "node"
    "external_agents"
    "logs"
  ];
}
