{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.services.tailscale_user;
  null_path = /dev/null;
  null_str = "";
in {
  options.services.tailscale_user = {
    auth_key_path = mkOption {
      type = types.path;
      description = "Tailscale auth key file";
      default = null_path;
    };
    auth_key = mkOption {
      type = types.str;
      description = "Tailscale auth key";
      default = null_str;
    };
  };

  config = {
    # make the tailscale command usable to users
    environment.systemPackages = [pkgs.tailscale];

    # enable the tailscale service
    services.tailscale.enable = true;

    environment.persistence."/persist/host" = {
      directories = [
        "/var/lib/tailscale"
      ];
    };

    # assert that only one of auth_key_path or auth_key is set
    assertions = [
      {
        assertion = (cfg.auth_key_path != null_path) != (cfg.auth_key != null_str);
        message = "Exactly one of `auth_key_path` or `auth_key` must be set";
      }
    ];

    # create a oneshot job to authenticate to Tailscale
    systemd.services.tailscale-autoconnect = let
      auth_key =
        if cfg.auth_key_path != null_path
        then "$(cat ${cfg.auth_key_path})"
        else cfg.auth_key;
    in {
      description = "Automatic connection to Tailscale";

      # make sure tailscale is running before trying to connect to tailscale
      after = ["network-pre.target" "tailscale.service"];
      wants = ["network-pre.target" "tailscale.service"];
      wantedBy = ["multi-user.target"];

      # set this service as a oneshot job
      serviceConfig.Type = "oneshot";

      # have the job run this shell script
      script = with pkgs; ''
        # wait for tailscaled to settle
        sleep 2

        # check if we are already authenticated to tailscale
        status="$(${tailscale}/bin/tailscale status -json | ${jq}/bin/jq -r .BackendState)"
        if [ $status = "Running" ]; then # if so, then do nothing
          exit 0
        fi

        # otherwise authenticate with tailscale
        timeout 10 ${tailscale}/bin/tailscale up --timeout=10s -authkey ${auth_key} --ssh || echo "WARNING: Failed to connect to Tailscale with authkey; run 'tailscale up' manually." >&2
        exit 0
      '';
    };

    # setup the firewall to allow traffic through Tailscale's network
    networking.firewall = {
      # enable the firewall
      enable = true;

      # always allow traffic from your Tailscale network
      trustedInterfaces = ["tailscale0"];

      # allow the Tailscale UDP port through the firewall
      allowedUDPPorts = [config.services.tailscale.port];
    };
  };

  config.age.secrets.tailscale_key.rekeyFile = ./secrets/secret_files/tailscale_key.age;
  config.services.tailscale_user.auth_key_path = config.age.secrets.tailscale_key.path;
}
