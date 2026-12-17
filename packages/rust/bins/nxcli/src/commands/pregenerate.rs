//! `pregenerate-syncthing-keys`: create Syncthing TLS keypairs and device
//! IDs for workstations before their first deployment.

use std::path::Path;

use nxcli_core::cli::Parse;
use nxcli_core::commands::{
    Ctx, rage_encrypt, refuse_with_usage, syncthing_device_id, syncthing_generate,
};
use nxcli_core::fsx::{self, TempDir};
use nxcli_core::runner::Request;

use crate::cli;

pub fn run(ctx: &mut Ctx, args: Vec<String>) -> i32 {
    match cli::pregenerate_syncthing_keys(&args) {
        Parse::Ok(parsed) => pregenerate(ctx, parsed),
        Parse::Help => {
            ctx.say(cli::USAGE_PREGENERATE_SYNCTHING_KEYS.trim_end_matches('\n'));
            0
        }
        Parse::Refuse {
            message,
            usage_on_stderr,
            code,
        } => refuse_with_usage(
            ctx,
            cli::USAGE_PREGENERATE_SYNCTHING_KEYS,
            &message,
            usage_on_stderr,
            code,
        ),
    }
}

fn pregenerate(ctx: &mut Ctx, parsed: cli::PregenerateSyncthingKeys) -> i32 {
    let hosts = if parsed.hosts.is_empty() {
        ctx.workstation_hosts().unwrap_or_default()
    } else {
        parsed.hosts
    };

    if hosts.is_empty() {
        ctx.say("No workstation hosts found.");
        return 0;
    }

    ctx.say(&format!(
        "==> Pregenerating Syncthing keys for: {}",
        hosts.join(" ")
    ));

    let mut any_generated = false;
    for host in &hosts {
        match pregenerate_host(ctx, host, parsed.force) {
            Ok(generated) => any_generated |= generated,
            Err(code) => return code,
        }
    }

    if any_generated && parsed.do_rekey {
        run_rekey(ctx);
    }

    ctx.say("==> Finished.");
    0
}

/// Generates keys for one host. `Ok(true)` means a new keypair was written.
/// `Err(code)` aborts the run, mirroring `set -euo pipefail`.
fn pregenerate_host(ctx: &mut Ctx, host: &str, force: bool) -> Result<bool, i32> {
    let host_dir = ctx.repo(&format!("nix/hosts/{host}"));
    if !fsx::is_directory(&host_dir) {
        ctx.warn(&format!(
            "ERROR: Directory {host_dir} does not exist!",
            host_dir = host_dir.display()
        ));
        return Err(1);
    }

    let st_dir = host_dir.join("syncthing");
    if let Err(error) = std::fs::create_dir_all(&st_dir) {
        ctx.warn(&format!(
            "ERROR: Could not create {st_dir}: {error}",
            st_dir = st_dir.display()
        ));
        return Err(1);
    }

    let key_age = st_dir.join("key.age");
    let cert_file = st_dir.join("cert.pem");
    let id_file = st_dir.join("id");

    if key_age.is_file() && cert_file.is_file() && id_file.is_file() && !force {
        let current_id = std::fs::read_to_string(&id_file)
            .map(|text| text.trim().to_string())
            .unwrap_or_else(|_| "unknown".to_string());
        ctx.say(&format!(
            "--> {host}: Keys already exist (Device ID: {current_id}). Skipping (use -f to force)."
        ));
        return Ok(false);
    }

    ctx.say(&format!("--> Generating Syncthing keypair for {host}..."));
    let temp = match TempDir::new("tmp") {
        Ok(temp) => temp,
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not create temp directory: {error}"));
            return Err(1);
        }
    };

    let device_id = generate_device_id(ctx, host, temp.path())?;
    store_identity(ctx, &temp, &st_dir, &device_id)?;
    // The temp dir (holding the plaintext key) drops here, removing it.

    ctx.say(&format!(
        "    Saved ID:   {id_file} ({device_id})",
        id_file = id_file.display()
    ));
    ctx.say(&format!(
        "    Saved cert: {cert_file}",
        cert_file = cert_file.display()
    ));
    ctx.say(&format!(
        "    Saved key:  {key_age} (encrypted)",
        key_age = key_age.display()
    ));
    Ok(true)
}

/// Runs `syncthing generate` and `syncthing device-id` inside the private
/// temp home and returns the device ID. Aborts the run on failure.
fn generate_device_id(ctx: &mut Ctx, host: &str, home: &Path) -> Result<String, i32> {
    // Both calls are unguarded under `set -e`: a failure aborts the run with
    // syncthing's exit code.
    match syncthing_generate(ctx, home) {
        Ok(outcome) if outcome.code == 0 => {}
        Ok(outcome) => return Err(outcome.code),
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not run syncthing: {error}"));
            return Err(1);
        }
    }

    // `syncthing --home TMP device-id 2>/dev/null | tr -d '\r\n'` with
    // pipefail: a failing syncthing aborts the run.
    let device_id = match syncthing_device_id(ctx, home) {
        Ok(outcome) if outcome.code == 0 => outcome.stdout_str().replace(['\r', '\n'], ""),
        Ok(outcome) => return Err(outcome.code),
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not run syncthing: {error}"));
            return Err(1);
        }
    };
    if device_id.is_empty() {
        ctx.warn(&format!(
            "ERROR: Failed to calculate Syncthing device ID for {host}"
        ));
        return Err(1);
    }
    Ok(device_id)
}

/// Writes the device ID and certificate into `st_dir`, encrypts the private
/// key with the master recipients, and sets the committed modes. Aborts the
/// run on failure.
fn store_identity(
    ctx: &mut Ctx,
    temp: &TempDir,
    st_dir: &Path,
    device_id: &str,
) -> Result<(), i32> {
    let key_age = st_dir.join("key.age");
    let cert_file = st_dir.join("cert.pem");
    let id_file = st_dir.join("id");

    if let Err(error) = fsx::write_file(&id_file, format!("{device_id}\n").as_bytes(), 0o644) {
        ctx.warn(&format!(
            "ERROR: Could not write {id_file}: {error}",
            id_file = id_file.display()
        ));
        return Err(1);
    }
    if let Err(error) = fsx::copy_file(&temp.join("cert.pem"), &cert_file, 0o644) {
        ctx.warn(&format!(
            "ERROR: Could not write {cert_file}: {error}",
            cert_file = cert_file.display()
        ));
        return Err(1);
    }
    let encrypted = rage_encrypt(ctx, &temp.join("key.pem"), &key_age);
    match encrypted {
        Ok(outcome) if outcome.code == 0 => {}
        Ok(outcome) => return Err(outcome.code),
        Err(error) => {
            ctx.warn(&format!("ERROR: Could not encrypt Syncthing key: {error}"));
            return Err(1);
        }
    }
    if let Err(error) = fsx::set_mode(&key_age, 0o644) {
        ctx.warn(&format!(
            "ERROR: Could not set mode on {key_age}: {error}",
            key_age = key_age.display()
        ));
        return Err(1);
    }
    Ok(())
}

/// Rekeys after generation, warning instead of aborting on failure.
fn run_rekey(ctx: &mut Ctx) {
    if ctx.agenix_on_path {
        ctx.say("==> Running agenix rekey...");
        let rekey = ctx.run(Request::new(ctx.agenix_bin.as_str(), ["rekey"]));
        if !matches!(&rekey, Ok(outcome) if outcome.code == 0) {
            ctx.warn("WARNING: agenix rekey failed. Run 'just rs' manually.");
        }
    } else {
        ctx.say("==> Keys generated. Run 'just rekey-secrets' (or 'just rs') to rekey for target hosts.");
    }
}
