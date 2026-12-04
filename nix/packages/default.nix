{
  self,
  inputs,
  ...
}: {
  perSystem = {
    pkgs,
    config,
    ...
  }: {
    packages = {
      flake-check = import ../lib/flake-check-tier.nix {
        inherit pkgs;
        flakeSrc = pkgs.lib.cleanSource self;
        name = "flake-check";
      };
      node-bootstrap-iso = import ./node-bootstrap-iso.nix {
        inherit inputs self;
      };
      openrig = pkgs.callPackage ./openrig {};
      formatter = config.treefmt.build.wrapper;
    };
  };
}
