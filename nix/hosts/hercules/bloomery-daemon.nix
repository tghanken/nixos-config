{config, ...}: {
  imports = [../../services/bloomery.nix];

  services.bloomery-daemon.enable = true;
  # Admission for 32 cores and about 125 GiB of RAM.
  services.bloomery-daemon.settings = {
    admission = {
      maxBuildJobs = 32; # sum of --max-jobs over every admitted batched build
      # A grant never shrinks, so a run that starts alone would otherwise take all 32
      # slots and keep them until its batch ends. On 2026-12-30 one run held them for
      # over ten minutes, at the end with one test running, while three others with
      # granted demand could not start a build.
      maxSlotsPerLease = 12;
      maxEvalUnits = 20; # planner evals weigh 4, so at most 5 plan evaluations run at once
      plannerEvalWeight = 4;
      maxTotal = 64;
    };
    # Strain limits a check to one lease and a build to one job. It starts when any
    # high limit is crossed (available falls to the low limit) and clears once every
    # signal is back past its low limit (available above the high limit) for holdDownMs.
    pressure = {
      # Disk I/O never strains: full avg60 runs 25-40% for hours under normal CI
      # load, so strain on it held every check to one lease while the CPU idled
      # (2026-12-19: strained for a whole 30-minute window). 100/99 is the
      # highest the config allows; I/O is still logged in every decision.
      ioFullHighPercent = 100;
      ioFullLowPercent = 99;
      # Memory is the real risk: MemAvailable fell to 4.6 GiB on 2026-12-18. Strain at
      # about 12.5 GiB available (10%) and clear above about 17.5 GiB (14%); earlyoom
      # still acts well below that.
      availableLowPercent = 10;
      availableHighPercent = 14;
      memorySomeHighPercent = 20;
      memorySomeLowPercent = 10;
      holdDownMs = 30000;
    };
  };

  # Fixed so the runner containers can give their jobs the same group.
  users.groups.bloomery.gid = 2950;
  services.github-runner-containers.bloomeryDaemon.socket = config.services.bloomery-daemon.socketPath;
}
