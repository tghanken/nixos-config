{
  inputs,
  host,
  pkgs,
  packages,
}: let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  definitions = import ../services/billets.nix;
  evaluate = modules:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = modules ++ [{system.stateVersion = "26.11";}];
    }).config;
  backup = evaluate [
    inputs.impermanence.nixosModules.impermanence
    ../services/restic-rest-server.nix
    {services.resticRestServer.enable = true;}
  ];

  # Billet requires finite limits. These values apply only to the render fixture.
  make = definition:
    inputs.billet.lib.mkBillet {
      inherit pkgs;
      modules = [
        definition
        {
          resources = {
            cpuRequest = 100;
            cpuLimit = 1000;
            memoryRequest = 16777216;
            memoryLimit = 67108864;
          };
        }
      ];
    };
  container = "github-runners-tghanken";
  runners = host.containers.${container}.config.services.github-runners;
  health = make (definitions.health {
    package = packages.github-runner-health;
    inherit container;
    units = map (name: "github-runner-${name}.service") (builtins.attrNames runners);
    settings = host.services.github-runner-containers.healthCheck;
  });
  proxy = make (definitions.proxy {
    package = host.systemd.package;
    settings = host.services.localModels;
  });
  restic = make (definitions.restic {
    inherit lib;
    package = backup.services.restic.server.package;
    settings = backup.services.resticRestServer;
  });
  billets = {
    runner-health = health;
    model-proxy = proxy;
    restic-rest-server = restic;
  };
  rendered = evaluate (map (app: (app.nixos {}).module) (builtins.attrValues billets));
  file = cfg: name: "${cfg.systemd.units.${name}.unit}/${name}";
in {
  inherit billets;

  check =
    pkgs.runCommand "billet-units" {
      passthru.bloomery = ["SERVICES-UNITS-RENDER-001" "SERVICES-UNITS-RENDER-002" "SERVICES-UNITS-RENDER-003"];
    } ''
      # Encode the native units' literal words in Billet's exact systemd syntax.
      # Reject unfamiliar quoting or expansion instead of guessing its meaning.
      compare_start() {
        awk '
          /^ExecStart=/ {
            sub(/^ExecStart=/, "")
            while (sub(/\\$/, " ")) {
              if ((getline nextLine) != 1) exit 1
              $0 = $0 nextLine
            }
            if (++count != 1 || !NF || /[^a-zA-Z0-9_./: -]/) exit 1
            printf "ExecStart=\":%s\"", $1
            for (i = 2; i <= NF; i++) printf " \"%s\"", $i
            print ""
          }
          END { if (count != 1) exit 1 }
        ' "$1" > expected
        grep '^ExecStart=' "$2" > actual
        diff -u expected actual
      }

      compare_start ${file host "${container}-health.service"} ${file rendered "runner-health.service"}
      grep -F 'WINDOW_SEC=300' ${file rendered "runner-health.service"}
      grep -Fx 'Type=oneshot' ${file host "${container}-health.service"}
      grep -Fx 'OnUnitActiveSec=600s' ${file host "${container}-health.timer"}

      compare_start ${file host "local-models-br-lab.service"} ${file rendered "model-proxy.service"}
      grep -Fx 'DynamicUser=true' ${file host "local-models-br-lab.service"}
      grep -Fx 'BindToDevice=br-lab' ${file host "local-models-br-lab.socket"}

      compare_start ${file backup "restic-rest-server.service"} ${file rendered "restic-rest-server.service"}
      grep -Fx -- '"--append-only"' <(tr " " "\n" < actual)
      grep -Fx 'ListenStream=0.0.0.0:8000' ${file backup "restic-rest-server.socket"}
      touch "$out"
    '';
}
