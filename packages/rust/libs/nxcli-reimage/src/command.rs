//! `reimage-host`: idempotent re-imaging that preserves the host SSH
//! identity and restores Restic backups across full disk wipes.

use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};

use nxcli_core::cli::Parse;
use nxcli_core::commands::{
    Ctx, rage_encrypt, refuse_with_usage, syncthing_device_id, syncthing_generate,
};
use nxcli_core::fsx::{self, TempDir};
use nxcli_core::keys::{self, MasterIdentities};
use nxcli_core::runner::{Outcome, Request};

use crate::cli;

pub fn run(ctx: &mut Ctx, args: Vec<String>) -> i32 {
    if args.is_empty() {
        ctx.say(cli::USAGE_REIMAGE_HOST.trim_end_matches('\n'));
        return 1;
    }
    match cli::reimage_host(&args) {
        Parse::Ok(parsed) => match parsed.host {
            Some(_) => reimage(ctx, parsed),
            None => {
                ctx.warn("ERROR: Missing required argument <host>.");
                1
            }
        },
        Parse::Help => {
            ctx.say(cli::USAGE_REIMAGE_HOST.trim_end_matches('\n'));
            0
        }
        Parse::Refuse {
            message,
            usage_on_stderr,
            code,
        } => refuse_with_usage(
            ctx,
            cli::USAGE_REIMAGE_HOST,
            &message,
            usage_on_stderr,
            code,
        ),
    }
}

/// Strips `user@` and any `:port`, like `${TARGET#*@}` then `${...%%:*}`.
fn target_hostname(target: &str) -> &str {
    let after_at = target
        .split_once('@')
        .map(|(_, rest)| rest)
        .unwrap_or(target);
    after_at.split(':').next().unwrap_or(after_at)
}

/// `getent ahostsv4 HOST 2>/dev/null | awk '{print $1; exit}' || echo ""`.
fn resolve_target_ip(ctx: &mut Ctx, target_host: &str) -> String {
    let resolved = ctx.run(
        Request::new("getent", ["ahostsv4", target_host])
            .capture()
            .discard_stderr(),
    );
    let stdout = resolved.map(|outcome| outcome.stdout).unwrap_or_default();
    ctx.run(
        Request::new("awk", ["{print $1; exit}"])
            .stdin(stdout)
            .capture(),
    )
    .map(|outcome| outcome.stdout_str().trim().to_string())
    .unwrap_or_default()
}

/// `[[ "$TARGET_IP" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]`.
fn is_tailscale_ip(ip: &str) -> bool {
    let mut parts = ip.split('.');
    let (Some(first), Some(second)) = (parts.next(), parts.next()) else {
        return false;
    };
    first == "100"
        && second
            .parse::<u16>()
            .is_ok_and(|octet| (64..=127).contains(&octet))
}

fn refuse_tailscale(ctx: &mut Ctx, target: &str, target_host: &str, target_ip: &str) -> i32 {
    ctx.warn(&format!(
        "ERROR: Target '{target}' resolves to Tailscale address ({target_ip})."
    ));
    ctx.warn("Re-imaging cannot be performed over Tailscale:");
    ctx.warn("  1. Tailscale SSH automatically accepts auth without credentials, causing");
    ctx.warn(
        "     'upload install ssh keys' (ssh-copy-id) in nixos-anywhere to hang indefinitely.",
    );
    ctx.warn("  2. The target loses Tailscale connectivity as soon as disko formats disks or kexec runs.");
    ctx.warn("");
    ctx.warn("Please specify the physical LAN IP of the target:");
    ctx.warn(&format!("  just reimage {target_host} root@<LAN-IP>"));
    1
}

fn ssh_timeout_args(ssh_timeout: &str) -> Vec<String> {
    vec![
        "--ssh-option".to_string(),
        format!("ConnectTimeout={ssh_timeout}"),
        "--ssh-option".to_string(),
        "ServerAliveInterval=10".to_string(),
        "--ssh-option".to_string(),
        "ServerAliveCountMax=3".to_string(),
    ]
}

fn preflight(ctx: &mut Ctx, target: &str, ssh_timeout: &str, dry_run: bool) -> std::io::Result<()> {
    if dry_run {
        return Ok(());
    }
    ctx.say(&format!(
        "==> Pre-flight check: Verifying SSH reachability to {target} (timeout: {ssh_timeout}s)..."
    ));
    let probe = ctx.run(
        Request::new(
            "timeout",
            [
                ssh_timeout,
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                &format!("ConnectTimeout={ssh_timeout}"),
                "-o",
                "StrictHostKeyChecking=accept-new",
                target,
                "exit 0",
            ],
        )
        .discard_stderr(),
    )?;
    if probe.code != 0 {
        ctx.warn(&format!(
            "WARNING: Pre-flight SSH check to {target} failed or timed out."
        ));
        ctx.warn("If the target is offline or requires password/kexec, verify connectivity before continuing.");
    } else {
        ctx.say(&format!(
            "==> Pre-flight check: Connection to {target} verified."
        ));
    }
    Ok(())
}

fn identities(ctx: &Ctx) -> MasterIdentities {
    MasterIdentities {
        age_master: ctx.age_master_identity.clone(),
        identity_dir: ctx.master_identity_dir.clone(),
        plugin_available: ctx.yubikey_plugin_available,
    }
}

/// Phase 1, branch A: decrypt the committed `key.age` and verify it against
/// `key.pub`.
fn resolve_existing_identity(ctx: &mut Ctx, host: &str, staging: &TempDir) -> Result<(), i32> {
    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    let key_age = host_dir.join("key.age");
    let key_pub = host_dir.join("key.pub");
    let priv_key = staging.join("id_ed25519");
    let pub_key = staging.join("id_ed25519.pub");

    ctx.say(&format!(
        "==> Decrypting existing host private key from {key_age}...",
        key_age = key_age.display()
    ));
    let ids = identities(ctx);
    let decrypted =
        keys::master_decrypt(ctx.runner.as_mut(), &ids, &key_age, &priv_key).map_err(|_| 1)?;
    if !decrypted {
        ctx.warn(&format!(
            "FATAL ERROR: Failed to decrypt '{key_age}' with any master identity!",
            key_age = key_age.display()
        ));
        keys::master_identity_hint(ctx.err.as_mut());
        ctx.warn(
            "Refusing to overwrite existing host identity without the matching decryption key.",
        );
        return Err(1);
    }
    fsx::set_mode(&priv_key, 0o600).map_err(|_| 1)?;

    if key_pub.is_file() {
        if !keys::keys_match(ctx.runner.as_mut(), &priv_key, &key_pub).map_err(|_| 1)? {
            let (_, derived) =
                keys::derive_pubkey(ctx.runner.as_mut(), &priv_key).map_err(|_| 1)?;
            let expected = keys::normalize_pubkey_file(ctx.runner.as_mut(), &key_pub)?;
            ctx.warn(&format!(
                "FATAL ERROR: Decrypted key does not match public key in '{key_pub}'!",
                key_pub = key_pub.display()
            ));
            ctx.warn(&format!("  Decrypted: {}", derived.unwrap_or_default()));
            ctx.warn(&format!("  Expected:  {expected}"));
            return Err(1);
        }
        ctx.say(&format!(
            "==> Verified: Private key matches committed {key_pub}",
            key_pub = key_pub.display()
        ));
        fsx::copy_file(&key_pub, &pub_key, 0o644).map_err(|_| 1)?;
    } else {
        // `ssh-keygen -y -f KEY > PUB` is unguarded: a failure aborts.
        let derived = ctx
            .run(
                Request::new(
                    "ssh-keygen",
                    ["-y", "-f", priv_key.to_string_lossy().as_ref()],
                )
                .stdout_file(&pub_key, 0o644),
            )
            .map_err(|_| 1)?;
        if let Some(code) = derived.aborted() {
            return Err(code);
        }
        fsx::set_mode(&pub_key, 0o644).map_err(|_| 1)?;
        fsx::copy_file(&pub_key, &key_pub, 0o644).map_err(|_| 1)?;
        ctx.say(&format!(
            "==> Generated missing {key_pub} from decrypted private key.",
            key_pub = key_pub.display()
        ));
    }
    Ok(())
}

/// Phase 1, branch B: `key.pub` exists but `key.age` is missing — ingest the
/// live key from the running host.
fn resolve_live_identity(
    ctx: &mut Ctx,
    host: &str,
    target: &str,
    ssh_timeout: &str,
    staging: &TempDir,
) -> Result<(), i32> {
    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    let key_age = host_dir.join("key.age");
    let key_pub = host_dir.join("key.pub");
    let priv_key = staging.join("id_ed25519");
    let pub_key = staging.join("id_ed25519.pub");

    ctx.say(&format!(
        "==> Found {key_pub} but missing {key_age}. Attempting live ingestion from {target}...",
        key_pub = key_pub.display(),
        key_age = key_age.display()
    ));
    let fetched = staging.join("fetched_host_key");
    let fetched_outcome = ctx.run(
        Request::new(
            "timeout",
            [
                ssh_timeout,
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                &format!("ConnectTimeout={ssh_timeout}"),
                "-o",
                "StrictHostKeyChecking=accept-new",
                target,
                "cat /etc/ssh/ssh_host_ed25519_key",
            ],
        )
        .stdout_file(&fetched, 0o600)
        .discard_stderr(),
    );
    let Ok(outcome) = fetched_outcome else {
        return Err(refuse_unreachable(ctx, key_pub, key_age, target));
    };
    if outcome.code != 0 {
        return Err(refuse_unreachable(ctx, key_pub, key_age, target));
    }

    if !keys::keys_match(ctx.runner.as_mut(), &fetched, &key_pub).map_err(|_| 1)? {
        let (_, derived) = keys::derive_pubkey(ctx.runner.as_mut(), &fetched).map_err(|_| 1)?;
        let expected = keys::normalize_pubkey_file(ctx.runner.as_mut(), &key_pub)?;
        ctx.warn(&format!(
            "FATAL ERROR: Fetched remote key from {target} does not match {key_pub}!",
            key_pub = key_pub.display()
        ));
        ctx.warn(&format!("  Remote:   {}", derived.unwrap_or_default()));
        ctx.warn(&format!("  Expected: {expected}"));
        ctx.warn("Pass --new-key to explicitly generate a new host identity.");
        return Err(1);
    }

    ctx.say(&format!(
        "==> Ingested matching host key from running node {target}."
    ));
    fsx::copy_file(&fetched, &priv_key, 0o600)
        .and_then(|()| fsx::copy_file(&key_pub, &pub_key, 0o644))
        .map_err(|_| 1)?;
    let encrypted = rage_encrypt(ctx, &priv_key, &key_age).map_err(|_| 1)?;
    if let Some(code) = encrypted.aborted() {
        return Err(code);
    }
    ctx.say(&format!(
        "==> Encrypted and saved active host key to {key_age}.",
        key_age = key_age.display()
    ));
    Ok(())
}

fn refuse_unreachable(ctx: &mut Ctx, key_pub: PathBuf, key_age: PathBuf, target: &str) -> i32 {
    ctx.warn(&format!(
        "FATAL ERROR: Found public key '{key_pub}' but missing encrypted private key '{key_age}',",
        key_pub = key_pub.display(),
        key_age = key_age.display()
    ));
    ctx.warn(&format!(
        "and could not reach {target} over SSH to ingest the active key."
    ));
    ctx.warn("Pass --new-key if you want to generate a fresh identity for this host.");
    1
}

/// Phase 1, branch C: generate a brand-new host identity (and, for
/// workstations, a Syncthing identity).
fn resolve_new_identity(ctx: &mut Ctx, host: &str, staging: &TempDir) -> Result<(), i32> {
    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    let key_age = host_dir.join("key.age");
    let key_pub = host_dir.join("key.pub");
    let priv_key = staging.join("id_ed25519");
    let pub_key = staging.join("id_ed25519.pub");

    ctx.say(&format!("==> Initializing new host identity for {host}..."));
    // Unguarded under `set -e`: a failing ssh-keygen aborts the run.
    let generated = ctx
        .run(Request::new(
            "ssh-keygen",
            [
                "-t",
                "ed25519",
                "-N",
                "",
                "-f",
                priv_key.to_string_lossy().as_ref(),
                "-C",
                &format!("root@{host}"),
            ],
        ))
        .map_err(|_| 1)?;
    if let Some(code) = generated.aborted() {
        return Err(code);
    }
    fsx::set_mode(&priv_key, 0o600)
        .and_then(|()| fsx::set_mode(&pub_key, 0o644))
        .map_err(|_| 1)?;

    fsx::copy_file(&pub_key, &key_pub, 0o644).map_err(|_| 1)?;
    ctx.say(&format!(
        "==> Wrote new public key to {key_pub}",
        key_pub = key_pub.display()
    ));

    let encrypted = rage_encrypt(ctx, &priv_key, &key_age).map_err(|_| 1)?;
    if let Some(code) = encrypted.aborted() {
        return Err(code);
    }
    ctx.say(&format!(
        "==> Encrypted new private key to {key_age} with master recipients.",
        key_age = key_age.display()
    ));

    if ctx.has_workstation_role(host) {
        pregenerate_workstation_syncthing(ctx, host)?;
    }

    if ctx.agenix_on_path {
        ctx.say("==> Running agenix rekey for new host...");
        let status = keys::with_backup_slot(ctx, |ctx| {
            match ctx.run(Request::new(ctx.agenix_bin.as_str(), ["rekey"])) {
                Ok(result) if result.code != 0 => ctx.warn(
                    "WARNING: agenix rekey failed. Run 'just rs' manually before deployment.",
                ),
                Err(_) => return 1,
                _ => {}
            }
            0
        });
        if status != 0 {
            return Err(status);
        }
    }
    Ok(())
}

fn pregenerate_workstation_syncthing(ctx: &mut Ctx, host: &str) -> Result<(), i32> {
    let st_dir = ctx.repo(&format!("nix/hosts/{host}/syncthing"));
    let st_key_age = st_dir.join("key.age");
    let st_cert = st_dir.join("cert.pem");
    let st_id = st_dir.join("id");
    if st_key_age.is_file() && st_cert.is_file() && st_id.is_file() {
        return Ok(());
    }
    ctx.say(&format!(
        "==> Pregenerating Syncthing identity for workstation {host}..."
    ));
    std::fs::create_dir_all(&st_dir).map_err(|_| 1)?;
    let temp = TempDir::new("tmp").map_err(|_| 1)?;
    let generated = syncthing_generate(ctx, temp.path()).map_err(|_| 1)?;
    if let Some(code) = generated.aborted() {
        return Err(code);
    }
    let device_id = syncthing_device_id(ctx, temp.path()).map_err(|_| 1)?;
    if let Some(code) = device_id.aborted() {
        return Err(code);
    }
    let device_id = device_id.stdout_str().replace(['\r', '\n'], "");
    fsx::write_file(&st_id, format!("{device_id}\n").as_bytes(), 0o644)
        .and_then(|()| fsx::copy_file(&temp.join("cert.pem"), &st_cert, 0o644))
        .map_err(|_| 1)?;
    let encrypted = rage_encrypt(ctx, &temp.join("key.pem"), &st_key_age).map_err(|_| 1)?;
    if let Some(code) = encrypted.aborted() {
        return Err(code);
    }
    fsx::set_mode(&st_key_age, 0o644).map_err(|_| 1)?;
    // `temp` drops here, removing the plaintext Syncthing key.
    ctx.say(&format!(
        "==> Wrote Syncthing identity ({device_id}) and encrypted key for {host}."
    ));
    Ok(())
}

// Only this subtree is restored into and copied to the target. Keep the
// working keys in its parent so they never appear at the filesystem root.
fn extra_files_dir(staging: &TempDir) -> PathBuf {
    staging.join("extra-files")
}

/// Stage the resolved keys into the standard and impermanence paths that
/// nixos-anywhere copies onto the target.
fn stage_host_keys(staging: &TempDir) -> std::io::Result<()> {
    let priv_key = staging.join("id_ed25519");
    let pub_key = staging.join("id_ed25519.pub");
    for base in ["etc/ssh", "persist/host/etc/ssh"] {
        let dir = extra_files_dir(staging).join(base);
        std::fs::create_dir_all(&dir)?;
        fsx::copy_file(&priv_key, &dir.join("ssh_host_ed25519_key"), 0o600)?;
        fsx::copy_file(&pub_key, &dir.join("ssh_host_ed25519_key.pub"), 0o644)?;
    }
    Ok(())
}

/// `nix eval [--raw] .#nixosConfigurations.HOST.config.features.backup.<option>`,
/// falling back like the shell's `|| echo <default>`.
fn eval_backup_option(
    ctx: &mut Ctx,
    host: &str,
    option: &str,
    fallback: &str,
    raw: bool,
) -> String {
    let flake_ref = format!(".#nixosConfigurations.{host}.config.features.backup.{option}");
    let outcome = ctx.run(
        if raw {
            Request::new("nix", ["eval", "--raw", flake_ref.as_str()])
        } else {
            Request::new("nix", ["eval", flake_ref.as_str()])
        }
        .capture(),
    );
    match outcome {
        Ok(result) if result.code == 0 => result.stdout_str().trim_end_matches('\n').to_string(),
        _ => fallback.to_string(),
    }
}

fn reimage(ctx: &mut Ctx, parsed: cli::ReimageHost) -> i32 {
    let host = parsed.host.clone().unwrap_or_default();
    let target = parsed
        .target
        .clone()
        .unwrap_or_else(|| format!("root@{host}"));
    let target_host = target_hostname(&target).to_string();

    if target_host.starts_with('-') {
        ctx.warn("ERROR: Target hostname cannot start with a dash.");
        return 1;
    }
    let target_ip = resolve_target_ip(ctx, &target_host);
    if is_tailscale_ip(&target_ip) || target_host.ends_with(".ts.net") {
        return refuse_tailscale(ctx, &target, &target_host, &target_ip);
    }

    let ssh_timeout_args = ssh_timeout_args(&parsed.ssh_timeout);

    if let Err(error) = preflight(ctx, &target, &parsed.ssh_timeout, parsed.dry_run) {
        ctx.warn(&format!("WARNING: Pre-flight SSH check errored: {error}"));
    }

    if parsed.debug {
        ctx.trace.store(true, std::sync::atomic::Ordering::Relaxed);
    }

    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    if !fsx::is_directory(&host_dir) {
        ctx.warn(&format!(
            "ERROR: Host directory '{host_dir}' not found!",
            host_dir = host_dir.display()
        ));
        ctx.warn("Valid hosts in repo:");
        for name in ctx.host_dirs().unwrap_or_default() {
            ctx.warn(&name);
        }
        return 1;
    }

    let staging = match TempDir::new("nixos-reimage") {
        Ok(staging) => staging,
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not create temp directory: {error}"));
            return 1;
        }
    };

    let key_age = host_dir.join("key.age");
    let key_pub = host_dir.join("key.pub");
    let resolved = if key_age.is_file() && !parsed.new_key {
        resolve_existing_identity(ctx, &host, &staging)
    } else if key_pub.is_file() && !parsed.new_key {
        resolve_live_identity(ctx, &host, &target, &parsed.ssh_timeout, &staging)
    } else {
        resolve_new_identity(ctx, &host, &staging)
    };
    if let Err(code) = resolved {
        return code;
    }

    if let Err(error) = std::fs::DirBuilder::new()
        .mode(0o700)
        .create(extra_files_dir(&staging))
        .and_then(|()| stage_host_keys(&staging))
    {
        ctx.warn(&format!("ERROR: Could not stage host keys: {error}"));
        return 1;
    }
    ctx.say(&format!(
        "==> Staged SSH host keys in {}",
        extra_files_dir(&staging).display()
    ));

    let backup_enabled = eval_backup_option(ctx, &host, "enable", "false", false);
    let backup_repo = eval_backup_option(ctx, &host, "repository", "", true);

    if backup_enabled == "true" && !backup_repo.is_empty() && !parsed.no_restore {
        phased_reimage(
            ctx,
            &parsed,
            &host,
            &target,
            &ssh_timeout_args,
            &backup_repo,
            &staging,
        )
    } else {
        single_shot_reimage(ctx, &parsed, &host, &target, &ssh_timeout_args, &staging)
    }
}

fn anywhere_command(
    parsed: &cli::ReimageHost,
    host: &str,
    target: &str,
    phases: &str,
    ssh_timeout_args: &[String],
    extra_files: Option<&TempDir>,
) -> Vec<String> {
    let mut command = Vec::new();
    command.push("nixos-anywhere".to_string());
    if let Some(staging) = extra_files {
        command.push("--extra-files".to_string());
        command.push(extra_files_dir(staging).to_string_lossy().into_owned());
    }
    command.push("--flake".to_string());
    command.push(format!(".#{host}"));
    command.push("--phases".to_string());
    command.push(phases.to_string());
    command.extend(ssh_timeout_args.iter().cloned());
    if parsed.debug {
        command.push("--debug".to_string());
    }
    command.extend(parsed.extra_args.iter().cloned());
    command.push(target.to_string());
    command
}

fn run_anywhere(ctx: &mut Ctx, command: &[String]) -> Result<(), i32> {
    let outcome = ctx
        .run(Request::new(
            command[0].as_str(),
            command[1..].iter().map(String::as_str),
        ))
        .map_err(|_| 1)?;
    if let Some(code) = outcome.aborted() {
        return Err(code);
    }
    Ok(())
}

fn dry_run_listing(ctx: &mut Ctx, staging: &TempDir) -> i32 {
    ctx.say("==> [DRY RUN] Staged files:");
    ctx.run(Request::new(
        "ls",
        ["-laR", extra_files_dir(staging).to_string_lossy().as_ref()],
    ))
    .map(|result| result.code)
    .unwrap_or(1)
}

/// Phased re-imaging with Restic restore (backup-enabled hosts).
fn phased_reimage(
    ctx: &mut Ctx,
    parsed: &cli::ReimageHost,
    host: &str,
    target: &str,
    ssh_timeout_args: &[String],
    backup_repo: &str,
    staging: &TempDir,
) -> i32 {
    ctx.say(&format!(
        "==> Host {host} has features.backup enabled ({backup_repo})."
    ));
    ctx.say("==> Executing phased re-imaging with automated Restic restore...");

    // Require access to the restore secrets before wiping disks.
    let environment = match restic_environment(ctx) {
        Ok(env) => env,
        Err(code) => return code,
    };

    // Step 1: disk partitioning.
    let disko_phases = if parsed.phases.contains("kexec") {
        "kexec,disko"
    } else {
        "disko"
    };
    let disko_command =
        anywhere_command(parsed, host, target, disko_phases, ssh_timeout_args, None);
    if parsed.dry_run {
        ctx.say(&format!(
            "==> [DRY RUN] Step 1 (Disko): {}",
            disko_command.join(" ")
        ));
    } else {
        ctx.say("==> Running Disko partitioning...");
        if let Err(code) = run_anywhere(ctx, &disko_command) {
            return code;
        }
    }

    // Step 2: Restic restore into the staging directory.
    if parsed.dry_run {
        ctx.say(&format!(
            "==> [DRY RUN] Step 2 (Restore): Would check {backup_repo} for snapshots and restore into {}",
            extra_files_dir(staging).display()
        ));
    } else if let Some(env) = environment
        && let Err(code) = restore_snapshots(ctx, host, backup_repo, staging, &env)
    {
        return code;
    }

    // Step 3: install and reboot.
    let mut install_command = anywhere_command(
        parsed,
        host,
        target,
        "install,reboot",
        ssh_timeout_args,
        Some(staging),
    );
    if let Err(code) = apply_restored_home_ownership(ctx, staging, &mut install_command) {
        return code;
    }
    if parsed.dry_run {
        ctx.say(&format!(
            "==> [DRY RUN] Step 3 (Install & Reboot): {}",
            install_command.join(" ")
        ));
        return dry_run_listing(ctx, staging);
    }
    ctx.say("==> Installing NixOS...");
    if let Err(code) = run_anywhere(ctx, &install_command) {
        return code;
    }

    complete(ctx, host)
}

/// Restores host and user snapshots, then re-applies the staged SSH keys
/// over any restored older keys.
fn restore_snapshots(
    ctx: &mut Ctx,
    host: &str,
    backup_repo: &str,
    staging: &TempDir,
    env: &Environment,
) -> Result<(), i32> {
    ctx.say(&format!(
        "==> Checking for existing host snapshots for {host} in {backup_repo}..."
    ));
    restore_tag(
        ctx,
        host,
        backup_repo,
        staging,
        env,
        SnapshotTag {
            tag: "host",
            success: "==> Host state restore complete.",
            failure_warning: &format!(
                "WARNING: Failed to restore host snapshot for {host} from {backup_repo}; continuing with fresh state."
            ),
            none_message: &format!(
                "==> No host snapshots found for {host} in {backup_repo}. Continuing with fresh /persist/host."
            ),
        },
    )?;

    ctx.say(&format!(
        "==> Checking for user snapshots for {host} in {backup_repo}..."
    ));
    restore_tag(
        ctx,
        host,
        backup_repo,
        staging,
        env,
        SnapshotTag {
            tag: "user",
            success: "==> User state restore complete.",
            failure_warning: &format!(
                "WARNING: Failed to restore user snapshot for {host} from {backup_repo}; continuing."
            ),
            none_message: &format!("==> No user snapshots found for {host} in {backup_repo}."),
        },
    )?;

    // Re-apply staged SSH host keys over any restored older keys.
    stage_host_keys(staging).map_err(|_| 1)
}

/// Per-tag restore parameters: which Restic tag to restore plus the messages
/// emitted on success, on restore failure, and when no snapshots exist.
struct SnapshotTag<'a> {
    tag: &'a str,
    success: &'a str,
    failure_warning: &'a str,
    none_message: &'a str,
}

fn restore_tag(
    ctx: &mut Ctx,
    host: &str,
    backup_repo: &str,
    staging: &TempDir,
    env: &Environment,
    spec: SnapshotTag<'_>,
) -> Result<(), i32> {
    let SnapshotTag {
        tag,
        success,
        failure_warning,
        none_message,
    } = spec;
    // `restic ... --json 2>/dev/null || true`
    let snapshots = ctx.run(
        Request::new(
            "restic",
            [
                "-r",
                backup_repo,
                "snapshots",
                "--host",
                host,
                "--tag",
                tag,
                "--json",
            ],
        )
        .env(env.to_vec())
        .capture()
        .discard_stderr(),
    );
    let snapshots = match snapshots {
        Ok(outcome) if outcome.code == 0 => outcome,
        _ => Outcome::ok(Vec::new()),
    };
    // `echo "$SNAPS" | jq -e 'length > 0' >/dev/null 2>&1`
    let nonempty = !snapshots.stdout.is_empty()
        && ctx
            .run(
                Request::new("jq", ["-e", "length > 0"])
                    .stdin(snapshots.stdout.clone())
                    .null_stdout()
                    .discard_stderr(),
            )
            .map(|outcome| outcome.code == 0)
            .unwrap_or(false);

    if !nonempty {
        ctx.say(none_message);
        return Ok(());
    }

    ctx.say(&format!(
        "==> Found {tag} snapshots! Restoring latest {tag} snapshot into {}...",
        extra_files_dir(staging).display()
    ));
    let restore = ctx.run(
        Request::new(
            "restic",
            [
                "-r",
                backup_repo,
                "restore",
                "latest",
                "--host",
                host,
                "--tag",
                tag,
                "--target",
                extra_files_dir(staging).to_string_lossy().as_ref(),
            ],
        )
        .env(env.to_vec()),
    );
    match restore {
        Ok(outcome) if outcome.code == 0 => ctx.say(success),
        _ => ctx.warn(failure_warning),
    }
    Ok(())
}

type Environment = Vec<(OsString, OsString)>;

/// Keep credentials separate from the files sent to the target.
fn restic_environment(ctx: &mut Ctx) -> Result<Option<Environment>, i32> {
    let temp = TempDir::new("restic").map_err(|_| 1)?;
    let mut password = Vec::new();
    if let Some(path) = decrypt_secret(ctx, &temp, "restic_password")? {
        password = std::fs::read(path).map_err(|_| 1)?;
        while password.last() == Some(&b'\n') {
            password.pop();
        }
    }
    let mut env = match decrypt_secret(ctx, &temp, "restic_r2_env")? {
        Some(path) => source_env(ctx, &path)?,
        None => std::env::vars_os().collect(),
    };
    if password.is_empty() {
        return Ok(None);
    }
    env.push(("RESTIC_PASSWORD".into(), OsString::from_vec(password)));
    Ok(Some(env))
}

fn decrypt_secret(ctx: &mut Ctx, temp: &TempDir, name: &str) -> Result<Option<PathBuf>, i32> {
    let file = ctx.repo(&format!("nix/core/secrets/secret_files/{name}.age"));
    if !file.is_file() {
        return Ok(None);
    }
    let path = temp.join(name);
    let ids = identities(ctx);
    if matches!(
        keys::master_decrypt(ctx.runner.as_mut(), &ids, &file, &path),
        Ok(true)
    ) {
        return Ok(Some(path));
    }
    ctx.warn(&format!(
        "FATAL ERROR: Could not decrypt {} for backup restore.",
        file.display()
    ));
    keys::master_identity_hint(ctx.err.as_mut());
    ctx.warn("Pass --no-restore to deliberately re-image without restoring state.");
    Err(1)
}

fn source_env(ctx: &mut Ctx, path: &Path) -> Result<Environment, i32> {
    let result = ctx
        .run(
            Request::new(
                "bash",
                [
                    "-euc",
                    r#"set -a; source "$1" >/dev/null; env -0"#,
                    "_",
                    path.to_str().ok_or(1)?,
                ],
            )
            .capture()
            .discard_stderr(),
        )
        .map_err(|_| 1)?;
    if let Some(code) = result.aborted() {
        ctx.warn("ERROR: Could not load the Restic environment.");
        return Err(code);
    }
    result
        .stdout
        .split(|b| *b == 0)
        .filter(|entry| !entry.is_empty())
        .map(|entry| {
            let i = entry.iter().position(|b| *b == b'=').ok_or(1)?;
            Ok((
                OsString::from_vec(entry[..i].to_vec()),
                OsString::from_vec(entry[i + 1..].to_vec()),
            ))
        })
        .collect()
}

/// Adds `--chown` for every restored home so first-boot NixOS sees the
/// right owner, using the uid/gid maps restored with the host state.
fn apply_restored_home_ownership(
    ctx: &mut Ctx,
    staging: &TempDir,
    install_command: &mut Vec<String>,
) -> Result<(), i32> {
    let home_root = extra_files_dir(staging).join("persist/user/home");
    if !home_root.is_dir() {
        return Ok(());
    }
    let uid_map = extra_files_dir(staging).join("persist/host/var/lib/nixos/uid-map");
    let gid_map = extra_files_dir(staging).join("persist/host/var/lib/nixos/gid-map");
    let mut homes = fsx::subdirectory_names(&home_root).map_err(|_| 1)?;
    homes.sort();
    for user_name in homes {
        let mut user_uid = String::new();
        let mut user_gid = String::new();
        if uid_map.is_file() && gid_map.is_file() {
            user_uid = query_jq(
                ctx,
                &["-r", "--arg", "u", user_name.as_str(), ".[$u] // empty"],
                &uid_map,
            )?;
            user_gid = query_jq(ctx, &["-r", ".users // empty"], &gid_map)?;
        }
        if user_uid.is_empty() || user_gid.is_empty() {
            ctx.warn(&format!(
                "FATAL ERROR: Restored /persist/user/home/{user_name}, but cannot determine its uid/gid"
            ));
            ctx.warn(
                "from the restored /var/lib/nixos maps. Refusing to install a root-owned home.",
            );
            return Err(1);
        }
        ctx.say(&format!(
            "==> Restored home /home/{user_name} will be owned by {user_uid}:{user_gid}"
        ));
        install_command.push("--chown".to_string());
        install_command.push(format!("/persist/user/home/{user_name}"));
        install_command.push(format!("{user_uid}:{user_gid}"));
    }
    Ok(())
}

/// `jq <flags> <file>`; a failing jq aborts, like the shell's unguarded
/// command substitution under `set -e`.
fn query_jq(ctx: &mut Ctx, flags: &[&str], file: &Path) -> Result<String, i32> {
    let mut args = flags.to_vec();
    let file_arg = file.to_string_lossy().into_owned();
    args.push(file_arg.as_str());
    let outcome = ctx.run(Request::new("jq", args).capture()).map_err(|_| 1)?;
    if let Some(code) = outcome.aborted() {
        return Err(code);
    }
    Ok(outcome.stdout_str().trim_end_matches('\n').to_string())
}

/// Single-shot re-imaging when no Restic restore is configured or disabled.
fn single_shot_reimage(
    ctx: &mut Ctx,
    parsed: &cli::ReimageHost,
    host: &str,
    target: &str,
    ssh_timeout_args: &[String],
    staging: &TempDir,
) -> i32 {
    let command = anywhere_command(
        parsed,
        host,
        target,
        &parsed.phases,
        ssh_timeout_args,
        Some(staging),
    );
    if parsed.dry_run {
        ctx.say("==> [DRY RUN] Command that would be executed:");
        ctx.say(&format!("    {}", command.join(" ")));
        return dry_run_listing(ctx, staging);
    }
    ctx.say("==> Executing nixos-anywhere...");
    if let Err(code) = run_anywhere(ctx, &command) {
        return code;
    }
    complete(ctx, host)
}

fn complete(ctx: &mut Ctx, host: &str) -> i32 {
    ctx.say("============================================================");
    ctx.say(&format!("==> Host {host} re-imaging complete!"));
    ctx.say("==> The host is rebooting with its original SSH identity.");
    ctx.say("============================================================");
    0
}
