---
id: CLI
name: Operational CLI
tagline: One Rust CLI with one subcommand per former shell app.
description: |
  The CLI feature owns the `nxcli` subcommands that replace the shell apps
  under `nix/apps/`: ingest-host-keys, ingest-syncthing-ids,
  pregenerate-syncthing-keys, reimage-host, rekey-secrets and
  update-disk-layouts. Argument handling, exit codes, written files, file
  modes and external command lines match the shell apps.
---

# Operational CLI

Each subcommand mirrors one former shell app. External commands run through
an injectable runner, so tests assert the exact command lines the shell apps
used. Secret handling follows the same rules as the shell helpers in
`nix/lib/keys.nix`: key material is never printed, decrypted material lives
only inside private temp directories removed on exit, and committed files
get explicit modes.

## Design documents

- [CLI design](design/cli.md)

## Requirements

- [Argument contracts](requirements/ARGS.toml)
- [Host key ingestion](requirements/HOSTKEYS.toml)
- [Syncthing device ids](requirements/SYNCTHING.toml)
- [Syncthing pregeneration](requirements/PREGEN.toml)
- [Re-imaging](requirements/REIMAGE.toml)
- [Secret rekeying](requirements/REKEY.toml)
- [Disk layouts](requirements/DISKLAYOUTS.toml)
- [Secret handling](requirements/SECRETS.toml)
