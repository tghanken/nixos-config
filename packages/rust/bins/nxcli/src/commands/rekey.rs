//! `rekey-secrets`: verify every host key pair before handing over to
//! `agenix rekey`, and provide the `edit` convenience branch.

use nxcli_core::cli::Parse;
use nxcli_core::commands::Ctx;
use nxcli_core::fsx::{self, TempDir};
use nxcli_core::keys::{self, MasterIdentities};
use nxcli_core::runner::Request;

use crate::cli;

pub fn run(ctx: &mut Ctx, args: Vec<String>) -> i32 {
    // `rekey-secrets` accepts every argument: `edit <file>` delegates to
    // `agenix edit` and anything else is passthrough for `agenix rekey`
    // (minus `--check-only`), so parsing never refuses.
    match cli::rekey_secrets(&args) {
        Parse::Ok(parsed) => keys::with_backup_slot(ctx, |ctx| rekey(ctx, parsed)),
        Parse::Help | Parse::Refuse { .. } => 1,
    }
}

fn identities(ctx: &Ctx) -> MasterIdentities {
    MasterIdentities {
        age_master: ctx.age_master_identity.clone(),
        identity_dir: ctx.master_identity_dir.clone(),
        plugin_available: ctx.yubikey_plugin_available,
    }
}

fn rekey(ctx: &mut Ctx, parsed: cli::RekeySecrets) -> i32 {
    // `rekey-secrets edit <file>` delegates to `agenix edit` and propagates
    // its exit status.
    if let Some(edit_args) = parsed.edit {
        return ctx
            .run(Request::new(
                ctx.agenix_bin.as_str(),
                std::iter::once("edit").chain(edit_args.iter().map(String::as_str)),
            ))
            .map(|outcome| outcome.code)
            .unwrap_or(1);
    }

    ctx.say("============================================================");
    ctx.say("==> Verifying host keys before rekeying...");
    ctx.say("============================================================");

    let temp = match TempDir::new("nixos-rekey-verify") {
        Ok(temp) => temp,
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not create temp directory: {error}"));
            return 1;
        }
    };

    let mut check_failed = false;
    let mut verified = 0;

    for host in ctx.host_dirs().unwrap_or_default() {
        let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
        let key_age = host_dir.join("key.age");
        let key_pub = host_dir.join("key.pub");

        if !key_age.is_file() {
            ctx.warn(&format!(
                "[ERROR] {host}: Missing encrypted private key ({key_age})!",
                key_age = key_age.display()
            ));
            ctx.warn(&format!(
                "  Run 'nix run .#ingest-host-keys -- {host}' to ingest or generate."
            ));
            check_failed = true;
            continue;
        }
        if !key_pub.is_file() {
            ctx.warn(&format!(
                "[ERROR] {host}: Missing public key ({key_pub})!",
                key_pub = key_pub.display()
            ));
            check_failed = true;
            continue;
        }

        let decrypted_key = temp.join(format!("{host}_priv"));
        let ids = identities(ctx);
        let decrypted = keys::master_decrypt(ctx.runner.as_mut(), &ids, &key_age, &decrypted_key);
        match decrypted {
            Ok(true) => {}
            _ => {
                ctx.warn(&format!(
                    "[ERROR] {host}: Failed to decrypt {key_age} using available master identities!", key_age = key_age.display()));
                keys::master_identity_hint(ctx.err.as_mut());
                check_failed = true;
                continue;
            }
        }
        if let Err(error) = fsx::set_mode(&decrypted_key, 0o600) {
            ctx.warn(&format!(
                "[ERROR] {host}: Could not secure decrypted key: {error}"
            ));
            check_failed = true;
            continue;
        }

        match keys::keys_match(ctx.runner.as_mut(), &decrypted_key, &key_pub) {
            Ok(true) => {}
            Ok(false) => {
                let (_, derived) =
                    keys::derive_pubkey(ctx.runner.as_mut(), &decrypted_key).unwrap_or((1, None));
                let expected =
                    keys::normalize_pubkey_file(ctx.runner.as_mut(), &key_pub).unwrap_or_default();
                ctx.warn(&format!(
                    "[ERROR] {host}: key.pub does NOT match decrypted key.age!"
                ));
                ctx.warn(&format!(
                    "  Derived from key.age: {}",
                    derived.unwrap_or_default()
                ));
                ctx.warn(&format!("  Committed in key.pub: {expected}"));
                check_failed = true;
                let _ = std::fs::remove_file(&decrypted_key);
                continue;
            }
            Err(error) => {
                ctx.warn(&format!("[ERROR] {host}: Key verification failed: {error}"));
                check_failed = true;
                let _ = std::fs::remove_file(&decrypted_key);
                continue;
            }
        }
        let _ = std::fs::remove_file(&decrypted_key);
        verified += 1;
        ctx.say(&format!("[OK] {host}: key.age matches key.pub"));
    }

    if check_failed {
        ctx.warn("============================================================");
        ctx.warn("FATAL: Host key verification failed! Aborting rekeying.");
        ctx.warn("Secrets will NOT be rekeyed until all key.pub values correspond to key.age.");
        ctx.warn("============================================================");
        // The temp dir drops here, removing every decrypted key; the EXIT
        // trap also clears the identity slot.
        return 1;
    }

    ctx.say(&format!(
        "==> All {verified} host key pairs verified successfully."
    ));

    if parsed.check_only {
        ctx.say("==> Verification check passed (--check-only).");
        return 0;
    }

    ctx.say("==> Running agenix rekey...");
    ctx.say("============================================================");

    let mut rekey_args: Vec<&str> = vec!["rekey"];
    rekey_args.extend(parsed.passthrough.iter().map(String::as_str));
    ctx.run(Request::new(ctx.agenix_bin.as_str(), rekey_args))
        .map(|outcome| outcome.code)
        .unwrap_or(1)
}
