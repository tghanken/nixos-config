//! Shared machinery for the `nxcli` operational CLI.
//!
//! The external-command runner, filesystem helpers, age/SSH key plumbing,
//! the subcommand context and the argument-parsing primitives live here;
//! the `nxcli` binary and the `nxcli-reimage` command library build on top.

pub mod cli;
pub mod commands;
pub mod fsx;
pub mod keys;
pub mod runner;
