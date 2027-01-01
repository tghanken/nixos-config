{
  pkgs,
  bloomery,
  nixosConfigurations,
}: let
  inherit (pkgs) lib;
  inherit (nixosConfigurations.hercules) config;
  socket = "/run/bloomery/daemon.sock";
  gid = config.users.groups.bloomery.gid;
  limits = {
    hercules = {
      admission = {
        maxBuildJobs = 32;
        maxSlotsPerLease = 12;
        maxEvalUnits = 20;
        plannerEvalWeight = 4;
        maxTotal = 64;
      };
      pressure = {
        ioFullHighPercent = 100;
        ioFullLowPercent = 99;
        availableLowPercent = 10;
        availableHighPercent = 14;
        memorySomeHighPercent = 20;
        memorySomeLowPercent = 10;
        holdDownMs = 30000;
      };
    };
    pegasus = {
      admission = {
        maxBuildJobs = 12;
        maxSlotsPerLease = 6;
        maxEvalUnits = 8;
        plannerEvalWeight = 4;
      };
      pressure = {
        availableLowPercent = 15;
        availableHighPercent = 20;
      };
    };
  };
  checkHost = name: settings: let
    host = nixosConfigurations.${name};
    c = host.config;
    packages = bloomery.packages.${host.pkgs.stdenv.hostPlatform.system};
    expected = (host.pkgs.formats.toml {}).generate "bloomery-daemon.toml" settings;
    service = c.systemd.services.bloomery-daemon;
    unit = service.serviceConfig;
    listener = c.systemd.sockets.bloomery-daemon;
    directory = c.systemd.tmpfiles.settings."10-bloomery-daemon"."/run/bloomery".d;
  in {
    identity = unit.User == "bloomery-daemon" && unit.Group == "bloomery";
    systemOnly = !(c.home-manager.users.tghanken.systemd.user.services ? bloomery-daemon);
    command = unit.ExecStart == "${packages.bloomery}/bin/bloomery daemon serve --socket ${socket} --config ${expected}";
    activation = builtins.elem "sockets.target" listener.wantedBy && builtins.elem "bloomery-daemon.socket" service.requires;
    address = listener.listenStreams == [socket];
    access = listener.socketConfig.SocketGroup == "bloomery" && listener.socketConfig.SocketMode == "0660";
    persistent = directory.mode == "0750" && directory.group == "bloomery" && !(unit ? RuntimeDirectory);
  };
  failures = lib.concatLists (lib.mapAttrsToList (
      name: settings:
        map (key: "${name}.${key}") (builtins.attrNames (lib.filterAttrs (_: ok: !ok) (checkHost name settings)))
    )
    limits);
  checkContainer = name: let
    container = config.containers.${name};
    inner = container.config;
    mount = container.bindMounts."/run/bloomery";
    checkRunner = runner: let
      env = inner.systemd.services."github-runner-${runner}".environment;
      unit = inner.systemd.services."github-runner-${runner}".serviceConfig;
    in
      assert env.BLOOMERY_DAEMON_SOCKET == socket;
      assert env.BLOOMERY_DAEMON_PRIORITY == "normal";
      assert builtins.elem "bloomery" unit.SupplementaryGroups;
      assert builtins.elem "/run/bloomery" unit.BindPaths; true;
  in
    assert container.privateUsers == "no";
    assert mount.hostPath == "/run/bloomery" && mount.isReadOnly;
    assert inner.users.groups.bloomery.gid == gid;
    assert builtins.elem "bloomery" inner.users.users.github-runner.extraGroups;
    assert config.systemd.services."container@${name}".preStart != "";
      builtins.all checkRunner (builtins.attrNames inner.services.github-runners);
  containers = builtins.filter (lib.hasPrefix "github-runners-") (builtins.attrNames config.containers);
in
  assert lib.assertMsg (failures == [])
  "Bloomery checks failed: ${lib.concatStringsSep " " failures}";
  assert gid != null;
  assert containers != [];
  assert builtins.all checkContainer containers; {
    bloomery-client-hosts = import ./bloomery-client.test.nix {
      inherit pkgs bloomery nixosConfigurations socket;
      hosts = builtins.attrNames limits;
    };
    bloomery-daemon-hosts = pkgs.runCommand "bloomery-daemon-hosts" {
      passthru.bloomery = [
        "RUNNER-REGISTRATION-CONTAINERS-005"
        "SERVICES-UNITS-BLOOMERY-001"
        "SERVICES-UNITS-BLOOMERY-002"
        "SERVICES-UNITS-BLOOMERY-007"
        "SERVICES-UNITS-BLOOMERY-008"
      ];
    } "touch $out";
  }
