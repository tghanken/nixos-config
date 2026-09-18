{pkgs, ...}: {
  # Printing support (CUPS)
  services.printing.enable = true;

  # Communication & Desktop system packages
  environment.systemPackages = with pkgs; [
    teams-for-linux
    zoom-us
    slack
    spotify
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
  };
}
