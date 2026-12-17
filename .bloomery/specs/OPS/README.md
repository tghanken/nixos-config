---
id: OPS
name: Operational Tooling
tagline: Developer and host-operator tooling for this repository.
description: |
  The ops area owns the command-line tooling repository operators use to
  manage hosts: SSH host key ingestion, Syncthing identity management,
  re-imaging, secret rekeying and disk layout contract refresh.
---

# Operational Tooling

The tools live as subcommands of the `nxcli` Rust CLI (a Cargo workspace:
the `nxcli` binary under `packages/rust/bins/nxcli/` plus the
`nxcli-core` and `nxcli-reimage` libraries under `packages/rust/libs/`);
each flake app under `nix/apps/` is a thin wrapper that execs the matching
subcommand with its runtime tools on `$PATH`. See `nix/apps/` for the wrappers and the runbooks under
`docs/runbooks/` for operator procedures.

## Features

- [CLI](CLI/README.md)
