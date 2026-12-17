# Serve AI Models
{
  inputs,
  pkgs,
  ...
}: let
  home = "/home/tghanken";
in {
  environment.systemPackages =
    [
      pkgs.lmstudio
      pkgs.ripgrep
    ]
    ++ (with inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}; [
      antigravity-cli
      claude-code
      codex
      herdr
    ]);
  # Binary cache for the llm-agents flake (same values its nixConfig asks for), so the
  # daemon substitutes claude-code, codex, etc. instead of building them.
  # The gufo cache (values from Gufo's install guide) serves its ROCm toolchain and, for most
  # revisions, Gufo itself.
  nix.settings = {
    substituters = ["https://cache.numtide.com" "https://gufo.cachix.org"];
    trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
      "gufo.cachix.org-1:rfZe3n4lHINgyoACKzs5EthIZmBNvEyCCtufUpth0PE="
    ];
  };

  hardware.graphics.extraPackages = with pkgs; [
    # Currently ai profile is only used on amd. If I get a nvidia device, refactor this.
    rocmPackages.clr.icd
  ];

  disko.devices.zpool.zroot.datasets."cache/models" = {
    type = "zfs_fs";
    mountpoint = "/data/models";
    options."com.sun:auto-snapshot" = "false";
  };

  home-manager.users.tghanken = {
    # Keep all Claude Code state, including .claude.json, inside the persisted ~/.claude.
    # Claude rewrites .claude.json by atomic rename, which fails on a bind-mounted single file.
    home.sessionVariables.CLAUDE_CONFIG_DIR = "${home}/.claude";

    # codex and claude-code release frequently; run them straight from the numtide
    # flake instead of the versions pinned in the system closure. The trailing `--`
    # forwards every argument (e.g. `codex --approve-for-me`); scripts and
    # non-interactive shells still use the system packages on PATH.
    programs.bash.shellAliases = {
      codex = "nix run github:numtide/llm-agents.nix#codex --";
      claude = "nix run github:numtide/llm-agents.nix#claude-code --";
    };

    # herdr writes a default config.toml if it starts before home-manager has linked this one.
    xdg.configFile."herdr/config.toml".force = true;
    xdg.configFile."herdr/config.toml".text = ''
      onboarding = false

      [theme]
      name = "catppuccin"
      auto_switch = false

      [ui]
      agent_panel_sort = "priority"
    '';
  };

  # LM Studio models live on the unsnapshotted, unbacked-up models dataset: they are large
  # and can always be downloaded again. The dataset root stays root-owned (0755) so the gufo
  # service's own store under it (/data/models/gufo, gufo-owned) doesn't trigger tmpfiles'
  # "unsafe path transition" warning; per-user data lives in subdirectories. `L+` repoints the
  # link if it exists with an older target.
  systemd.tmpfiles.rules = [
    "d /data/models 0755 root root -"
    "d /data/models/tghanken 0755 tghanken users -"
    "L+ ${home}/.lmstudio/models - - - - /data/models/tghanken"
  ];

  # Persisted across reboots, but never uploaded: anything that can be downloaded or
  # regenerated (runtimes, plugins, caches, logs).
  features.backup.exclude = let
    p = "/persist/user${home}";
  in [
    "${p}/.lmstudio/models"
    "${p}/.lmstudio/extensions" # llama.cpp runtimes
    "${p}/.lmstudio/.internal"
    "${p}/.lmstudio/server-logs"
    "${p}/.lmstudio/bin" # lms CLI
    "${p}/.codex/cache"
    "${p}/.codex/.tmp"
    "${p}/.codex/tmp"
    "${p}/.codex/plugins"
    "${p}/.codex/log"
    "${p}/.claude/plugins"
    "${p}/.claude/cache"
    "${p}/.claude/jobs/*/tmp"
    "${p}/.config/herdr/*.log"
    "${p}/.config/herdr/*.sock"
    "${p}/.gemini/tmp"
    "${p}/.gemini/antigravity-cli/bin"
    "${p}/.gemini/antigravity-cli/builtin"
    "${p}/.gemini/antigravity-cli/cache"
  ];

  # Agent conversation history and app state (config comes from home-manager).
  environment.persistence."/persist/user".users.tghanken.directories = [
    ".claude" # Claude Code (CLAUDE_CONFIG_DIR)
    ".codex"
    ".gemini" # antigravity-cli state (.gemini/antigravity-cli)
    ".local/state/herdr"
    # herdr keeps workspaces/tabs/agents (session.json, session-snapshots/) next to its config;
    # home-manager still owns config.toml inside.
    ".config/herdr"
    ".lmstudio"
    ".config/LM Studio"
    ".config/LM-Studio"
  ];
}
