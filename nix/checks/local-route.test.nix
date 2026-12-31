{
  pkgs,
  nixosConfigurations,
}: let
  inherit (pkgs) lib;
  inherit (nixosConfigurations) hercules;
  name = "lab-cache.actionable-internal.work";
  # No Stockhouse service exists while it is paused (nix/services/stockhouse.nix).
  active = hercules.config.services.stockhouse.proxy.enable;
  units = lib.optionals active ["stockhouse-lease" "stockhouse-proxy" "stockhouse-uploader"];
  with' = vm: (hercules.extendModules {modules = [{features.vms.lab = vm;}];}).config;
  inherit (hercules) config;
  # A stand-in for the guest's authority.
  root = pkgs.runCommand "test-root.crt" {nativeBuildInputs = [pkgs.openssl];} ''
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
      -keyout /dev/null -out $out -subj "/CN=Test Local Authority"
  '';
  mapped = with' {
    hostNames = lib.mkForce [name];
    hostRootCert = lib.mkForce root;
  };
  unmapped = with' {hostNames = lib.mkForce [];};
  uncertified = hercules.extendModules {
    modules = [{features.vms.lab.hostNames = lib.mkForce [name];}];
  };
  open = with' {hostPorts = lib.mkForce [443];};
  closed = with' {hostPorts = lib.mkForce [];};
  # "+<nft> -f <rules>"
  rules = config': vm: lib.last (lib.splitString " " config'.systemd.services.${vm}.serviceConfig.ExecStartPre);
  trusting = config':
    lib.attrNames (lib.filterAttrs (_: unit: unit.environment ? SSL_CERT_FILE) config'.systemd.services);
  missingRoot = config':
    builtins.any (a: !a.assertion && lib.hasInfix "needs hostRootCert" a.message) config'.assertions;
  bundle = mapped.systemd.services.stockhouse-proxy.environment.SSL_CERT_FILE;
  # The bundle holds the guest's root and still the public ones.
  checkBundle = lib.optionalString active ''
    openssl verify -CAfile ${bundle} ${root}
    ! openssl verify -CAfile ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt ${root}
    (($(grep -c 'BEGIN CERTIFICATE' ${bundle}) > 100))
  '';
in
  # The port is opened only by declaring it, and no other guest has one.
  assert builtins.elem config.features.vms.lab.hostPorts [[] [443]];
  assert config.features.vms.web.hostPorts == [] && config.features.vms.web.hostNames == [];
  assert rules config "lab"
  == rules (
    if config.features.vms.lab.hostPorts == []
    then closed
    else open
  ) "lab";
  assert rules open "web" == rules closed "web";
  # Only the private cache name may be mapped, and only to the lab guest.
  assert builtins.all (n: n == name) config.features.vms.lab.hostNames;
  assert lib.hasPrefix "https://${name}/" config.services.stockhouse.proxy.private.url;
  assert (config.networking.hosts."10.77.0.2" or []) == config.features.vms.lab.hostNames;
  assert mapped.networking.hosts."10.77.0.2" == [name];
  assert !(unmapped.networking.hosts ? "10.77.0.2");
  assert removeAttrs mapped.networking.hosts ["10.77.0.2"] == unmapped.networking.hosts;
  # The guest's authority is trusted by the three cache services only.
  assert trusting unmapped == [];
  assert trusting mapped == units;
  assert builtins.all (unit: mapped.systemd.services.${unit}.environment.SSL_CERT_FILE == bundle) units;
  assert builtins.all (unit: mapped.systemd.services.${unit}.serviceConfig.User == "stockhouse") units;
  assert mapped.security.pki.certificates == unmapped.security.pki.certificates;
  assert mapped.security.pki.certificateFiles == unmapped.security.pki.certificateFiles;
  # A name without a root does not build.
  assert missingRoot uncertified.config;
  assert !(missingRoot mapped) && !(missingRoot config); {
    local-route =
      pkgs.runCommand "local-route" {
        passthru.bloomery = ["STOCKHOUSE-CLIENT-HOSTS-002"];
        nativeBuildInputs = [pkgs.openssl];
      } ''
        cat >expected <<'END'
        iifname "br-lab" ip saddr 10.77.0.2 tcp sport 443 ct state established accept
        ip daddr 10.77.0.2 tcp dport 443 meta skuid "stockhouse" accept
        END
        diff ${rules closed "lab"} ${rules open "lab"} | sed -n 's/^> *//p' >added || true
        diff expected added
        [[ $(diff ${rules closed "lab"} ${rules open "lab"} | grep -c '^<') == 0 ]]
        # Each accept comes before the drop that would otherwise take the packet.
        line() { grep -nF -- "$1" ${rules open "lab"} | head -1 | cut -d: -f1; }
        (($(line 'tcp sport 443') < $(line 'iifname "br-lab" drop')))
        (($(line 'tcp dport 443') < $(line 'ip daddr 10.77.0.2 drop')))
        ! grep -q 443 ${rules open "web"}

        ${checkBundle}

        # vm-network.sh loads these rules and probes them as two users.
        install -Dm444 ${rules open "lab"} $out/lab.nft
      '';
  }
