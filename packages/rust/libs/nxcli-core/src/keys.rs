//! Key handling shared by the subcommands: the Rust equivalents of the shell
//! helpers in `nix/lib/keys.nix`. Key material is never written to stdout or
//! logs; decrypted files are always written straight to their (private) temp
//! paths and removed by the callers' temp-dir guards.

use std::path::Path;

use crate::fsx;
use crate::runner::{Outcome, Request, Runner};

/// First line of the throwaway backup identity placeholder.
pub const THROWAWAY_MARKER: &str =
    "# throwaway placeholder: decrypts nothing (see nix/lib/keys.nix)";

/// The age recipient prefix of the master YubiKey plugin.
pub const RECIPIENT_PREFIX: &str = "age1yubikey1";

const AWK_PROGRAM: &str = "{print $1, $2}";

/// Where master identities come from, mirroring `master_decrypt` in
/// `nix/lib/keys.nix`. Owned so callers can build it before handing the
/// runner mutably to a decrypt call.
pub struct MasterIdentities {
    /// `$AGE_MASTER_IDENTITY`: a plain age identity file (the offline backup
    /// key), when set and present.
    pub age_master: Option<std::path::PathBuf>,
    /// Directory holding the non-secret master YubiKey plugin identity stubs.
    pub identity_dir: std::path::PathBuf,
    /// Shell `command -v age-plugin-yubikey`.
    pub plugin_available: bool,
}

/// `true` when `program` is on `$PATH` (shell `command -v`).
pub fn on_path(program: &str) -> bool {
    std::env::var_os("PATH")
        .map(|paths| std::env::split_paths(&paths).any(|dir| dir.join(program).is_file()))
        .unwrap_or(false)
}

/// `awk '{print $1, $2}' FILE` — the committed public key shape.
pub fn normalize_pubkey_file(runner: &mut dyn Runner, file: &Path) -> Result<String, i32> {
    let outcome = runner
        .run(Request::new("awk", [AWK_PROGRAM, file.to_string_lossy().as_ref()]).capture())
        .map_err(|_| 1)?;
    if let Some(code) = outcome.aborted() {
        return Err(code);
    }
    Ok(outcome.stdout_str().trim().to_string())
}

/// `ssh-keygen -y -f KEY 2>/dev/null | awk '{print $1, $2}'`.
///
/// Returns the ssh-keygen exit code and the normalized public key when the
/// derivation produced one. Callers under `set -e` abort on a non-zero code;
/// callers inside conditionals treat failure as "no match".
pub fn derive_pubkey(
    runner: &mut dyn Runner,
    priv_key: &Path,
) -> std::io::Result<(i32, Option<String>)> {
    let derived = runner.run(
        Request::new(
            "ssh-keygen",
            ["-y", "-f", priv_key.to_string_lossy().as_ref()],
        )
        .capture()
        .discard_stderr(),
    )?;
    if derived.code != 0 {
        return Ok((derived.code, None));
    }
    let normalized = runner.run(
        Request::new("awk", [AWK_PROGRAM])
            .stdin(derived.stdout.clone())
            .capture(),
    )?;
    let text = normalized.stdout_str();
    let trimmed = text.trim();
    Ok((
        normalized.code,
        (!trimmed.is_empty()).then(|| trimmed.to_string()),
    ))
}

/// `keys_match PRIV PUB` — the derived public key equals the committed one.
pub fn keys_match(
    runner: &mut dyn Runner,
    priv_key: &Path,
    pub_file: &Path,
) -> std::io::Result<bool> {
    let (_, derived) = derive_pubkey(runner, priv_key)?;
    let Ok(expected) = normalize_pubkey_file(runner, pub_file) else {
        return Ok(false);
    };
    Ok(match derived {
        Some(derived) => !expected.is_empty() && derived == expected,
        None => false,
    })
}

/// Extracts `age1yubikey1...` recipients from text (the shell pipes through
/// `grep -Eo 'age1yubikey1[0-9a-z]+'`; scanning natively keeps the same
/// results without invoking grep).
pub fn recipients(text: &str) -> Vec<String> {
    let bytes = text.as_bytes();
    let prefix = RECIPIENT_PREFIX.as_bytes();
    let mut found = Vec::new();
    let mut index = 0;
    while index + prefix.len() <= bytes.len() {
        if &bytes[index..index + prefix.len()] == prefix {
            let mut end = index + prefix.len();
            while end < bytes.len()
                && (bytes[end].is_ascii_digit() || bytes[end].is_ascii_lowercase())
            {
                end += 1;
            }
            found.push(text[index..end].to_string());
            index = end;
        } else {
            index += 1;
        }
    }
    found
}

fn first_recipient(text: &str) -> Option<String> {
    recipients(text).into_iter().next()
}

fn stub_files(identity_dir: &Path) -> std::io::Result<Vec<std::path::PathBuf>> {
    let mut stubs: Vec<_> = std::fs::read_dir(identity_dir)?
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.ends_with(".pub"))
                && path.is_file()
        })
        .collect();
    stubs.sort();
    Ok(stubs)
}

/// `master_decrypt IN OUT` — decrypts with whichever master identity is
/// available: `$AGE_MASTER_IDENTITY`, then any connected master YubiKey.
pub fn master_decrypt(
    runner: &mut dyn Runner,
    identities: &MasterIdentities,
    input: &Path,
    output: &Path,
) -> std::io::Result<bool> {
    let input = input.to_string_lossy().into_owned();
    let output = output.to_string_lossy().into_owned();
    if let Some(identity) = identities
        .age_master
        .as_deref()
        .filter(|path| path.is_file())
    {
        let identity = identity.to_string_lossy().into_owned();
        let outcome = runner.run(Request::new(
            "rage",
            [
                "-d",
                "-i",
                identity.as_str(),
                "-o",
                output.as_str(),
                input.as_str(),
            ],
        ))?;
        if outcome.code == 0 {
            return Ok(true);
        }
    }
    if !identities.plugin_available {
        return Ok(false);
    }
    let listed = runner.run(
        Request::new("age-plugin-yubikey", ["--list"])
            .capture()
            .discard_stderr(),
    )?;
    if listed.code != 0 {
        return Ok(false);
    }
    let connected = recipients(&listed.stdout_str());
    for stub in stub_files(&identities.identity_dir)? {
        let Some(recipient) = std::fs::read_to_string(&stub)
            .ok()
            .and_then(|text| first_recipient(&text))
        else {
            continue;
        };
        if !connected.contains(&recipient) {
            continue;
        }
        let stub = stub.to_string_lossy().into_owned();
        let outcome = runner.run(Request::new(
            "rage",
            [
                "-d",
                "-i",
                stub.as_str(),
                "-o",
                output.as_str(),
                input.as_str(),
            ],
        ))?;
        if outcome.code == 0 {
            return Ok(true);
        }
    }
    Ok(false)
}

struct BackupSlotGuard<'a> {
    ctx: &'a mut crate::commands::Ctx,
    slot: std::path::PathBuf,
    status: &'a mut i32,
}

impl Drop for BackupSlotGuard<'_> {
    fn drop(&mut self) {
        let ctx = &mut *self.ctx;
        *self.status = match clear_backup_identity_slot(ctx.runner.as_mut(), &self.slot) {
            Ok(result) => result.code,
            Err(error) => {
                ctx.warn(&format!(
                    "ERROR: Could not clear backup identity slot: {error}"
                ));
                1
            }
        };
    }
}

/// Clear the backup slot even if preparation or the operation is interrupted.
pub fn with_backup_slot(
    ctx: &mut crate::commands::Ctx,
    action: impl FnOnce(&mut crate::commands::Ctx) -> i32,
) -> i32 {
    if !ctx.backup_identity_slot.is_absolute() {
        ctx.warn("ERROR: NX_SLOT must specify an absolute backup identity path.");
        return 1;
    }
    let mut cleanup = 0;
    let guard = BackupSlotGuard {
        slot: ctx.backup_identity_slot.clone(),
        ctx,
        status: &mut cleanup,
    };
    let ctx = &mut *guard.ctx;
    let status = match prepare_backup_identity_slot(
        ctx.runner.as_mut(),
        &ctx.backup_identity_slot,
        ctx.age_master_identity.as_deref(),
    ) {
        Ok(result) if result.code == 0 => action(ctx),
        Ok(result) => result.code,
        Err(error) => {
            ctx.warn(&format!(
                "ERROR: Could not prepare backup identity slot: {error}"
            ));
            1
        }
    };
    drop(guard);
    if status == 0 { cleanup } else { status }
}

fn prepare_backup_identity_slot(
    runner: &mut dyn Runner,
    slot: &Path,
    age_master: Option<&Path>,
) -> std::io::Result<Outcome> {
    if let Some(parent) = slot.parent() {
        std::fs::create_dir_all(parent)?;
        fsx::set_mode(parent, 0o700)?;
    }
    if let Some(identity) = age_master.filter(|path| path.is_file()) {
        let identity = identity.to_string_lossy().into_owned();
        let slot = slot.to_string_lossy().into_owned();
        return runner.run(Request::new(
            "install",
            ["-m", "600", identity.as_str(), slot.as_str()],
        ));
    }
    if slot.is_file() {
        let contents = std::fs::read_to_string(slot).unwrap_or_default();
        if contents.starts_with(THROWAWAY_MARKER) {
            return Ok(Outcome::ok(Vec::new()));
        }
    }
    // Throwaway placeholder: comment line plus a fresh rage key.
    write_placeholder(runner, slot, false)
}

fn write_placeholder(
    runner: &mut dyn Runner,
    slot: &Path,
    cleanup: bool,
) -> std::io::Result<Outcome> {
    let mut req = Request::new("rage-keygen", Vec::<String>::new())
        .capture()
        .discard_stderr();
    req.cleanup = cleanup;
    let generated = runner.run(req)?;
    if let Some(code) = generated.aborted() {
        return Ok(Outcome::failed(code));
    }
    let tmp = slot.with_extension("tmp");
    let mut contents = Vec::from(format!("{THROWAWAY_MARKER}\n").as_bytes());
    contents.extend_from_slice(&generated.stdout);
    fsx::write_file(&tmp, &contents, 0o600)?;
    std::fs::rename(&tmp, slot)?;
    Ok(Outcome::ok(Vec::new()))
}

/// `clear_backup_identity_slot` — removes a real backup identity from the
/// slot, leaving a throwaway placeholder behind.
fn clear_backup_identity_slot(runner: &mut dyn Runner, slot: &Path) -> std::io::Result<Outcome> {
    if slot.is_file() {
        let contents = std::fs::read_to_string(slot).unwrap_or_default();
        if !contents.starts_with(THROWAWAY_MARKER) {
            std::fs::remove_file(slot)?;
            // The shell clears with AGE_MASTER_IDENTITY unset, so the slot
            // gets a throwaway placeholder, never the real backup key.
            return write_placeholder(runner, slot, true);
        }
    }
    Ok(Outcome::ok(Vec::new()))
}

/// `master_identity_hint` — the guidance printed when no master identity
/// could decrypt a file.
pub fn master_identity_hint(err: &mut dyn std::io::Write) {
    let _ = writeln!(
        err,
        "No master identity could decrypt the file. Plug in a master YubiKey"
    );
    let _ = writeln!(
        err,
        "(with pcscd running), or export AGE_MASTER_IDENTITY=/path/to/backup-key.txt"
    );
    let _ = writeln!(err, "holding the offline backup key from Bitwarden.");
    let _ = writeln!(err, "See docs/runbooks/recover-with-backup-key.md.");
}
