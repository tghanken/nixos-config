{pkgs, ...}: {
  # YubiKey & Smartcard daemon
  services.pcscd.enable = true;

  # Udev rules for YubiKey personalization
  services.udev.packages = [
    pkgs.yubikey-personalization
  ];

  # YubiKey management and age encryption tooling
  environment.systemPackages = with pkgs; [
    yubikey-manager
    age-plugin-yubikey
  ];
}
