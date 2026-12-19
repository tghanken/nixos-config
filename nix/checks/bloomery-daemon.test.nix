{
  pkgs,
  nixosConfigurations,
}: let
  inherit (pkgs) lib;
  inherit (nixosConfigurations.hercules) config;
  socket = "/run/bloomery/daemon.sock";
  gid = config.users.groups.bloomery.gid;
  service = config.systemd.services.bloomery-daemon.serviceConfig;
  userServices = config.home-manager.users.tghanken.systemd.user.services;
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
  # One system daemon, owned by its own user, opened to a fixed-gid group.
  assert gid != null;
  assert service.User == "bloomery-daemon" && service.Group == "bloomery";
  assert lib.hasInfix "--socket ${socket}" service.ExecStart;
  assert config.systemd.tmpfiles.settings."10-bloomery-daemon"."/run/bloomery".d.mode == "0750";
  assert builtins.elem "bloomery" config.users.users.tghanken.extraGroups;
  assert !(userServices ? bloomery-daemon);
  assert containers != [];
  assert builtins.all checkContainer containers; {
    bloomery-daemon-hosts = pkgs.runCommand "bloomery-daemon-hosts" {
      passthru.bloomery = ["RUNNER-REGISTRATION-CONTAINERS-005"];
    } "touch $out";
  }
