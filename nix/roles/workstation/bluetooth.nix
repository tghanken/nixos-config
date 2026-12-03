_: {
  # Bluetooth hardware support
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
    settings = {
      General = {
        Experimental = true;
      };
      Policy = {
        AutoEnable = "true";
      };
    };
  };

  boot.kernelParams = [
    "btusb.enable_autosuspend=0"
  ];

  # Host persistence for paired Bluetooth devices
  environment.persistence."/persist/host".directories = [
    "/var/lib/bluetooth"
  ];
}
