# Process declarations for the isolated NixOS render checks. The host activation
# requirements are documented in the SERVICES specification.
{
  health = {
    package,
    container,
    units,
    settings,
  }: {
    identity.name = "runner-health";
    identity.version = package.version;
    process = {
      inherit package;
      executable = "bin/github-runner-health";
      argv = [container] ++ units;
      environment = {
        WINDOW_SEC = toString settings.windowSec;
        COOLDOWN_SEC = toString settings.cooldownSec;
      };
    };
  };

  proxy = {
    package,
    settings,
  }: {
    identity.name = "model-proxy";
    identity.version = package.version;
    process = {
      inherit package;
      executable = "lib/systemd/systemd-socket-proxyd";
      argv = ["${settings.listenAddress}:${toString settings.port}"];
    };
  };

  restic = {
    package,
    settings,
    lib,
  }: {
    identity.name = "restic-rest-server";
    identity.version = package.version;
    process = {
      inherit package;
      executable = "bin/rest-server";
      argv =
        ["--path" settings.dataDir]
        ++ lib.optional settings.appendOnly "--append-only"
        ++ lib.optional settings.prometheus "--prometheus"
        ++ settings.extraFlags;
    };
  };
}
