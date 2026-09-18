_: {
  # Enable the X11 windowing system with Cinnamon desktop.
  services.xserver = {
    enable = true;
    displayManager.lightdm.enable = true;
    desktopManager.cinnamon.enable = true;
    xkb = {
      layout = "us";
      variant = "";
    };
  };

  # Suppress default GNOME terminal in favor of Ghostty
  programs.gnome-terminal.enable = false;

  home-manager.users.tghanken = {
    xresources.properties = {
      "Xcursor.size" = 16;
    };
  };
}
