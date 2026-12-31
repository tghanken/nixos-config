{
  pkgs,
  base,
  verify,
  shared,
  verification,
}: let
  inherit (pkgs) lib;
  browser = "lab-private-browser";
  oauth = "https://lab.actionable-internal.work/app/oauth/1";
  proxyUrl = "http://127.0.0.1:8484";
  pilot = base.services.stockhouse;
  # False while Stockhouse is paused (checked by stockhouse.test.nix).
  active = pilot.auth.enable;
  client = c: let
    inherit (c.services.stockhouse) auth proxy uploader;
    inherit (c.services) impermanence;
    persisted = map (entry: entry.directory) c.environment.persistence.${impermanence.hostPersistPath}.directories;
  in
    assert auth.enable == active && auth.server == "https://lab.actionable-internal.work/";
    assert auth.clientId == "stockhouse-cli" && auth.scopes == ["cache:read" "cache:write"];
    assert auth.endpoints
    == {
      authorization = "${oauth}/authorize";
      token = "${oauth}/token";
      deviceAuthorization = "${oauth}/device";
      revocation = "${oauth}/revoke";
    };
    assert auth.store.mode == "sealed" && !auth.store.createKey;
    assert auth.store == (pilot.auth.store // {createKey = false;});
    assert !(c.systemd.services ? stockhouse-token-key);
    assert lib.all (path: builtins.elem path persisted == active) ["/etc/stockhouse" "/var/lib/stockhouse"];
    assert proxy.enable == active && proxy.private.url == "https://lab-cache.actionable-internal.work/t/1/";
    assert proxy.private.trustedKeys == pilot.proxy.private.trustedKeys;
    assert c.nix.settings.trusted-public-keys == base.nix.settings.trusted-public-keys;
    assert c.nix.settings.fallback && !(c.nix.settings ? post-build-hook);
    assert !active || (uploader.backend == "server" && uploader.mode == "explicit");
    assert uploader.protocol == "v2";
    assert !c.system.autoUpgrade.enable && !(c.systemd.timers ? nixos-upgrade); true;
  automatic = wanted: c: let
    enabled = active && wanted;
    inherit (c.services.stockhouse) uploader lease;
    inherit (c.systemd) services sockets timers;
    has = set: name: builtins.hasAttr name set == enabled;
  in
    assert uploader.enable == enabled && lease.enable == enabled;
    assert uploader.pushUsers == lib.optional enabled "tghanken";
    assert (lib.hasInfix "export BLOOMERY_PUSH=" c.home-manager.users.tghanken.home.sessionVariablesExtra) == enabled;
    assert lib.all (has services) ["stockhouse-uploader" "stockhouse-push@" "stockhouse-lease"];
    assert has sockets "stockhouse-push";
    assert lib.all (has timers) ["stockhouse-lease" "stockhouse-lease-daily" "stockhouse-lease-switch"];
    assert has c.system.activationScripts "stockhouse-lease";
    assert (services ? stockhouse-proxy) == active;
    assert !active || services.stockhouse-proxy.wantedBy == lib.optional enabled "multi-user.target";
    assert c.nix.settings.substituters == builtins.filter (s: enabled || s != proxyUrl) base.nix.settings.substituters;
    assert builtins.elem proxyUrl c.nix.settings.substituters == enabled; true;
  rules = c: lib.last (lib.splitString " " c.systemd.services.lab.serviceConfig.ExecStartPre);
  closed = rules base;
  open = verify.system.build.labBrowserOpen;
  route = c: let
    service = c.systemd.services.${browser};
    unchanged = name: c.systemd.units."${name}.service".unit == base.systemd.units."${name}.service".unit;
  in
    assert lib.all unchanged ["lab" "web"];
    assert rules c == closed && "${c.system.build.labBrowserClosed}" == closed;
    assert c.networking.hosts == base.networking.hosts;
    assert c.security.pki.certificates == base.security.pki.certificates;
    assert c.security.pki.certificateFiles == base.security.pki.certificateFiles;
    assert service.wantedBy == [] && service.requiredBy == [] && service.wants == [] && service.requires == [];
    assert service.after == ["lab.service"] && service.unitConfig.StopPropagatedFrom == "lab.service";
    assert service.serviceConfig.ExecStartPre == "${c.systemd.package}/bin/systemctl is-active --quiet lab.service";
    assert "${c.environment.etc."lab-private-browser/closed.nft".source}" == closed;
    assert service.serviceConfig.Type == "oneshot" && service.serviceConfig.RemainAfterExit;
    assert service.serviceConfig.ExecStart == "${pkgs.nftables}/bin/nft -f ${open}";
    assert service.serviceConfig.ExecStopPost == "${pkgs.nftables}/bin/nft -f ${closed}"; true;
  conflicting = verification.extendModules {modules = [{features.vms.lab.hostPorts = [443];}];};
in {
  lab-client = assert client verify && client shared;
  assert automatic false verify && automatic true shared;
    pkgs.runCommand "lab-client" {
      passthru.bloomery = ["STOCKHOUSE-CLIENT-HOSTS-003" "STOCKHOUSE-CLIENT-HOSTS-004"];
    } "touch $out";

  lab-private-browser = assert !(base.systemd.services ? lab-private-browser);
  assert route verify && route shared;
  assert lib.any (a: !a.assertion && lib.hasInfix "without a local Stockhouse route" a.message) conflicting.config.assertions;
    pkgs.runCommand "lab-private-browser" {
      passthru.bloomery = ["STOCKHOUSE-CLIENT-HOSTS-005"];
    } ''
      cat >expected <<'END'
      iifname "br-lab" ip saddr 10.77.0.2 ip daddr 10.77.0.1 tcp sport 443 ct direction reply ct state established accept
      oifname "br-lab" ip saddr 10.77.0.1 ip daddr 10.77.0.2 tcp dport 443 meta skuid "tghanken" ct direction original ct state { new, established } accept
      END
      diff ${closed} ${open} >delta || test $? = 1
      sed -n 's/^> *//p' delta | diff expected -
      if grep -q '^<' delta; then exit 1; fi
      install -Dm444 ${open} $out/open.nft
      install -Dm444 ${closed} $out/closed.nft
    '';

  lab-browser-lifecycle = import ./lab-browser-lifecycle.test.nix {
    inherit pkgs closed;
    unit = verify.systemd.units."lab-private-browser.service".unit;
  };
}
