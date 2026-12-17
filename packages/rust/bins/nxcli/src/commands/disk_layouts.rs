//! `update-disk-layouts`: refresh the checked-in disk layout contracts.

use nxcli_core::commands::Ctx;
use nxcli_core::runner::Request;

/// The `--apply` script, byte-for-byte the argument the shell app passed to
/// `nix eval`.
const SANITIZE_APPLY: &str = "\
        let
          diskoLib = import ./nix/lib/disko.nix { lib = import <nixpkgs/lib>; };
        in
          diskoLib.sanitizeDiskoDevices
      ";

pub fn run(ctx: &mut Ctx, _args: Vec<String>) -> i32 {
    ctx.say("==> Updating checked-in disk layout contracts...");

    let mut hosts = Vec::new();
    for host in ctx.host_dirs().unwrap_or_default() {
        if ctx.repo(&format!("nix/hosts/{host}/default.nix")).is_file() {
            hosts.push(host);
        }
    }

    for host in &hosts {
        let layout_file = ctx.repo(&format!("nix/hosts/{host}/disk-layout.json"));
        ctx.say(&format!(
            "--> Generating nix/hosts/{host}/disk-layout.json..."
        ));
        let flake_ref = format!(".#nixosConfigurations.{host}.config.disko.devices");
        // Unguarded under `set -e`: a failing nix eval aborts the run.
        let evaluated = ctx.run(
            Request::new(
                "nix",
                [
                    "eval",
                    "--impure",
                    "--json",
                    flake_ref.as_str(),
                    "--apply",
                    SANITIZE_APPLY,
                ],
            )
            .stdout_file(&layout_file, 0o644),
        );
        match evaluated {
            Ok(outcome) if outcome.code == 0 => {}
            Ok(outcome) => return outcome.code,
            Err(error) => {
                ctx.warn(&format!("ERROR: Could not evaluate {host}: {error}"));
                return 1;
            }
        }
    }

    ctx.say("==> Successfully updated all host disk layout contracts.");
    0
}
