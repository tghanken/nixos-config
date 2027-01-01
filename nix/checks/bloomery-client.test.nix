{
  pkgs,
  bloomery,
  nixosConfigurations,
  hosts,
  socket,
}: let
  inherit (pkgs) lib;
  checkHost = name: let
    host = nixosConfigurations.${name};
    c = host.config;
    packages = bloomery.packages.${host.pkgs.stdenv.hostPlatform.system};
  in {
    member = builtins.elem "bloomery" c.users.users.tghanken.extraGroups;
    session = c.environment.sessionVariables.BLOOMERY_DAEMON_SOCKET or null == socket;
    shell = c.environment.variables.BLOOMERY_DAEMON_SOCKET or null == socket;
    package = builtins.elem packages.bloomery-wrapped c.environment.systemPackages;
  };
  failures =
    lib.concatMap (
      name:
        map (key: "${name}.${key}") (builtins.attrNames (lib.filterAttrs (_: ok: !ok) (checkHost name)))
    )
    hosts
    ++ lib.optional (!(lib.all noSocket (builtins.attrValues otherHosts))) "otherHosts";
  otherHosts = removeAttrs nixosConfigurations hosts;
  noSocket = host:
    !(host.config.environment.sessionVariables ? BLOOMERY_DAEMON_SOCKET)
    && !(host.config.environment.variables ? BLOOMERY_DAEMON_SOCKET);
in
  assert lib.assertMsg (failures == []) "Bloomery client checks failed: ${lib.concatStringsSep " " failures}";
    pkgs.runCommand "bloomery-client-hosts" {
      passthru.bloomery = [
        "SERVICES-UNITS-BLOOMERY-003"
        "SERVICES-UNITS-BLOOMERY-004"
        "SERVICES-UNITS-BLOOMERY-005"
        "SERVICES-UNITS-BLOOMERY-006"
      ];
    } "touch $out"
