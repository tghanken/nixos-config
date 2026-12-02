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
      opencode
      codex
      jules
      herdr
    ]);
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
  # and can always be downloaded again. `L` only creates the link if nothing is there yet.
  systemd.tmpfiles.rules = [
    "L ${home}/.lmstudio/models - - - - /data/models"
  ];
  features.backup.exclude = ["**/.lmstudio/models"];

  # Agent conversation history and app state (config comes from home-manager).
  environment.persistence."/persist/user".users.tghanken.directories = [
    ".claude" # Claude Code (CLAUDE_CONFIG_DIR)
    ".codex"
    ".gemini" # antigravity-cli / Gemini state
    ".antigravity"
    ".local/share/opencode"
    ".local/state/opencode"
    ".local/state/herdr"
    ".lmstudio"
    ".config/LM Studio"
    ".config/LM-Studio"
  ];
}
