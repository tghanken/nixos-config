# Bloomery machine admission daemon (hercules only). `bloomery check` runs that set
# BLOOMERY_DAEMON_SOCKET=/run/bloomery/daemon.sock lease Nix evaluations and batched
# builds from it, so concurrent agents and CI jobs share the machine instead of each
# sizing itself. The daemon is one system service: members of the `bloomery` group
# connect, and the runner containers bind-mount the socket directory.
{
  inputs,
  pkgs,
  ...
}: let
  bloomery = inputs.bloomery.packages.${pkgs.stdenv.hostPlatform.system}.bloomery;

  socketDir = "/run/bloomery";
  socket = "${socketDir}/daemon.sock";
  # Fixed so the runner containers can give their jobs the same group.
  gid = 2950;

  # Admission for 32 cores and about 125 GiB of RAM.
  daemonConfig = (pkgs.formats.toml {}).generate "bloomery-daemon.toml" {
    admission = {
      maxBuildJobs = 32; # sum of --max-jobs over every admitted batched build
      maxEvalUnits = 20; # planner evals weigh 4, so at most 5 plan evaluations run at once
      plannerEvalWeight = 4;
      maxTotal = 64;
    };
    # Strain limits a check to one lease and a build to one job. It starts when any
    # high limit is crossed (available falls to the low limit) and clears once every
    # signal is back past its low limit (available above the high limit) for holdDownMs.
    pressure = {
      # I/O full avg60 sits at 15-28% for hours on this NVMe while the CPU idles, so
      # strain only on real saturation; the old 20/10 throttled every run and wasted CPU.
      ioFullHighPercent = 40;
      ioFullLowPercent = 25;
      # Memory is the real risk: MemAvailable fell to 4.6 GiB on 2026-12-18. Strain at
      # about 19 GiB available and clear above about 27 GiB, early enough to stop new
      # leases before earlyoom has to act.
      availableLowPercent = 15;
      availableHighPercent = 22;
      memorySomeHighPercent = 20;
      memorySomeLowPercent = 10;
      holdDownMs = 30000;
    };
  };

  # The daemon binds its socket owner-only (0600). Open it to the group once it
  # appears; until then a client cannot connect and runs without admission.
  # TODO: switch to a systemd socket unit (SocketGroup/SocketMode) once the pinned
  # Bloomery serves an inherited socket-activation listener.
  openSocket = pkgs.writeShellScript "bloomery-daemon-open-socket" ''
    for _ in $(${pkgs.coreutils}/bin/seq 100); do
      if [ -S ${socket} ]; then
        exec ${pkgs.coreutils}/bin/chmod 0660 ${socket}
      fi
      ${pkgs.coreutils}/bin/sleep 0.1
    done
    echo "bloomery daemon socket ${socket} did not appear" >&2
    exit 1
  '';
in {
  users.groups.bloomery = {inherit gid;};
  users.users.bloomery-daemon = {
    isSystemUser = true;
    group = "bloomery";
    description = "Bloomery admission daemon";
  };
  users.users.tghanken.extraGroups = ["bloomery"];

  # A persistent directory, not RuntimeDirectory: the runner containers bind-mount it,
  # and a directory recreated on every daemon restart would leave their mounts stale.
  systemd.tmpfiles.settings."10-bloomery-daemon".${socketDir}.d = {
    user = "bloomery-daemon";
    group = "bloomery";
    mode = "0750";
  };

  systemd.services.bloomery-daemon = {
    description = "Bloomery machine admission daemon";
    documentation = ["https://github.com/actionable-work/bloomery/blob/main/.bloomery/specs/CLI/DAEMON/design/overview.md"];
    wantedBy = ["multi-user.target"];
    after = ["systemd-tmpfiles-setup.service"];
    serviceConfig = {
      User = "bloomery-daemon";
      Group = "bloomery";
      # A crash leaves its socket behind; remove it so ExecStartPost opens the new one.
      ExecStartPre = "${pkgs.coreutils}/bin/rm -f ${socket}";
      ExecStart = "${bloomery}/bin/bloomery daemon serve --socket ${socket} --config ${daemonConfig}";
      ExecStartPost = "${openSocket}";
      Restart = "on-failure";
      RestartSec = 2;

      # The daemon reads /proc pressure and memory and writes only its socket.
      ReadWritePaths = [socketDir];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = ["AF_UNIX"];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
    };
  };

  services.github-runner-containers.bloomeryDaemon = {
    inherit socket;
    group = "bloomery";
  };
}
