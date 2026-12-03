{lib, ...}: {
  imports = [
    ../../core
    ./apps.nix
    ./audio.nix
    ./bluetooth.nix
    ./desktop.nix
    ./display.nix
    ./persistence.nix
    ./yubikey.nix
  ];

  # Storage role
  storage.role = "workstation";

  # List secrets of the whole repo that need rotating at the start of each shell
  secretRotation.warn = true;

  # Workstations (especially laptops) retain auto-upgrade when online
  system.autoUpgrade.enable = lib.mkDefault true;

  features.backup.enable = lib.mkDefault true;

  features.sync = {
    enable = lib.mkDefault true;
    folders = {
      documents = {
        path = "/home/tghanken/Documents";
        id = "user-documents";
      };
      pictures = {
        path = "/home/tghanken/Pictures";
        id = "user-pictures";
      };
    };
  };
}
