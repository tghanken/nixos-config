# Bloomery machine admission daemon (hercules only). `bloomery check` runs that set
# BLOOMERY_DAEMON_SOCKET=$XDG_RUNTIME_DIR/bloomery/daemon.sock lease Nix evaluations and batched
# builds from it, so concurrent agents share the machine instead of each sizing itself.
{
  inputs,
  pkgs,
  ...
}: let
  bloomery = inputs.bloomery.packages.${pkgs.stdenv.hostPlatform.system}.bloomery;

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
in {
  home-manager.users.tghanken.systemd.user.services.bloomery-daemon = {
    Unit = {
      Description = "Bloomery machine admission daemon";
      Documentation = "https://github.com/actionable-work/bloomery/blob/main/.bloomery/specs/CLI/DAEMON/design/overview.md";
    };
    Service = {
      # Creates $XDG_RUNTIME_DIR/bloomery (mode 0700) for the socket.
      RuntimeDirectory = "bloomery";
      ExecStart = "${bloomery}/bin/bloomery daemon serve --socket %t/bloomery/daemon.sock --config ${daemonConfig}";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = ["default.target"];
  };
}
