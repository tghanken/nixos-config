{pkgs, ...}: {
  # Printing support (CUPS)
  services.printing.enable = true;

  # Communication & Desktop system packages
  environment.systemPackages = with pkgs; [
    teams-for-linux
    zoom-us
    slack
    spotify
    thunderbird
    # Matrix client (classic Element; works with the self-hosted tuwunel
    # homeserver, see docs/runbooks/matrix.md)
    element-desktop
  ];

  # User applications for tghanken
  home-manager.users.tghanken = {
    programs.firefox = {
      enable = true;
      configPath = ".mozilla/firefox";
    };

    programs.chromium = {
      enable = true;
      extensions = [
        {id = "nngceckbapebfimnlniiiahkandclblb";} # Bitwarden
      ];
    };

    programs.ghostty = {
      enable = true;
      systemd.enable = true;
    };

    home.packages = with pkgs; [
      mission-center
      google-chrome
    ];

    xdg.mimeApps = {
      enable = true;
      defaultApplications = {
        "text/html" = "google-chrome.desktop";
        "x-scheme-handler/http" = "google-chrome.desktop";
        "x-scheme-handler/https" = "google-chrome.desktop";
        "x-scheme-handler/about" = "google-chrome.desktop";
        "x-scheme-handler/unknown" = "google-chrome.desktop";
        "x-scheme-handler/slack" = "slack.desktop";
        "x-scheme-handler/mailto" = "thunderbird.desktop";
        # Desktop file written by Claude Code itself for its login callback
        "x-scheme-handler/claude-cli" = "claude-code-url-handler.desktop";
      };
    };
  };
}
