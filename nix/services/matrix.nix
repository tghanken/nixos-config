# Declarative Matrix stack: matrix-tuwunel homeserver behind nginx with
# .well-known discovery, agenix-managed registration token, impermanence
# persistence and Restic backup coverage.
#
# Layout on the host:
#   - tuwunel listens on 127.0.0.1:6167 (loopback only, never exposed directly)
#   - nginx terminates TLS (ACME) for matrix.<serverName> and proxies /_matrix/
#   - nginx serves /.well-known/matrix/{server,client} from <serverName> so
#     clients and federation resolve the homeserver automatically
#   - Element X works out of the box: Sliding Sync is built into modern
#     tuwunel, no separate sliding-sync proxy is needed
#
# Setup runbook: docs/runbooks/matrix.md
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkEnableOption mkOption mkIf types;
  cfg = config.services.matrix;
  backup = config.features.backup;
  secretsDir = ../core/secrets/secret_files;
  hasRegistrationToken = builtins.pathExists (secretsDir + "/matrix_registration_token.age");
  inherit (config.services.impermanence) hostPersistPath;

  matrixHostname = "matrix.${cfg.serverName}";

  # Runtime path (bind-mounted) and the real location under the persistent root.
  tuwunelDir = "/var/lib/private/tuwunel";
  tuwunelStateDir = "${hostPersistPath}${tuwunelDir}";

  # Keys must be quoted: Matrix expects literal "m.server" / "m.homeserver"
  # JSON keys, not nested attributes.
  wellKnownServer = builtins.toJSON {"m.server" = "${matrixHostname}:443";};
  wellKnownClient = builtins.toJSON {
    "m.homeserver".base_url = "https://${matrixHostname}";
  };
in {
  options.services.matrix = {
    enable = mkEnableOption "the Matrix stack (tuwunel homeserver + nginx + .well-known discovery)";

    # Required (no default): the upstream module types server_name as
    # nonEmptyStr, and letting that type check fail first produces a confusing
    # error instead of pointing at this option.
    serverName = mkOption {
      type = types.nonEmptyStr;
      example = "example.com";
      description = ''
        Matrix server name used in user and room IDs (@user:<serverName>).
        Also the domain nginx serves the /.well-known/matrix/* discovery
        documents from; the homeserver itself lives at matrix.<serverName>.
      '';
    };

    acmeEmail = mkOption {
      type = types.str;
      default = "";
      example = "admin@example.com";
      description = "Contact email for Let's Encrypt (ACME) certificate registration.";
    };

    serveWellKnown =
      mkEnableOption ''
        serving the /.well-known/matrix/* discovery documents from the apex
        <serverName> vhost (with its own ACME certificate). Disable when the
        apex domain is served elsewhere (e.g. a Cloudflare tunnel) that proxies
        /.well-known/matrix/* to this host instead.''
      // {default = true;};

    allowRegistration = mkEnableOption "token-gated registration (requires the matrix_registration_token secret)";

    allowFederation = mkOption {
      type = types.bool;
      default = true;
      description = "Whether the server federates with other Matrix servers. Set false for a strictly private, bridged-only deployment.";
    };

    trustedServers = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = ["matrix.org"];
      description = "Notary trusted key servers used to gather public keys of other servers.";
    };

    maxUploadSizeMB = mkOption {
      type = types.ints.positive;
      default = 50;
      description = "Maximum media upload size in MiB, applied to both tuwunel (max_request_size) and nginx (client_max_body_size).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.acmeEmail != "";
        message = "services.matrix.enable = true requires services.matrix.acmeEmail to be set for ACME certificate registration.";
      }
      {
        assertion = !(cfg.allowRegistration && !hasRegistrationToken);
        message = ''
          services.matrix.allowRegistration = true requires the registration token secret!
          Required secret file:
            - nix/core/secrets/secret_files/matrix_registration_token.age
          Create it with:
            just edit-secret matrix_registration_token
            just rekey-secrets
          The file must contain the raw token on a single line
          (e.g. generated with: openssl rand -hex 32).
        '';
      }
      {
        assertion = config.services.impermanence.enable && config.fileSystems ? "${hostPersistPath}";
        message = "services.matrix requires impermanence and the persistent host dataset (${hostPersistPath}) so the tuwunel database survives reboots.";
      }
      {
        assertion = config.features.backup.enable;
        message = "services.matrix requires features.backup: the dedicated tuwunel Restic job (the database is excluded from host-state) takes its repository and credentials from it.";
      }
      {
        assertion = config.security.acme.acceptTerms;
        message = "services.matrix manages ACME certificates; explicitly accept Let's Encrypt's terms in the host config (security.acme.acceptTerms = true, https://letsencrypt.org/repository).";
      }
    ];

    # Registration token: injected via a systemd credential (read by systemd
    # as root, exposed to the service at $CREDENTIALS_DIRECTORY) because the
    # tuwunel unit runs as a DynamicUser and cannot read /run/agenix itself.
    age.secrets.matrix_registration_token = mkIf (cfg.allowRegistration && hasRegistrationToken) {
      rekeyFile = secretsDir + "/matrix_registration_token.age";
    };

    services.matrix-tuwunel = {
      enable = true;
      settings.global =
        {
          server_name = cfg.serverName;
          # Loopback only: nginx on the same host is the sole entry point.
          address = ["127.0.0.1"];
          port = [6167];
          allow_registration = cfg.allowRegistration;
          allow_federation = cfg.allowFederation;
          trusted_servers = cfg.trustedServers;
          max_request_size = cfg.maxUploadSizeMB * 1024 * 1024;
        }
        // lib.optionalAttrs (cfg.allowRegistration && hasRegistrationToken) {
          # The token is staged by systemd as a credential for this unit (see
          # LoadCredential below): the DynamicUser sandbox cannot read
          # /run/agenix itself, and the token must never enter the Nix store or
          # the world-readable unit environment.
          registration_token_file = "/run/credentials/tuwunel.service/registration-token";
        };
    };

    # Do not override ExecStart here: the upstream tuwunel module already
    # defines it and systemd unit options merge strings with mergeEqualOption,
    # so a second definition would conflict.
    systemd.services.tuwunel = mkIf (cfg.allowRegistration && hasRegistrationToken) {
      # tuwunel reads the token file only at startup, so a redeploy with a new
      # token must restart the unit or the old token stays in effect. Tying
      # restartTriggers to the rekeyed secret makes the switch automatic.
      restartTriggers = [config.age.secrets.matrix_registration_token.file];
      serviceConfig.LoadCredential = "registration-token:${config.age.secrets.matrix_registration_token.path}";
    };

    # Persist the RocksDB database across the impermanent root (Tier 3). The
    # tuwunel unit runs as DynamicUser with StateDirectory, so systemd keeps
    # state in /var/lib/private/tuwunel and symlinks /var/lib/tuwunel to it:
    # persist the real path, not the symlink target. Mode 0700 is set on the
    # entry itself as well as on the parent via tmpfiles: systemd refuses to
    # start DynamicUser services whose /var/lib/private permissions it does
    # not control, and impermanence would otherwise create the parents 0755.
    environment.persistence.${hostPersistPath}.directories = [
      {
        directory = tuwunelDir;
        mode = "0700";
      }
    ];
    systemd.tmpfiles.rules = ["d /var/lib/private 0700 root root -"];

    # Consistent backups: copying open RocksDB files can produce a broken
    # database, and this is the server's only copy of its state. A dedicated
    # job stops tuwunel around the copy (the cleanup command runs even when
    # the backup fails); the live directory is excluded from the generic
    # host-state job so it is not copied inconsistently either.
    #
    # The lock wait is kept short on purpose: tuwunel is down for as long as
    # this job runs, and the shared repository can be exclusively locked by the
    # primary's prune. Waiting the usual 2h would keep the homeserver offline
    # that long; giving up after 15m restarts it and the next night retries.
    services.restic.backups = {
      host-state.exclude = [tuwunelStateDir];
      tuwunel = {
        inherit (backup) repository passwordFile environmentFile timerConfig;
        paths = [tuwunelStateDir];
        backupPrepareCommand = "systemctl stop tuwunel";
        backupCleanupCommand = "systemctl start tuwunel";
        extraBackupArgs = ["--tag" "tuwunel" "--retry-lock" "15m"];
        initialize = true;
      };
    };

    # Plain definitions so these merge with host-defined ports (list options
    # concatenate across modules); mkDefault here would be silently discarded.
    networking.firewall.allowedTCPPorts = [80 443];
    security.acme.defaults.email = lib.mkDefault cfg.acmeEmail;

    services.nginx = {
      enable = true;

      # The vhosts below use ACME over the HTTP-01 challenge on port 80 and
      # serve TLS on 443 (including federation, which resolves via
      # .well-known and connects on 443 rather than the legacy 8448).
      recommendedProxySettings = true;
      recommendedTlsSettings = true;

      # Homeserver vhost: everything under /_matrix/ goes to tuwunel on loopback.
      virtualHosts.${matrixHostname} = {
        enableACME = true;
        forceSSL = true;
        locations."/_matrix/" = {
          proxyPass = "http://127.0.0.1:6167";
          extraConfig = ''
            client_max_body_size ${toString cfg.maxUploadSizeMB}m;
            # Matrix clients long-poll /sync (and Sliding Sync for Element X):
            # don't buffer and keep connections open long enough.
            proxy_buffering off;
            proxy_read_timeout 1h;
          '';
        };
      };

      # Apex vhost: discovery documents only. Clients (Element X reads
      # /.well-known/matrix/client automatically) and federation servers resolve
      # the homeserver from here. Skipped when the apex is served elsewhere
      # (serveWellKnown = false): requesting a certificate for a domain whose
      # DNS does not point here would fail repeatedly.
      virtualHosts.${cfg.serverName} = mkIf cfg.serveWellKnown {
        enableACME = true;
        forceSSL = true;
        locations = {
          "= /.well-known/matrix/server" = {
            return = "200 '${wellKnownServer}'";
            extraConfig = ''
              default_type application/json;
              add_header Access-Control-Allow-Origin *;
            '';
          };
          "= /.well-known/matrix/client" = {
            return = "200 '${wellKnownClient}'";
            extraConfig = ''
              default_type application/json;
              add_header Access-Control-Allow-Origin *;
            '';
          };
        };
      };
    };
  };
}
