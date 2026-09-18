_: {
  # Build cache dataset on ZFS pool
  disko.devices.zpool.zroot.datasets."cache/build" = {
    type = "zfs_fs";
    mountpoint = "/home/tghanken/.cache";
    options."com.sun:auto-snapshot" = "false";
  };

  # Workstation user persistent state under impermanence
  environment.persistence."/persist/user".users.tghanken = {
    directories = [
      # Browsers & Desktop GUI
      ".mozilla"
      ".config/spotify"
      ".config/google-chrome"
      ".config/chromium"
      ".config/ghostty"
      ".config/Slack"
      ".config/dconf"
      ".config/cinnamon"
      ".cinnamon"
      ".local/share/cinnamon"
      ".local/share/keyrings"
      ".config/pulse"

      # Antigravity IDE, agent brains, transcripts, and workspaces
      ".gemini"
      ".antigravity"
      ".antigravity-ide"
      ".config/Antigravity"
      ".config/Antigravity IDE"

      # Cloud, Kubernetes & Container Credentials
      ".cloudflared"
      ".kube"
      ".docker"
      ".config/gcloud"
      ".railway"
      ".talos"
      ".fly"

      # IDEs, Code Editors & Tooling
      ".vscode"
      ".vscode-shared"
      ".config/Code"
      ".cursor"
      ".config/Cursor"
      ".config/cursor"

      # CLI & Shell Navigation State
      ".local/share/zoxide"

      # AI Runtimes & Agent Models
      ".codex"
      ".pi"
      ".lmstudio"
      ".config/LM Studio"
      ".config/LM-Studio"
      ".config/opencode"
      ".local/share/opencode"
      ".local/share/kilo"

      # Communication & Meetings
      ".thunderbird"
      ".config/teams-for-linux"
      ".zoom"
    ];

    files = [
      # Desktop Mime Associations & Meeting Configs
      ".config/mimeapps.list"
      ".config/zoom.conf"
      ".config/zoomus.conf"
    ];
  };
}
