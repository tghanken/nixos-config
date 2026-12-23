{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  inherit (config.services) stockhouse impermanence;
  inherit (stockhouse) proxy auth;
  listen = "${proxy.address}:${toString proxy.port}";
  # The module exposes only the OAuth timeout. Set the proxy's own connect
  # and per-read timeout in its TOML, reusing the module's sealed credential.
  # 2 s cut off NAR streams through the tunnel (first byte took about 2.3 s),
  # so Nix got a 503 and disabled the cache for 60 s. After any failure Nix
  # already skips the cache for 60 s, which bounds the stall when the lab is down.
  proxyConfig = (pkgs.formats.toml {}).generate "stockhouse-proxy.toml" {
    version = 1;
    inherit listen;
    inherit (proxy) priority;
    request_timeout_secs = 15;
    private = {
      inherit (proxy.private) url;
      trusted_keys = proxy.private.trustedKeys;
      credential.server = "${auth.configFile}";
    };
  };
  # Set to true to switch the proxy, sign-in and uploader off on every host
  # (with `active` in nix/checks/stockhouse.test.nix); the sealed tokens and
  # upload queue below are kept meanwhile.
  paused = false;
  active = !paused;
  server = "https://lab.actionable-internal.work/";
  oauth = "${server}app/oauth";
  # Guests on this host that serve a name over TLS from their own authority
  # (features.vms, only where lab-vm.nix is imported). Only the services that
  # talk to the cache trust it, never the system.
  guestRoots =
    map (vm: vm.hostRootCert)
    (lib.filter (vm: vm.enable && vm.hostNames != [] && vm.hasHostRootCert)
      (lib.attrValues (config.features.vms or {})));
  trust = lib.mkIf (guestRoots != []) {
    SSL_CERT_FILE = "${pkgs.cacert.override {extraCertificateFiles = guestRoots;}}/etc/ssl/certs/ca-bundle.crt";
  };
in {
  imports = [inputs.stockhouse.nixosModules.default];

  services.stockhouse = {
    proxy = {
      enable = active;
      configureNix = false; # The module would force the proxy as the only cache.
      # Ask cache.nixos.org (40) first: most lookups are upstream paths, and
      # every lab miss is a billed object read plus latency.
      priority = 50;
      private = {
        url = "https://lab-cache.actionable-internal.work/t/1/";
        trustedKeys = [
          "t1.lab-cache.actionable-internal.work-1:nSX56l7BSVxaywMn7XtG55h8UKsFbJDvcKIF5Sn+m4U="
          "t1.lab-cache.actionable-internal.work-2:OP5nI14b5bkKIe972E5UXxUou2dJVGG+gU/Vd04wCAI="
          "lab-cache.actionable-internal.work-1:hOKS0OTdb+W8DjNj0oQs6nqQmV172mbCWVuN1/ezS4I="
        ];
      };
    };
    auth = {
      enable = active;
      inherit server;
      # Issuing a token waits for the cache to see the grant, which can take
      # several seconds when the server reopens an idle database.
      requestTimeout = 15;
      clientId = "stockhouse-cli";
      scopes = ["cache:read" "cache:write"];
      store.mode = "sealed";
      endpoints = {
        authorization = "${oauth}/authorize";
        token = "${oauth}/token";
        deviceAuthorization = "${oauth}/device";
        revocation = "${oauth}/revoke";
      };
    };
    uploader = lib.mkIf (active && config.networking.hostName == "hercules") {
      enable = true;
      backend = "server";
      mode = "explicit";
      # Uploads are bound by upstream bandwidth; level 19 trades CPU for bytes.
      zstdLevel = 19;
      pushUsers = [impermanence.user];
    };
  };

  home-manager.users.${impermanence.user}.home.sessionVariablesExtra = lib.mkIf stockhouse.uploader.enable ''
    export BLOOMERY_PUSH='["stockhouse","push","--stdin"]'
  '';

  systemd.services = lib.mkIf active (lib.mkMerge [
    {
      stockhouse-proxy = {
        environment = trust;
        serviceConfig.ExecStart =
          lib.mkForce "${stockhouse.package}/bin/stockhouse proxy --config ${proxyConfig}";
      };
    }
    (lib.mkIf stockhouse.uploader.enable {stockhouse-uploader.environment = trust;})
    (lib.mkIf stockhouse.lease.enable {stockhouse-lease.environment = trust;})
  ]);

  nix.settings = lib.mkIf active {
    substituters = lib.mkAfter ["http://${listen}"];
    trusted-public-keys = proxy.private.trustedKeys;
  };

  # Keep the sealing key, sealed tokens and upload queue across root rollback.
  # While paused the directories are not mounted, but their contents stay in
  # the persist volume for resuming (and no dir names the missing user).
  environment.persistence.${impermanence.hostPersistPath}.directories = lib.mkIf (active && impermanence.enable) [
    {
      directory = "/etc/stockhouse";
      mode = "0700";
    }
    {
      directory = "/var/lib/stockhouse";
      user = "stockhouse";
      group = "stockhouse";
    }
  ];
}
