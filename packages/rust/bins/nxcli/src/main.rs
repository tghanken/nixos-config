//! `nxcli`: the operational CLI behind this repository's flake apps.
//!
//! Each former shell app under `nix/apps/` is a subcommand here; the flake
//! apps stay as thin wrappers that exec this binary with runtime tools on
//! `$PATH`. External commands run through an injectable runner so tests
//! assert the exact command lines.

mod cli;
mod commands;

#[cfg(test)]
mod tests;

use std::process::ExitCode;

use nxcli_core::commands::Ctx;

fn main() -> ExitCode {
    ExitCode::from(run(std::env::args().skip(1).collect()) as u8)
}

fn run(args: Vec<String>) -> i32 {
    if let Err(error) = nxcli_core::runner::install_handlers() {
        eprintln!("Cannot install signal handlers: {error}");
        return 1;
    }
    let Some(subcommand) = args.first().cloned() else {
        eprintln!(
            "Usage: nxcli <subcommand> [args...]\n\nSubcommands: ingest-host-keys, ingest-syncthing-ids, pregenerate-syncthing-keys, reimage-host, rekey-secrets, update-disk-layouts"
        );
        return 1;
    };
    let mut ctx = Ctx::from_env();
    let code = match subcommand.as_str() {
        "ingest-host-keys" => commands::host_keys::run(&mut ctx, args[1..].to_vec()),
        "ingest-syncthing-ids" => commands::syncthing_ids::run(&mut ctx, args[1..].to_vec()),
        "pregenerate-syncthing-keys" => commands::pregenerate::run(&mut ctx, args[1..].to_vec()),
        "reimage-host" => nxcli_reimage::run(&mut ctx, args[1..].to_vec()),
        "rekey-secrets" => commands::rekey::run(&mut ctx, args[1..].to_vec()),
        "update-disk-layouts" => commands::disk_layouts::run(&mut ctx, args[1..].to_vec()),
        other => {
            eprintln!("ERROR: Unknown subcommand '{other}'");
            1
        }
    };
    nxcli_core::runner::interrupted().unwrap_or(code)
}
