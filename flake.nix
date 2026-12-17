{
  description = "My nixos configuration";

  # Add all your dependencies here
  inputs = {
    # Nixpkgs
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    systems.url = "github:nix-systems/default";

    # Determinate Nix
    determinate = {
      url = "https://flakehub.com/f/DeterminateSystems/determinate/*";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Flake utilities
    billet = {
      url = "github:actionable-work/billet";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };
    bloomery = {
      url = "github:actionable-work/bloomery";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    stockhouse = {
      url = "github:actionable-work/stockhouse";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    devshell = {
      url = "github:numtide/devshell";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # NixOs Inputs
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix-rekey = {
      url = "github:oddlama/agenix-rekey";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-anywhere = {
      url = "github:nix-community/nixos-anywhere";
      inputs.disko.follows = "disko";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.nixos-stable.follows = "";
    };
    nixos-facter-modules = {
      url = "github:numtide/nixos-facter-modules";
    };
    nixos-hardware = {
      url = "github:NixOS/nixos-hardware";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # Nix Utilities
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
      # Not following our nixpkgs: its own pin is what cache.numtide.com builds against,
      # so packages substitute instead of compiling (and breaking) locally.
      inputs.systems.follows = "systems";
      inputs.flake-parts.follows = "flake-parts";
    };

    # Local model server for AMD Strix Halo (hercules). Pinned to a release tag and not following
    # our nixpkgs: Gufo pins its own GCC/ROCm toolchain, which its published numbers and
    # gufo.cachix.org use.
    gufo.url = "github:gufo-org/gufo/v0.42.0";
  };

  outputs = inputs @ {
    bloomery,
    flake-parts,
    ...
  }: let
    # The repo's own flake-parts flake keeps producing every existing output
    # (nixosConfigurations, colmena, packages, apps, devShells, formatter and
    # checks) on this repo's own nixpkgs pin.
    nixosConfig = flake-parts.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      imports = [
        inputs.agenix-rekey.flakeModule
        ./nix
      ];
    };
    serviceChecks = {
      pkgs,
      packages,
    }:
      import ./nix/checks/billet.test.nix {
        inherit inputs pkgs packages;
        host = nixosConfig.nixosConfigurations.hercules.config;
      };
  in
    # Bloomery wraps the flake for `bloomery check` (spec validation, code
    # health gates, check catalog). Only checks merge automatically.
    bloomery.mkFlake {
      inherit (inputs) nixpkgs;
      root = ./.;
      systems = ["x86_64-linux"];
      billets = args: (serviceChecks args).billets;
      extraOutputs = {
        eachSystem,
        perSystemWorkspace,
        ...
      }:
        nixosConfig
        // {
          checks = eachSystem (system:
            nixosConfig.checks.${system}
            // {
              billet-units =
                (serviceChecks {
                  pkgs = inputs.nixpkgs.legacyPackages.${system};
                  packages = perSystemWorkspace.${system}.packages;
                }).check;
            });
          packages = eachSystem (system:
            nixosConfig.packages.${system}
            // {
              inherit (perSystemWorkspace.${system}.packages) github-runner-health nxcli;
            });
        };
    };
}
