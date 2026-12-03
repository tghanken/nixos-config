_: {
  # Sound with PipeWire
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # WirePlumber state: chosen default output/input (default-nodes), device profiles and
  # ports (default-routes), and per-app volumes (stream-properties).
  environment.persistence."/persist/user".users.tghanken.directories = [
    ".local/state/wireplumber"
  ];
}
