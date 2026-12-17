# Operational CLI design

## Layout

The CLI uses the workspace libc dependency for signals, mkdtemp and
O_NOFOLLOW. The three crates stay within the per-crate size policy.

- `packages/rust/bins/nxcli/`: the `nxcli` binary — subcommand dispatch,
  the five small subcommands and their parsers.
- `packages/rust/libs/nxcli-core/`: shared machinery — the runner, file
  helpers, key plumbing, subcommand context and parsing primitives.
- `packages/rust/libs/nxcli-reimage/`: the `reimage-host` subcommand and
  its parser.

Each former shell app under `nix/apps/` is a subcommand:

| Subcommand                   | Former shell app                          |
| ---------------------------- | ----------------------------------------- |
| `ingest-host-keys`           | `nix/apps/ingest-host-keys.nix`           |
| `ingest-syncthing-ids`       | `nix/apps/ingest-syncthing-ids.nix`       |
| `pregenerate-syncthing-keys` | `nix/apps/pregenerate-syncthing-keys.nix` |
| `reimage-host`               | `nix/apps/reimage-host.nix`               |
| `rekey-secrets`              | `nix/apps/rekey-secrets.nix`              |
| `update-disk-layouts`        | `nix/apps/update-disk-layouts.nix`        |

The flake apps stay as thin `writeShellApplication` wrappers that put the
runtime tools (`ssh`, `rage`, `syncthing`, `nixos-anywhere`, `agenix`,
`restic`, `jq`, `nix`, …) on `$PATH` and `exec` the subcommand, so existing
`nix run .#<app>` invocations keep working. Nix supplies the recipients file through `NXCLI_MASTER_RECIPIENTS`,
the identity stub directory through `NX_IDENTITIES` and the backup slot
through `NX_SLOT`. The wrappers put agenix on PATH where needed.

## Modules

Module locations follow the crate split above: `runner.rs`, `fsx.rs`,
`keys.rs` and the `Ctx`/helper module live in `nxcli-core`; `command.rs`
lives in `nxcli-reimage`; the remaining command modules and `main.rs` live
in the `nxcli` binary.

- `cli.rs`: hand-written argument parsers (no argument-parsing crate). They
  reproduce the shell flag sets, positional orders, and exit codes:
  `-h`/`--help` prints usage and exits 0, unknown options print a message
  plus usage and exit 1, and a missing option value exits 1 the way bash's
  unbound `$2` did.
- `runner.rs`: the `Runner` trait. `SystemRunner` spawns real processes with
  per-request stdout routing (inherit / capture / null / file) and extra
  environment variables; `MockRunner` (test-only) records every invocation
  and answers from scripted handlers, so tests assert exact command lines.
- `keys.rs`: the Rust equivalents of the `nix/lib/keys.nix` shell helpers:
  pubkey normalization (`awk '{print $1, $2}'`), derivation
  (`ssh-keygen -y -f KEY | awk …`), `master_decrypt` (backup identity, then
  connected master YubiKeys), and the agenix-rekey backup identity slot
  (throwaway placeholder when no backup key is present).
- `fsx.rs`: private temp directories (mode `0700`, removed on drop, like the
  shell `mktemp -d` plus `trap 'rm -rf …' EXIT`) and explicit file modes.
- `commands/`: one module per subcommand, each taking a `Ctx` (runner, repo
  root, output sinks, secret-handling paths).

## Shell fidelity notes

- Unguarded shell commands run under `set -euo pipefail`: a failing external
  command aborts the subcommand with the same exit code. Guarded commands
  (inside `if !`, `|| true`, `|| echo`) tolerate failure exactly as before.
- Command substitution stripped trailing newlines; the port trims the same
  way (device ids, `nix eval` results, decrypted Restic password).
- Bash sources the decrypted Restic environment with automatic export.
  The path is a positional argument. The runner captures NUL-delimited
  entries and applies the decrypted RESTIC_PASSWORD last.
- File management (`cp`, `chmod`, `mkdir -p`, `rm -rf`, `mv`) is done with
  `std` instead of spawning coreutils, with the same resulting contents and
  modes. `install -m 600`, `rage`, `rage-keygen`, `ssh`, `ssh-keygen`,
  `awk`, `syncthing`, `nix`, `nixos-anywhere`, `agenix`, `restic`, `jq`,
  `getent`, `timeout`, and `ls` are invoked as exact external command lines.
- Output-recognition (recipient extraction from `age-plugin-yubikey --list`
  and the identity stubs, the workstation-role `grep`) is done natively with
  the same matching semantics.

## Secret handling

- SIGINT, SIGTERM and SIGHUP set an atomic flag. The runner skips further
  commands except slot cleanup. After cleanup the CLI returns 128 plus the
  signal number. A missing executable returns 127.
- Rust opens output files with O_NOFOLLOW and the intended creation mode.
  Host arguments must be nonempty single path components other than dot
  and double dot. Host and target values cannot start with a dash.
- Reimage decrypts configured Restic secrets before disk partitioning.
  Only a private subdirectory goes to `--extra-files`. Working keys stay
  in its parent while the install copies go under the two SSH directories.
- Key material is never written to stdout or stderr; only public keys,
  device ids, paths, and counts appear in output.
- Decrypted material is written only inside `0700` temp directories that are
  removed when the subcommand exits (including on refusal paths).
- Committed files get explicit modes: `key.pub`, `key.age`, Syncthing `id`
  and `cert.pem` at `0644`; decrypted private keys at `0600` before use.
- The backup identity slot follows `nix/lib/keys.nix`: a real backup key is
  installed only when `AGE_MASTER_IDENTITY` is set, a throwaway placeholder
  otherwise, and the slot is cleared on every exit path of `rekey-secrets`,
  including panic unwinding. Runner diagnostics ignore stderr write failures.

## Tests

Rust tests in `packages/rust/bins/nxcli/src/tests.rs` (the binary crate
tests all three crates through their public APIs) cover argument
parsing, file outputs and modes in temp repositories, the exact external
command lines through the injectable runner, and the refusal cases
(`--target` with multiple hosts, Tailscale targets, unknown hosts, key
mismatches, verification failures before rekeying).
