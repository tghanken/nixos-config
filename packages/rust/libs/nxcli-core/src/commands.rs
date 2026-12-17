//! Shared context and helpers every `nxcli` subcommand builds on.

use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use crate::fsx;
use crate::keys;
use crate::runner::{Request, Runner, SystemRunner};

/// Everything a subcommand needs: the injectable runner, the repository
/// location, output sinks and the secret-handling paths.
pub struct Ctx {
    pub runner: Box<dyn Runner>,
    /// Repository root; all `nix/...` paths resolve against it.
    pub root: PathBuf,
    pub out: Box<dyn Write>,
    pub err: Box<dyn Write>,
    /// Recipients file for `rage -R` (master age recipients).
    pub recipients_file: PathBuf,
    /// Directory with the master YubiKey plugin identity stubs.
    pub master_identity_dir: PathBuf,
    /// The agenix-rekey backup identity slot.
    pub backup_identity_slot: PathBuf,
    /// `$AGE_MASTER_IDENTITY`: the offline backup key, when set.
    pub age_master_identity: Option<PathBuf>,
    /// `agenix` binary (full path when the wrapper provides one).
    pub agenix_bin: String,
    /// Shell `command -v agenix`.
    pub agenix_on_path: bool,
    /// Shell `command -v age-plugin-yubikey`.
    pub yubikey_plugin_available: bool,
    /// `set -x` emulation, toggled by `reimage-host --debug`.
    pub trace: Arc<AtomicBool>,
}

impl Ctx {
    pub fn from_env() -> Self {
        let trace = Arc::new(AtomicBool::new(false));
        let root = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        let env_path = |name: &str, fallback: PathBuf| {
            std::env::var_os(name)
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or(fallback)
        };
        let recipients_file = env_path(
            "NXCLI_MASTER_RECIPIENTS",
            root.join("nix/users/tghanken.master-recipients"),
        );
        let master_identity_dir =
            env_path("NX_IDENTITIES", root.join("nix/users/master-identities"));
        Self {
            runner: Box::new(SystemRunner::new(trace.clone())),
            root,
            out: Box::new(std::io::stdout()),
            err: Box::new(std::io::stderr()),
            recipients_file,
            master_identity_dir,
            backup_identity_slot: env_path("NX_SLOT", PathBuf::new()),
            age_master_identity: std::env::var_os("AGE_MASTER_IDENTITY")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from),
            agenix_bin: std::env::var("NXCLI_AGENIX").unwrap_or_else(|_| "agenix".to_string()),
            agenix_on_path: keys::on_path("agenix"),
            yubikey_plugin_available: keys::on_path("age-plugin-yubikey"),
            trace,
        }
    }

    /// Prints a line to stdout, like the shell tools' `echo`.
    pub fn say(&mut self, line: &str) {
        let _ = writeln!(self.out, "{line}");
        let _ = self.out.flush();
    }

    /// Prints a line to stderr, like the shell tools' `echo ... >&2`.
    pub fn warn(&mut self, line: &str) {
        let _ = writeln!(self.err, "{line}");
        let _ = self.err.flush();
    }

    pub fn repo(&self, relative: &str) -> PathBuf {
        self.root.join(relative)
    }

    /// Names of the directories under `nix/hosts`, sorted.
    pub fn host_dirs(&self) -> std::io::Result<Vec<String>> {
        fsx::subdirectory_names(&self.repo("nix/hosts"))
    }

    /// Hosts whose `nix/hosts/<host>/default.nix` pulls in the workstation
    /// role (the shell tools' `grep -q "roles/workstation.nix"`).
    pub fn workstation_hosts(&self) -> std::io::Result<Vec<String>> {
        let mut hosts = Vec::new();
        for host in self.host_dirs()? {
            if self.has_workstation_role(&host) {
                hosts.push(host);
            }
        }
        Ok(hosts)
    }

    pub fn has_workstation_role(&self, host: &str) -> bool {
        std::fs::read_to_string(self.repo(&format!("nix/hosts/{host}/default.nix")))
            .is_ok_and(|text| text.contains("roles/workstation.nix"))
    }

    /// Runs one external command and reports the outcome, or the io error.
    pub fn run(&mut self, req: Request) -> std::io::Result<crate::runner::Outcome> {
        self.runner.run(req)
    }
}

/// Prints a refusal message, then the usage text to stderr or stdout, like
/// the shell apps' refusal paths did.
pub fn refuse_with_usage(
    ctx: &mut Ctx,
    usage: &str,
    message: &str,
    usage_on_stderr: bool,
    code: i32,
) -> i32 {
    ctx.warn(message);
    if usage_on_stderr {
        ctx.warn(usage.trim_end_matches('\n'));
    } else {
        ctx.say(usage.trim_end_matches('\n'));
    }
    code
}

/// `syncthing generate --home HOME >/dev/null 2>&1`.
pub fn syncthing_generate(
    ctx: &mut Ctx,
    home: &std::path::Path,
) -> std::io::Result<crate::runner::Outcome> {
    ctx.run(
        Request::new(
            "syncthing",
            ["generate", "--home", home.to_string_lossy().as_ref()],
        )
        .null_stdout()
        .discard_stderr(),
    )
}

/// `syncthing --home HOME device-id 2>/dev/null`.
pub fn syncthing_device_id(
    ctx: &mut Ctx,
    home: &std::path::Path,
) -> std::io::Result<crate::runner::Outcome> {
    ctx.run(
        Request::new(
            "syncthing",
            ["--home", home.to_string_lossy().as_ref(), "device-id"],
        )
        .capture()
        .discard_stderr(),
    )
}

/// Encrypts `plain` to `cipher` with the master recipients
/// (`rage -R RECIPIENTS -o CIPHER PLAIN`), as the shell apps do.
pub fn rage_encrypt(
    ctx: &mut Ctx,
    plain: &std::path::Path,
    cipher: &std::path::Path,
) -> std::io::Result<crate::runner::Outcome> {
    ctx.run(Request::new(
        "rage",
        [
            "-R",
            ctx.recipients_file.to_string_lossy().as_ref(),
            "-o",
            cipher.to_string_lossy().as_ref(),
            plain.to_string_lossy().as_ref(),
        ],
    ))
}
