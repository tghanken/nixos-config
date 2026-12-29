{self, ...}: let
  # Keep the normal fleet and its automatic upgrades on the pilot.
  inherit (self.nixosConfigurations) hercules;
  base = hercules.config;
  profile = verify:
    hercules.extendModules {
      modules = [(import ./features/lab-client.nix {inherit base verify;})];
    };
  verification = profile true;
  verify = verification.config;
  shared = (profile false).config;
in {
  perSystem = {pkgs, ...}: {
    packages = {
      hercules-lab-verify = verify.system.build.toplevel;
      hercules-lab-shared = shared.system.build.toplevel;
    };
    checks = import ./checks/lab-client.test.nix {
      inherit pkgs base verify shared verification;
    };
  };
}
