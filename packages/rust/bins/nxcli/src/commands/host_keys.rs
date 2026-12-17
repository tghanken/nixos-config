//! `ingest-host-keys`: fetch live SSH host keys over SSH and refresh
//! `nix/hosts/<host>/key.pub` plus the master-encrypted `key.age`.

use std::path::Path;

use nxcli_core::cli::Parse;
use nxcli_core::commands::{Ctx, rage_encrypt, refuse_with_usage};
use nxcli_core::fsx::{self, TempDir};
use nxcli_core::keys;
use nxcli_core::runner::Request;

use crate::cli;

pub fn run(ctx: &mut Ctx, args: Vec<String>) -> i32 {
    match cli::ingest_host_keys(&args) {
        Parse::Ok(parsed) => ingest(ctx, parsed),
        Parse::Help => {
            ctx.say(cli::USAGE_INGEST_HOST_KEYS.trim_end_matches('\n'));
            0
        }
        Parse::Refuse {
            message,
            usage_on_stderr,
            code,
        } => refuse_with_usage(
            ctx,
            cli::USAGE_INGEST_HOST_KEYS,
            &message,
            usage_on_stderr,
            code,
        ),
    }
}

/// Outcome of a single host ingestion attempt.
#[derive(PartialEq)]
enum HostOutcome {
    Succeeded,
    Skipped,
    Failed,
}

fn ingest(ctx: &mut Ctx, parsed: cli::IngestHostKeys) -> i32 {
    let cli::IngestHostKeys {
        hosts,
        target,
        force,
        dry_run,
    } = parsed;
    let hosts = resolve_hosts(ctx, hosts);

    let temp = match TempDir::new("nixos-ingest") {
        Ok(temp) => temp,
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not create temp directory: {error}"));
            return 1;
        }
    };

    ctx.say("============================================================");
    ctx.say("==> Ingesting Host SSH Keys");
    ctx.say(&format!("==> Hosts to process: {}", hosts.join(" ")));
    ctx.say("============================================================");

    let mut succeeded = 0;
    let mut skipped = 0;
    let mut failed = 0;

    for host in &hosts {
        let outcome = match ingest_host(ctx, host, target.as_deref(), force, dry_run, &temp) {
            Ok(outcome) => outcome,
            Err(code) => return code,
        };
        match outcome {
            HostOutcome::Succeeded => succeeded += 1,
            HostOutcome::Skipped => skipped += 1,
            HostOutcome::Failed => failed += 1,
        }
    }

    ctx.say("============================================================");
    ctx.say(&format!(
        "Ingestion Summary: {succeeded} succeeded, {skipped} skipped, {failed} failed."
    ));
    ctx.say("============================================================");
    0
}

/// Ingests one host. `Err(code)` aborts the whole run, mirroring the shell's
/// `set -euo pipefail` around the unguarded commands.
fn ingest_host(
    ctx: &mut Ctx,
    host: &str,
    target: Option<&str>,
    force: bool,
    dry_run: bool,
    temp: &TempDir,
) -> Result<HostOutcome, i32> {
    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    let key_age = host_dir.join("key.age");
    let key_pub = host_dir.join("key.pub");

    if !fsx::is_directory(&host_dir) {
        ctx.warn(&format!(
            "ERROR: Host directory '{host_dir}' not found!",
            host_dir = host_dir.display()
        ));
        return Ok(HostOutcome::Failed);
    }

    if key_age.is_file() && key_pub.is_file() && !force {
        ctx.say(&format!(
            "[SKIP] {host}: {key_age} already exists (use --force to overwrite).",
            key_age = key_age.display()
        ));
        return Ok(HostOutcome::Skipped);
    }

    let connect_target = target.map(str::to_string).unwrap_or(format!("root@{host}"));
    ctx.say(&format!(
        "==> Connecting to {connect_target} to fetch /etc/ssh/ssh_host_ed25519_key..."
    ));

    let fetched = temp.join(format!("{host}_key"));
    if fetch_live_key(ctx, host, &connect_target, &fetched).is_err() {
        return Ok(HostOutcome::Failed);
    }

    let Some(derived) = derive_live_pubkey(ctx, host, &fetched)? else {
        return Ok(HostOutcome::Failed);
    };

    match committed_key_state(ctx, host, &key_pub, &key_age, &derived, force)? {
        CommittedKeyState::MismatchRefused => {
            let _ = std::fs::remove_file(&fetched);
            return Ok(HostOutcome::Failed);
        }
        CommittedKeyState::Absent
        | CommittedKeyState::Matching
        | CommittedKeyState::MismatchForced => {}
    }

    if dry_run {
        ctx.say(&format!(
            "[DRY RUN] {host}: Would update {key_pub} and encrypt to {key_age}.",
            key_pub = key_pub.display(),
            key_age = key_age.display()
        ));
        let _ = std::fs::remove_file(&fetched);
        return Ok(HostOutcome::Succeeded);
    }

    if commit_keys(ctx, host, &derived, &key_pub, &key_age, &fetched)? {
        Ok(HostOutcome::Succeeded)
    } else {
        Ok(HostOutcome::Failed)
    }
}

/// Fetches the live host key into `fetched` and secures it (mode 0600).
/// `Err(())` counts the host as failed without aborting the run.
fn fetch_live_key(
    ctx: &mut Ctx,
    host: &str,
    connect_target: &str,
    fetched: &Path,
) -> Result<(), ()> {
    let ssh = ctx.run(
        Request::new(
            "ssh",
            [
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=5",
                "-o",
                "StrictHostKeyChecking=accept-new",
                connect_target,
                "cat /etc/ssh/ssh_host_ed25519_key",
            ],
        )
        .stdout_file(fetched, 0o600)
        .discard_stderr(),
    );
    match ssh {
        Ok(outcome) if outcome.code == 0 => {}
        _ => {
            ctx.warn(&format!(
                "[WARNING] {host}: Could not reach {connect_target} over SSH."
            ));
            return Err(());
        }
    }
    if let Err(error) = fsx::set_mode(fetched, 0o600) {
        ctx.warn(&format!(
            "ERROR: {host}: Could not secure fetched key: {error}"
        ));
        return Err(());
    }
    Ok(())
}

/// Derives the normalized public key of the fetched private key.
///
/// `Err(code)` aborts the run, mirroring `set -euo pipefail` around the
/// shell's command substitution; `Ok(None)` reports a failed derivation
/// after cleaning up the fetched key.
fn derive_live_pubkey(ctx: &mut Ctx, host: &str, fetched: &Path) -> Result<Option<String>, i32> {
    let (code, derived) = match keys::derive_pubkey(ctx.runner.as_mut(), fetched) {
        Ok(derived) => derived,
        Err(error) => {
            ctx.warn(&format!(
                "ERROR: {host}: Could not derive public key: {error}"
            ));
            return Err(1);
        }
    };
    if code != 0 {
        return Err(code);
    }
    let Some(derived) = derived else {
        ctx.warn(&format!(
            "[ERROR] {host}: Failed to derive public key from fetched private key!"
        ));
        let _ = std::fs::remove_file(fetched);
        return Ok(None);
    };
    Ok(Some(derived))
}

/// How the derived key relates to the committed `key.pub`.
enum CommittedKeyState {
    /// No committed key to compare against.
    Absent,
    /// The derived key equals the committed key.
    Matching,
    /// Keys differ and `--force` was given; committing overwrites both.
    MismatchForced,
    /// Keys differ without `--force`; the host is refused.
    MismatchRefused,
}

fn committed_key_state(
    ctx: &mut Ctx,
    host: &str,
    key_pub: &Path,
    key_age: &Path,
    derived: &str,
    force: bool,
) -> Result<CommittedKeyState, i32> {
    if !key_pub.is_file() {
        return Ok(CommittedKeyState::Absent);
    }
    let expected = keys::normalize_pubkey_file(ctx.runner.as_mut(), key_pub)?;
    if derived == expected {
        return Ok(CommittedKeyState::Matching);
    }
    if !force {
        ctx.warn(&format!(
            "[ERROR] {host}: Remote key does not match committed {key_pub}!",
            key_pub = key_pub.display()
        ));
        ctx.warn(&format!("  Remote Public Key: {derived}"));
        ctx.warn(&format!("  Committed in repo: {expected}"));
        ctx.warn(&format!(
            "  Pass --force to overwrite both {key_pub} and {key_age} with the live key.",
            key_pub = key_pub.display(),
            key_age = key_age.display()
        ));
        return Ok(CommittedKeyState::MismatchRefused);
    }
    ctx.say(&format!(
        "[INFO] {host}: Remote key differs from {key_pub}. Overwriting both files (--force).",
        key_pub = key_pub.display()
    ));
    Ok(CommittedKeyState::MismatchForced)
}

/// Writes the committed `key.pub`, encrypts the fetched key to `key.age`
/// with the master recipients, and cleans up. Unguarded in the shell: a
/// rage failure aborts the run with its exit code. `Ok(false)` counts the
/// host as failed.
fn commit_keys(
    ctx: &mut Ctx,
    host: &str,
    derived: &str,
    key_pub: &Path,
    key_age: &Path,
    fetched: &Path,
) -> Result<bool, i32> {
    if let Err(error) = fsx::write_file(key_pub, format!("{derived}\n").as_bytes(), 0o644) {
        ctx.warn(&format!(
            "ERROR: {host}: Could not write {key_pub}: {error}",
            key_pub = key_pub.display()
        ));
        return Ok(false);
    }

    let encrypted = rage_encrypt(ctx, fetched, key_age);
    match encrypted {
        Ok(outcome) if outcome.code == 0 => {}
        Ok(outcome) => return Err(outcome.code),
        Err(error) => {
            ctx.warn(&format!("ERROR: {host}: Could not encrypt key: {error}"));
            return Err(1);
        }
    }
    if let Err(error) = fsx::set_mode(key_age, 0o644) {
        ctx.warn(&format!(
            "ERROR: {host}: Could not set mode on {key_age}: {error}",
            key_age = key_age.display()
        ));
        return Ok(false);
    }
    let _ = std::fs::remove_file(fetched);
    ctx.say(&format!(
        "[OK] {host}: Successfully updated {key_pub} and {key_age}",
        key_pub = key_pub.display(),
        key_age = key_age.display()
    ));
    Ok(true)
}

fn resolve_hosts(ctx: &Ctx, hosts: Vec<String>) -> Vec<String> {
    if !hosts.is_empty() {
        return hosts;
    }
    // The shell glob `nix/hosts/*` yields nothing when the directory is
    // missing; the loop then processes no hosts.
    ctx.host_dirs().unwrap_or_default()
}
