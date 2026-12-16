# Runs github-runner-health-test.sh against the production health-check
# script built with the module's default window/cooldown. The file name ends
# in .test.nix so Bloomery's Nix scanner treats it as a test site and traces
# the passthru.bloomery requirement IDs to it.
_: {
  perSystem = {pkgs, ...}: let
    healthCheck = import ../services/github-runner-health.nix {
      inherit pkgs;
      # Match services.github-runner-containers.healthCheck defaults; the
      # test is written against the 300-second window.
      windowSec = 300;
      cooldownSec = 3600;
    };
  in {
    checks = {
      github-runner-health-test =
        pkgs.runCommand "github-runner-health-test" {
          passthru.bloomery = [
            "RUNNER-HEALTH-DECISION-001"
            "RUNNER-HEALTH-DECISION-002"
            "RUNNER-HEALTH-DECISION-003"
            "RUNNER-HEALTH-DECISION-004"
            "RUNNER-HEALTH-DECISION-005"
          ];
        } ''
          bash ${../services/github-runner-health-test.sh} ${healthCheck}/bin/github-runner-health
          touch $out
        '';
    };
  };
}
