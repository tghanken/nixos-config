//! The `reimage-host` subcommand library.
//!
//! Idempotent re-imaging that preserves the host SSH identity and restores
//! Restic backups across full disk wipes. The `nxcli` binary dispatches to
//! [`run`]; the argument parser and usage text live in [`cli`].

pub mod cli;
mod command;

pub use command::run;
