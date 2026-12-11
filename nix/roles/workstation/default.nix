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

  # Workstations have Wi-Fi: NetworkManager manages all links exclusively
  # (systemd-networkd would fight it for DHCP and wireless associations).
  networking.networkmanager.enable = true;
  networking.useNetworkd = false;

  # Wi-Fi/Ethernet connection profiles (PSKs, static configs) survive reboots
  environment.persistence."/persist/host".directories = [
    "/etc/NetworkManager/system-connections"
  ];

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
