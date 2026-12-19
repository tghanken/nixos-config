{
  pkgs,
  nixosConfigurations,
}: let
  keys = [
    "t1.lab-cache.actionable-internal.work-1:nSX56l7BSVxaywMn7XtG55h8UKsFbJDvcKIF5Sn+m4U="
    "t1.lab-cache.actionable-internal.work-2:OP5nI14b5bkKIe972E5UXxUou2dJVGG+gU/Vd04wCAI="
    "lab-cache.actionable-internal.work-1:hOKS0OTdb+W8DjNj0oQs6nqQmV172mbCWVuN1/ezS4I="
  ];
  oauth = "https://lab.actionable-internal.work/app/oauth";
  checkHost = name: let
    inherit (nixosConfigurations.${name}) config;
    inherit (config.services.stockhouse) proxy auth uploader;
    inherit (config.services) impermanence;
    inherit (config.nix) settings;
    directories =
      map (entry: entry.directory)
      (config.environment.persistence.${impermanence.hostPersistPath}.directories or []);
    pushCommand = builtins.toJSON ["stockhouse" "push" "--stdin"];
    # Stockhouse is paused (nix/services/stockhouse.nix) until the lab cache
    # runs on the new event log; flip with the module.
    active = false;
    hercules = name == "hercules";
    builds = active && hercules;
  in
    assert proxy.enable == active && !proxy.configureNix;
    assert (config.systemd.services ? stockhouse-proxy) == active;
    assert proxy.private.url == "https://lab-cache.actionable-internal.work/t/1/";
    assert proxy.private.trustedKeys == keys;
    assert builtins.all (key: builtins.elem key settings.trusted-public-keys == active) keys;
    assert settings.fallback && settings.connect-timeout == 1 && settings.download-attempts == 1;
    assert auth.requestTimeout == 15;
    assert builtins.all (path: builtins.elem path directories == (active && impermanence.enable))
    ["/etc/stockhouse" "/var/lib/stockhouse"];
    assert builtins.all (url: builtins.elem url settings.substituters) ([
        "https://cache.nixos.org/"
        "https://nix-community.cachix.org"
      ]
      ++ (pkgs.lib.optionals hercules [
        "https://cache.numtide.com"
        "https://gufo.cachix.org"
      ])
      ++ (pkgs.lib.optionals active [
        "http://127.0.0.1:8484"
      ]));
    assert builtins.elem "http://127.0.0.1:8484" settings.substituters == active;
    assert auth.enable == active && auth.store.mode == "sealed";
    assert auth.server == "https://lab.actionable-internal.work/";
    assert auth.clientId == "stockhouse-cli";
    assert auth.scopes == ["cache:read" "cache:write"];
    assert auth.endpoints
    == {
      authorization = "${oauth}/authorize";
      token = "${oauth}/token";
      deviceAuthorization = "${oauth}/device";
      revocation = "${oauth}/revoke";
    };
    assert uploader.enable == builds;
    assert (config.systemd.services ? stockhouse-uploader) == builds;
    assert (config.systemd.sockets ? stockhouse-push) == builds;
    assert !(settings ? post-build-hook);
    assert !builds || (uploader.backend == "server" && uploader.mode == "explicit");
    assert uploader.pushUsers == pkgs.lib.optional builds "tghanken";
    assert (pkgs.lib.hasInfix "export BLOOMERY_PUSH='${pushCommand}'"
      config.home-manager.users.tghanken.home.sessionVariablesExtra)
    == builds; true;
in
  assert builtins.all checkHost (builtins.attrNames nixosConfigurations); {
    stockhouse-hosts = pkgs.runCommand "stockhouse-hosts" {
      passthru.bloomery = ["STOCKHOUSE-CLIENT-HOSTS-001"];
    } "touch $out";
  }
