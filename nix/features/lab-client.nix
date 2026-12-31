{
  base,
  verify,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.features.vms) lab;
  inherit (config.system) build;
  # False while Stockhouse is paused; the lab clients stay off with it.
  active = base.services.stockhouse.auth.enable;
  oauth = "https://lab.actionable-internal.work/app/oauth/1";
  nft = "${pkgs.nftables}/bin/nft -f";
in {
  assertions = [
    {
      assertion =
        config.networking.hostName
        == "hercules"
        && config.services.impermanence.user == "tghanken"
        && lab.enable
        && lab.subnet == 0
        && lab.hostPorts == []
        && lab.hostNames == []
        && !lab.hasHostRootCert;
      message = "Private browser access requires the Hercules lab bridge without a local Stockhouse route.";
    }
  ];

  # An automatic rebuild selects the normal, unscoped client.
  system.autoUpgrade.enable = lib.mkForce false;
  services.stockhouse = {
    auth = {
      store.createKey = false;
      endpoints = lib.mkForce {
        authorization = "${oauth}/authorize";
        token = "${oauth}/token";
        deviceAuthorization = "${oauth}/device";
        revocation = "${oauth}/revoke";
      };
    };
    uploader = {
      enable = lib.mkForce (active && !verify);
      pushUsers = lib.mkIf verify (lib.mkForce []);
      protocol = "v2";
    };
    lease.enable = active && !verify;
  };

  # The first two signed copies are explicit. Keep other builds off the
  # proxy even while it is running for those copies.
  nix.settings.substituters =
    lib.mkIf verify (lib.mkForce
      (builtins.filter (url: url != "http://127.0.0.1:8484") base.nix.settings.substituters));
  systemd.services.stockhouse-proxy = lib.mkIf (active && verify) {wantedBy = lib.mkForce [];};

  # Requisite would also restart the exception when the VM restarts.
  # Check liveness without pulling in a start job. Propagate only stops.
  environment.etc."lab-private-browser/closed.nft".source = build.labBrowserClosed;
  systemd.services.lab-private-browser = {
    description = "Temporarily allow private HTTPS from the Hercules desktop to the lab";
    after = ["lab.service"];
    unitConfig.StopPropagatedFrom = "lab.service";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStartPre = "${config.systemd.package}/bin/systemctl is-active --quiet lab.service";
      ExecStart = "${nft} ${build.labBrowserOpen}";
      ExecStopPost = "${nft} ${build.labBrowserClosed}";
      NoNewPrivileges = true;
      CapabilityBoundingSet = ["CAP_NET_ADMIN"];
    };
  };
}
