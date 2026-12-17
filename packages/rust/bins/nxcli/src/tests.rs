//! Tests for the operational CLI: argument parsing, file outputs in temp
//! directories, the exact external command lines (through the injectable
//! [`MockRunner`]), and the refusal cases. Every test is traced to a
//! requirement in `.bloomery/specs/OPS/CLI/requirements/`.

use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use nxcli_core::cli::Parse;
use nxcli_core::commands::Ctx;
use nxcli_core::fsx::TempDir;
use nxcli_core::runner::{Outcome, Request, Runner, Stdout};

use crate::cli;
use crate::commands;
use nxcli_reimage::cli::reimage_host;

const FAKE_PUB: &str = "ed25519 AAAATESTDERIVEKEY==";

/// Shared capture buffer for the CLI's stdout/stderr.
#[derive(Clone, Default)]
struct Shared(Arc<Mutex<Vec<u8>>>);

impl Write for Shared {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Shared {
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.0.lock().unwrap()).into_owned()
    }
}

fn args(items: &[&str]) -> Vec<String> {
    items.iter().map(|item| item.to_string()).collect()
}

/// A repository-shaped temp root with one host directory.
struct Fixture {
    root: TempDir,
}

impl Fixture {
    fn new() -> Self {
        let root = TempDir::new("nxcli-test").expect("temp root");
        fs::write(root.join("backup-key.txt"), b"AGE-SECRET-KEY-BACKUP\n").unwrap();
        Self { root }
    }

    fn backup_key(&self) -> PathBuf {
        self.path().join("backup-key.txt")
    }

    fn path(&self) -> &Path {
        self.root.path()
    }

    fn add_host(&self, host: &str, workstation: bool) {
        let dir = self.path().join("nix/hosts").join(host);
        fs::create_dir_all(&dir).unwrap();
        let imports = if workstation {
            "imports = [\n  ../../roles/workstation.nix\n];\n"
        } else {
            "{}\n"
        };
        fs::write(dir.join("default.nix"), imports).unwrap();
    }

    fn write(&self, relative: &str, contents: &str) {
        let path = self.path().join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, contents).unwrap();
    }
}

fn ctx(fixture: &Fixture, runner: MockRunner) -> (Ctx, Shared, Shared) {
    let out = Shared::default();
    let err = Shared::default();
    let context = Ctx {
        runner: Box::new(runner),
        root: fixture.path().to_path_buf(),
        out: Box::new(out.clone()),
        err: Box::new(err.clone()),
        recipients_file: fixture.path().join("recipients.txt"),
        master_identity_dir: fixture.path().join("identities"),
        backup_identity_slot: fixture.path().join("backup.identity"),
        age_master_identity: Some(fixture.backup_key()),
        agenix_bin: "agenix".to_string(),
        agenix_on_path: false,
        yubikey_plugin_available: false,
        trace: Arc::new(std::sync::atomic::AtomicBool::new(false)),
    };
    (context, out, err)
}

/// Emulates the awk programs the tools pipe through: `{print $1, $2}`
/// (pubkey normalization) over stdin or a file argument, and
/// `{print $1; exit}` (getent's first column).
fn awk_response(req: &Request) -> Option<Outcome> {
    if req.prog != "awk" {
        return None;
    }
    let program = req.args.first().map(String::as_str)?;
    let text = match &req.stdin {
        Some(data) => String::from_utf8_lossy(data).into_owned(),
        None => fs::read_to_string(req.args.get(1)?).unwrap_or_default(),
    };
    let mut out = Vec::new();
    match program {
        "{print $1, $2}" => {
            for line in text.lines() {
                let mut fields = line.split_whitespace();
                if let (Some(first), Some(second)) = (fields.next(), fields.next()) {
                    out.extend_from_slice(format!("{first} {second}\n").as_bytes());
                }
            }
        }
        "{print $1; exit}" => {
            if let Some(first) = text
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().next())
            {
                out.extend_from_slice(format!("{first}\n").as_bytes());
            }
        }
        _ => return None,
    }
    Some(Outcome::ok(out))
}

/// Emulates `ssh-keygen -y -f KEY` and answers with the fixed fake public
/// key, so key-matching flows behave deterministically.
fn ssh_keygen_response(req: &Request) -> Option<Outcome> {
    (req.prog == "ssh-keygen" && req.args.first().map(String::as_str) == Some("-y"))
        .then(|| Outcome::ok(format!("{FAKE_PUB}\n").into_bytes()))
}

/// Emulates `rage -d -i IDENTITY -o OUT IN` by writing the fake plaintext.
fn rage_decrypt_response(req: &Request) -> Option<Outcome> {
    if req.prog != "rage" || req.args.first().map(String::as_str) != Some("-d") {
        return None;
    }
    assert!(!req.stderr_null);
    let output = req
        .args
        .windows(2)
        .find(|w| w[0] == "-o")
        .map(|w| w[1].clone());
    if let Some(output) = output {
        fs::write(&output, b"FAKE-PRIVATE-KEY\n").ok()?;
    }
    Some(Outcome::ok(Vec::new()))
}

/// Emulates `rage -R RECIPIENTS -o OUT IN` by writing the fake ciphertext.
fn rage_encrypt_response(req: &Request) -> Option<Outcome> {
    if req.prog != "rage" || req.args.first().map(String::as_str) != Some("-R") {
        return None;
    }
    assert!(!req.stderr_null);
    let output = req
        .args
        .windows(2)
        .find(|w| w[0] == "-o")
        .map(|w| w[1].clone());
    if let Some(output) = output {
        fs::write(&output, b"FAKE-CIPHERTEXT\n").ok()?;
    }
    Some(Outcome::ok(Vec::new()))
}

fn mode_of(path: &Path) -> u32 {
    fs::metadata(path).unwrap().permissions().mode() & 0o777
}

fn call_of(calls: &std::sync::Arc<Mutex<Vec<Recorded>>>, prog: &str) -> Option<Recorded> {
    calls
        .lock()
        .unwrap()
        .iter()
        .find(|call| call.prog == prog)
        .cloned()
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-001"))]
fn ingest_host_keys_parses_hosts_and_flags() {
    let Parse::Ok(parsed) =
        cli::ingest_host_keys(&args(&["arges", "--target", "root@10.0.0.2", "--force"]))
    else {
        panic!("expected ok")
    };
    assert_eq!(parsed.hosts, vec!["arges"]);
    assert_eq!(parsed.target.as_deref(), Some("root@10.0.0.2"));
    assert!(parsed.force);
    assert!(!parsed.dry_run);
    let Parse::Ok(multi) = cli::ingest_host_keys(&args(&["arges", "hades", "--dry-run"])) else {
        panic!("expected ok")
    };
    assert_eq!(multi.hosts, vec!["arges", "hades"]);
    assert!(multi.dry_run);
    assert_eq!(multi.target, None);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-001"))]
fn ingest_host_keys_help_and_unknown_options() {
    assert!(matches!(
        cli::ingest_host_keys(&args(&["--help"])),
        Parse::Help
    ));
    assert!(matches!(cli::ingest_host_keys(&args(&["-h"])), Parse::Help));
    let Parse::Refuse { code, .. } = cli::ingest_host_keys(&args(&["--bogus"])) else {
        panic!("expected refusal")
    };
    assert_eq!(code, 1);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-002"))]
fn ingest_syncthing_ids_parses_hosts_and_target() {
    let Parse::Ok(parsed) =
        cli::ingest_syncthing_ids(&args(&["hercules", "--target", "root@100.64.0.5"]))
    else {
        panic!("expected ok")
    };
    assert_eq!(parsed.hosts, vec!["hercules"]);
    assert_eq!(parsed.target.as_deref(), Some("root@100.64.0.5"));
    assert!(matches!(
        cli::ingest_syncthing_ids(&args(&["-h"])),
        Parse::Help
    ));
    assert!(matches!(
        cli::ingest_syncthing_ids(&args(&["--nope"])),
        Parse::Refuse { code: 1, .. }
    ));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-003"))]
fn pregenerate_parses_hosts_force_and_no_rekey() {
    let Parse::Ok(parsed) =
        cli::pregenerate_syncthing_keys(&args(&["pegasus", "-f", "--no-rekey"]))
    else {
        panic!("expected ok")
    };
    assert_eq!(parsed.hosts, vec!["pegasus"]);
    assert!(parsed.force);
    assert!(!parsed.do_rekey);
    assert!(matches!(
        cli::pregenerate_syncthing_keys(&args(&["--force"])),
        Parse::Ok(_)
    ));
    assert!(matches!(
        cli::pregenerate_syncthing_keys(&args(&["--nope"])),
        Parse::Refuse { code: 1, .. }
    ));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-004"))]
fn reimage_parses_host_target_options_and_extras() {
    let Parse::Ok(parsed) = reimage_host(&args(&[
        "arges",
        "root@10.0.0.2",
        "--phases",
        "disko",
        "--ssh-timeout",
        "30",
        "--new-key",
        "--",
        "--extra",
    ])) else {
        panic!("expected ok")
    };
    assert_eq!(parsed.host.as_deref(), Some("arges"));
    assert_eq!(parsed.target.as_deref(), Some("root@10.0.0.2"));
    assert_eq!(parsed.phases, "disko");
    assert_eq!(parsed.ssh_timeout, "30");
    assert!(parsed.new_key);
    assert_eq!(parsed.extra_args, vec!["--extra"]);

    let Parse::Ok(defaults) = reimage_host(&args(&["zeus"])) else {
        panic!("expected ok")
    };
    assert_eq!(defaults.phases, "kexec,disko,install,reboot");
    assert_eq!(defaults.ssh_timeout, "10");
    let Parse::Ok(no_kexec) = reimage_host(&args(&["zeus", "--no-kexec"])) else {
        panic!("expected ok")
    };
    assert_eq!(no_kexec.phases, "disko,install,reboot");
    // Third positional lands in the extra args.
    let Parse::Ok(extra_positional) = reimage_host(&args(&["zeus", "t", "spare"])) else {
        panic!("expected ok")
    };
    assert_eq!(extra_positional.extra_args, vec!["spare"]);
    assert!(matches!(reimage_host(&args(&["--help"])), Parse::Help));
    assert!(matches!(
        reimage_host(&args(&["--bogus"])),
        Parse::Refuse { code: 1, .. }
    ));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-005"))]
fn rekey_secrets_extract_check_only_and_edit() {
    let Parse::Ok(parsed) = cli::rekey_secrets(&args(&["--check-only", "--extra"])) else {
        panic!("expected ok")
    };
    assert!(parsed.check_only);
    assert_eq!(parsed.passthrough, vec!["--extra"]);
    let Parse::Ok(edit) =
        cli::rekey_secrets(&args(&["edit", "nix/core/secrets/secret_files/x.age"]))
    else {
        panic!("expected ok")
    };
    assert_eq!(
        edit.edit,
        Some(vec!["nix/core/secrets/secret_files/x.age".to_string()])
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-006"))]
fn update_disk_layouts_ignores_arguments() {
    // The shell app never looked at argv; neither does the port.
    let fixture = Fixture::new();
    let (mut context, out, _) = ctx(&fixture, MockRunner::new());
    let code = commands::disk_layouts::run(&mut context, args(&["--ignored"]));
    assert_eq!(code, 0);
    assert!(
        out.text()
            .contains("==> Successfully updated all host disk layout contracts.")
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-007"))]
fn missing_option_values_exit_like_bash_unbound() {
    // bash exits 1 with an unbound-variable message when `$2` is missing.
    let Parse::Refuse { code, message, .. } = cli::ingest_host_keys(&args(&["--target"])) else {
        panic!("expected refusal")
    };
    assert_eq!(code, 1);
    assert!(message.contains("unbound variable"));
    let Parse::Refuse { code, message, .. } = cli::ingest_syncthing_ids(&args(&["--target"]))
    else {
        panic!("expected refusal")
    };
    assert_eq!(code, 1);
    assert!(message.contains("unbound variable"));
    let Parse::Refuse { code, message, .. } = reimage_host(&args(&["arges", "--phases"])) else {
        panic!("expected refusal")
    };
    assert_eq!(code, 1);
    assert!(message.contains("unbound variable"));
    let Parse::Refuse { code, message, .. } = reimage_host(&args(&["arges", "--ssh-timeout"]))
    else {
        panic!("expected refusal")
    };
    assert_eq!(code, 1);
    assert!(message.contains("unbound variable"));
}

// ---------------------------------------------------------------------------
// ingest-host-keys
// ---------------------------------------------------------------------------

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-HOSTKEYS-001"))]
fn ingest_host_keys_writes_key_pairs_with_exact_commands() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.pub", "ed25519 OLDDIFFERENTKEY==\n");
    let mut runner = MockRunner::new();
    runner.on(ssh_keygen_response);
    runner.on(awk_response);
    runner.on(rage_encrypt_response);
    runner.on(|req| {
        (req.prog == "ssh").then(|| {
            if let Stdout::File(path, _) = &req.stdout {
                fs::write(path, b"FAKE-PRIVATE-KEY\n").ok();
            }
            Outcome::ok(Vec::new())
        })
    });
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = commands::host_keys::run(&mut context, args(&["arges", "--force"]));
    assert_eq!(code, 0);

    let ssh = call_of(&calls, "ssh").unwrap();
    assert_eq!(
        ssh.args,
        vec![
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-o",
            "StrictHostKeyChecking=accept-new",
            "root@arges",
            "cat /etc/ssh/ssh_host_ed25519_key",
        ]
    );
    let rage = call_of(&calls, "rage").unwrap();
    assert_eq!(rage.args[0], "-R");
    assert_eq!(
        rage.args[1],
        fixture.path().join("recipients.txt").to_string_lossy()
    );
    assert_eq!(rage.args[2], "-o");
    assert_eq!(
        rage.args[3],
        fixture
            .path()
            .join("nix/hosts/arges/key.age")
            .to_string_lossy()
    );
    assert!(rage.args[4].ends_with("arges_key"));

    // The derivation pipeline feeds ssh-keygen's stdout into awk verbatim.
    let recorded = calls.lock().unwrap().clone();
    assert!(recorded.iter().any(|call| {
        call.prog == "awk"
            && call.args == vec!["{print $1, $2}"]
            && call.stdin.as_deref() == Some(format!("{FAKE_PUB}\n").as_bytes())
    }));
    let key_pub = fixture.path().join("nix/hosts/arges/key.pub");
    assert_eq!(
        fs::read_to_string(&key_pub).unwrap(),
        format!("{FAKE_PUB}\n")
    );
    assert_eq!(mode_of(&key_pub), 0o644);
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/arges/key.age")).unwrap(),
        "FAKE-CIPHERTEXT\n"
    );
    assert_eq!(
        mode_of(&fixture.path().join("nix/hosts/arges/key.age")),
        0o644
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-HOSTKEYS-001"))]
fn ingest_host_keys_skips_existing_without_force() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "existing\n");
    fixture.write("nix/hosts/arges/key.pub", "existing\n");
    let mut runner = MockRunner::new();
    runner.respond_prog("ssh", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, out, _) = ctx(&fixture, runner);
    let code = commands::host_keys::run(&mut context, args(&["arges"]));
    assert_eq!(code, 0);
    assert!(out.text().contains("[SKIP] arges:"));
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/arges/key.age")).unwrap(),
        "existing\n"
    );
    assert!(!call_of(&calls, "ssh").is_some());
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-HOSTKEYS-002"))]
fn ingest_host_keys_refuses_multi_host_target_and_mismatch() {
    // --target with more than one host is refused before any command runs.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.add_host("hades", false);
    let runner = MockRunner::new();
    let calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = commands::host_keys::run(
        &mut context,
        args(&["arges", "hades", "--target", "root@10.0.0.2"]),
    );
    assert_eq!(code, 1);
    assert!(
        err.text()
            .contains("ERROR: --target can only be used with a single host.")
    );
    assert!(calls.lock().unwrap().is_empty());

    // A remote key that differs from the committed one is refused without
    // --force, and nothing is written.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.pub", "ed25519 COMMITTEDKEY==\n");
    let mut runner = MockRunner::new();
    runner.on(ssh_keygen_response);
    runner.on(awk_response);
    runner.on(|req| {
        (req.prog == "ssh").then(|| {
            if let Stdout::File(path, _) = &req.stdout {
                fs::write(path, b"FAKE-PRIVATE-KEY\n").ok();
            }
            Outcome::ok(Vec::new())
        })
    });
    let _calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = commands::host_keys::run(&mut context, args(&["arges"]));
    assert_eq!(code, 0);
    assert!(err.text().contains("Remote key does not match committed"));
    assert!(!fixture.path().join("nix/hosts/arges/key.age").exists());
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/arges/key.pub")).unwrap(),
        "ed25519 COMMITTEDKEY==\n"
    );
}

// ---------------------------------------------------------------------------
// ingest-syncthing-ids
// ---------------------------------------------------------------------------

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SYNCTHING-001"))]
fn ingest_syncthing_ids_queries_and_saves() {
    let fixture = Fixture::new();
    fixture.add_host("hercules", true);
    fixture.add_host("pegasus", true);
    fs::create_dir_all(fixture.path().join("nix/hosts/hercules/syncthing")).unwrap();
    let mut runner = MockRunner::new();
    runner.on(|req| (req.prog == "ssh").then(|| Outcome::ok(b"HERCULESID123\n".to_vec())));
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = commands::syncthing_ids::run(&mut context, args(&[]));
    assert_eq!(code, 0);

    let ssh = call_of(&calls, "ssh").unwrap();
    assert_eq!(
        &ssh.args[..4],
        vec!["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
    );
    assert_eq!(ssh.args[4], "root@hercules");
    // The remote query script is passed verbatim as the last argument.
    assert!(ssh.args[5].contains("syncthing --home /home/tghanken/.config/syncthing --device-id"));
    assert!(ssh.args[5].starts_with('\n'));
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/hercules/syncthing/id")).unwrap(),
        "HERCULESID123\n"
    );
    // Without a syncthing/ directory the flat syncthing.id is used.
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/pegasus/syncthing.id")).unwrap(),
        "HERCULESID123\n"
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SYNCTHING-001"))]
fn ingest_syncthing_ids_warns_on_empty_result() {
    let fixture = Fixture::new();
    fixture.add_host("hercules", true);
    let mut runner = MockRunner::new();
    runner.respond_prog("ssh", Outcome::failed(255));
    let _calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = commands::syncthing_ids::run(&mut context, args(&["hercules"]));
    assert_eq!(code, 0);
    assert!(
        err.text()
            .contains("WARNING: Could not retrieve Syncthing device ID from hercules.")
    );
    assert!(
        !fixture
            .path()
            .join("nix/hosts/hercules/syncthing.id")
            .exists()
    );
}

// ---------------------------------------------------------------------------
// pregenerate-syncthing-keys
// ---------------------------------------------------------------------------

fn pregenerate_fixture() -> Fixture {
    let fixture = Fixture::new();
    fixture.add_host("hercules", true);
    fixture.add_host("arges", false);
    fixture
}

fn syncthing_mocks(runner: &mut MockRunner) {
    runner.on(|req| {
        (req.prog == "syncthing" && req.args.first().map(String::as_str) == Some("generate")).then(
            || {
                // Materialize the generated identity inside the temp home.
                if let Some(home) = req
                    .args
                    .windows(2)
                    .find(|w| w[0] == "--home")
                    .map(|w| w[1].clone())
                {
                    fs::write(format!("{home}/cert.pem"), b"FAKE-CERT\n").ok();
                    fs::write(format!("{home}/key.pem"), b"FAKE-KEY\n").ok();
                }
                Outcome::ok(Vec::new())
            },
        )
    });
    runner.on(|req| {
        (req.prog == "syncthing" && req.args.last().map(String::as_str) == Some("device-id"))
            .then(|| Outcome::ok(b"DEVICEXYZ789\r\n".to_vec()))
    });
    runner.on(rage_encrypt_response);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-PREGEN-001"))]
fn pregenerate_generates_for_workstations_with_exact_commands() {
    let fixture = pregenerate_fixture();
    let mut runner = MockRunner::new();
    syncthing_mocks(&mut runner);
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = commands::pregenerate::run(&mut context, args(&[]));
    assert_eq!(code, 0);

    let generate = call_of(&calls, "syncthing").unwrap();
    assert_eq!(
        &generate.args[..2],
        &["generate".to_string(), "--home".to_string()]
    );
    let recorded = calls.lock().unwrap().clone();
    let device_id = recorded
        .iter()
        .find(|call| {
            call.prog == "syncthing" && call.args.last().map(String::as_str) == Some("device-id")
        })
        .unwrap();
    assert_eq!(device_id.args[0], "--home");
    assert_eq!(device_id.args.last().unwrap(), "device-id");
    // Only the workstation host is processed by default.
    assert!(call_of(&calls, "rage").is_some());

    let st_dir = fixture.path().join("nix/hosts/hercules/syncthing");
    assert_eq!(
        fs::read_to_string(st_dir.join("id")).unwrap(),
        "DEVICEXYZ789\n"
    );
    assert_eq!(
        fs::read_to_string(st_dir.join("cert.pem")).unwrap(),
        "FAKE-CERT\n"
    );
    assert_eq!(mode_of(&st_dir.join("id")), 0o644);
    assert_eq!(mode_of(&st_dir.join("cert.pem")), 0o644);
    assert_eq!(
        fs::read_to_string(st_dir.join("key.age")).unwrap(),
        "FAKE-CIPHERTEXT\n"
    );
    assert_eq!(mode_of(&st_dir.join("key.age")), 0o644);
    assert!(!fixture.path().join("nix/hosts/arges/syncthing").exists());
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-PREGEN-001"))]
fn pregenerate_skips_existing_and_refuses_missing_host_dir() {
    let fixture = pregenerate_fixture();
    let st_dir = fixture.path().join("nix/hosts/hercules/syncthing");
    fs::create_dir_all(&st_dir).unwrap();
    fs::write(st_dir.join("id"), "EXISTINGID\n").unwrap();
    fs::write(st_dir.join("cert.pem"), "cert\n").unwrap();
    fs::write(st_dir.join("key.age"), "age\n").unwrap();
    let mut runner = MockRunner::new();
    syncthing_mocks(&mut runner);
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = commands::pregenerate::run(&mut context, args(&[]));
    assert_eq!(code, 0);
    assert!(
        out.text()
            .contains("Keys already exist (Device ID: EXISTINGID). Skipping")
    );
    assert!(!call_of(&calls, "syncthing").is_some());

    let (mut context, _out, err) = ctx(&fixture, MockRunner::new());
    let code = commands::pregenerate::run(&mut context, args(&["ghost"]));
    assert_eq!(code, 1);
    assert!(err.text().contains("ERROR: Directory"));
    assert!(err.text().contains("does not exist!"));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-PREGEN-002"))]
fn pregenerate_rekeys_only_when_generated() {
    let fixture = pregenerate_fixture();
    let mut runner = MockRunner::new();
    syncthing_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    context.agenix_on_path = true;
    let code = commands::pregenerate::run(&mut context, args(&[]));
    assert_eq!(code, 0);
    assert!(out.text().contains("==> Running agenix rekey..."));
    let rekey = call_of(&calls, "agenix").unwrap();
    assert_eq!(rekey.args, vec!["rekey"]);

    // --no-rekey skips it, and a failing rekey only warns.
    let fixture = pregenerate_fixture();
    let mut runner = MockRunner::new();
    syncthing_mocks(&mut runner);
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    context.agenix_on_path = true;
    let code = commands::pregenerate::run(&mut context, args(&["--no-rekey"]));
    assert_eq!(code, 0);
    assert!(call_of(&calls, "agenix").is_none());

    let fixture = pregenerate_fixture();
    let mut runner = MockRunner::new();
    syncthing_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::failed(3));
    let _calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    context.agenix_on_path = true;
    let code = commands::pregenerate::run(&mut context, args(&[]));
    assert_eq!(code, 0);
    assert!(
        err.text()
            .contains("WARNING: agenix rekey failed. Run 'just rs' manually.")
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-PREGEN-002"))]
fn pregenerate_without_workstations_exits_zero() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    let (mut context, out, _err) = ctx(&fixture, MockRunner::new());
    let code = commands::pregenerate::run(&mut context, args(&[]));
    assert_eq!(code, 0);
    assert!(out.text().contains("No workstation hosts found."));
}

// ---------------------------------------------------------------------------
// reimage-host
// ---------------------------------------------------------------------------

fn reimage_common_mocks(runner: &mut MockRunner) {
    runner.on(awk_response);
    runner.on(ssh_keygen_response);
    runner.on(rage_decrypt_response);
    runner.on(rage_encrypt_response);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-001"))]
fn reimage_resolves_existing_identity_and_stages_keys() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "root@10.0.0.2", "--dry-run"]));
    assert_eq!(code, 0);

    // The backup identity was never decrypted with a stub: the backup key
    // path is only used when AGE_MASTER_IDENTITY is set.
    let decrypt = call_of(&calls, "rage").unwrap();
    assert_eq!(&decrypt.args[..2], &["-d".to_string(), "-i".to_string()]);
    assert!(
        out.text()
            .contains("==> Verified: Private key matches committed")
    );
    // Dry run prints the nixos-anywhere command without executing it.
    assert!(call_of(&calls, "nixos-anywhere").is_none());
    assert!(
        out.text()
            .contains("==> [DRY RUN] Command that would be executed:")
    );
    assert!(out.text().contains("root@10.0.0.2"));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-001"))]
fn reimage_refuses_key_mismatch_and_missing_key_age_unreachable() {
    // Decrypted key does not match key.pub.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", "ed25519 COMMITTEDKEY==\n");
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    let _calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "--dry-run"]));
    assert_eq!(code, 1);
    assert!(
        err.text()
            .contains("FATAL ERROR: Decrypted key does not match public key")
    );

    // key.pub present, key.age missing, host unreachable.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    runner.respond_prog("timeout", Outcome::failed(255));
    let _calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "--dry-run"]));
    assert_eq!(code, 1);
    assert!(err.text().contains("could not reach root@arges over SSH"));
    assert!(err.text().contains("Pass --new-key"));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-001"))]
fn reimage_new_identity_writes_repo_keys_and_pregenerates_workstation() {
    let fixture = Fixture::new();
    fixture.add_host("hercules", true);
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    runner.on(|req| {
        (req.prog == "ssh-keygen" && req.args.first().map(String::as_str) == Some("-t")).then(
            || {
                // ssh-keygen -t writes the keypair to the given -f path.
                if let Some(base) = req
                    .args
                    .windows(2)
                    .find(|w| w[0] == "-f")
                    .map(|w| w[1].clone())
                {
                    fs::write(format!("{base}.pub"), format!("{FAKE_PUB}\n").as_bytes()).ok();
                    fs::write(&base, b"FAKE-PRIVATE-KEY\n").ok();
                }
                Outcome::ok(Vec::new())
            },
        )
    });
    syncthing_mocks(&mut runner);
    let _calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["hercules", "--dry-run"]));
    assert_eq!(code, 0);
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/hercules/key.pub")).unwrap(),
        format!("{FAKE_PUB}\n")
    );
    assert_eq!(
        fs::read_to_string(fixture.path().join("nix/hosts/hercules/key.age")).unwrap(),
        "FAKE-CIPHERTEXT\n"
    );
    assert!(
        fixture
            .path()
            .join("nix/hosts/hercules/syncthing/id")
            .is_file()
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-002"))]
fn reimage_refuses_tailscale_targets() {
    // A 100.64.0.0/10 resolution is refused before anything else runs.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    let mut runner = MockRunner::new();
    runner.on(awk_response);
    runner.on(|req| {
        (req.prog == "getent").then(|| Outcome::ok(b"100.64.0.5  STREAM TCPhave\n".to_vec()))
    });
    let calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "root@100.64.0.5"]));
    assert_eq!(code, 1);
    assert!(
        err.text()
            .contains("resolves to Tailscale address (100.64.0.5)")
    );
    assert!(
        err.text()
            .contains("Re-imaging cannot be performed over Tailscale:")
    );
    assert!(!call_of(&calls, "nixos-anywhere").is_some());

    // A *.ts.net hostname is refused even when resolution fails.
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    let (mut context, _out, err) = ctx(&fixture, MockRunner::new());
    let code = nxcli_reimage::run(&mut context, args(&["arges", "root@arges.ts.net"]));
    assert_eq!(code, 1);
    assert!(err.text().contains("resolves to Tailscale address ()"));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-002"))]
fn reimage_refuses_unknown_host_directory() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    let (mut context, _out, err) = ctx(&fixture, MockRunner::new());
    let code = nxcli_reimage::run(&mut context, args(&["ghost", "--dry-run"]));
    assert_eq!(code, 1);
    assert!(err.text().contains("ERROR: Host directory"));
    assert!(err.text().contains("not found!"));
    assert!(err.text().contains("Valid hosts in repo:"));
    assert!(err.text().contains("arges"));
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-003"))]
fn reimage_phases_backup_hosts_with_exact_command_lines() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    fixture.write(
        "nix/core/secrets/secret_files/restic_password.age",
        "encrypted\n",
    );
    fixture.write(
        "nix/core/secrets/secret_files/restic_r2_env.age",
        "encrypted",
    );
    let mut runner = MockRunner::new();
    runner.on(|req| {
        if req.prog == "nix" {
            assert!(!req.stderr_null);
        }
        None
    });
    runner.on(|req| {
        if req.prog != "bash" {
            return None;
        }
        assert_eq!(
            req.args[..3],
            ["-euc", r#"set -a; source "$1" >/dev/null; env -0"#, "_"]
        );
        assert!(req.args[3].ends_with("/restic_r2_env"));
        fs::write(
            &req.args[3],
            r#"prefix='a b'
export TOKEN="$prefix=c
d"
RESTIC_PASSWORD=wrong
echo ignored
"#,
        )
        .unwrap();
        let mut real = nxcli_core::runner::SystemRunner::new(Arc::default());
        Some(
            real.run(Request::new("bash", req.args.clone()).capture())
                .unwrap(),
        )
    });
    reimage_common_mocks(&mut runner);
    runner.on(|req| {
        (req.prog == "nix"
            && req
                .args
                .iter()
                .any(|arg| arg.contains("features.backup.enable")))
        .then(|| Outcome::ok(b"true\n".to_vec()))
    });
    runner.on(|req| {
        (req.prog == "nix"
            && req
                .args
                .iter()
                .any(|arg| arg.contains("features.backup.repository")))
        .then(|| Outcome::ok(b"repo:backup\n".to_vec()))
    });
    runner.on(|req| {
        (req.prog == "restic" && req.args.iter().any(|arg| arg == "snapshots"))
            .then(|| Outcome::ok(b"[{\"id\": \"abc\"}]\n".to_vec()))
    });
    runner.on(|req| {
        (req.prog == "jq" && req.args.first().map(String::as_str) == Some("-e"))
            .then(|| Outcome::ok(Vec::new()))
    });
    runner.on(|req| (req.prog == "nixos-anywhere").then(|| Outcome::ok(Vec::new())));
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(
        &mut context,
        args(&["arges", "root@10.0.0.2", "--ssh-timeout", "20"]),
    );
    assert_eq!(code, 0);

    // Disko phase first, install phase second, both with the ssh options.
    let recorded = calls.lock().unwrap().clone();
    let anywhere_calls: Vec<_> = recorded
        .iter()
        .filter(|call| call.prog == "nixos-anywhere")
        .collect();
    assert_eq!(anywhere_calls.len(), 2);
    let disko = &anywhere_calls[0].args;
    assert_eq!(disko[0], "--flake");
    assert_eq!(disko[1], ".#arges");
    assert_eq!(disko[2], "--phases");
    assert_eq!(disko[3], "kexec,disko");
    assert_eq!(
        &disko[4..10],
        &[
            "--ssh-option",
            "ConnectTimeout=20",
            "--ssh-option",
            "ServerAliveInterval=10",
            "--ssh-option",
            "ServerAliveCountMax=3"
        ]
    );
    assert_eq!(disko.last().unwrap(), "root@10.0.0.2");
    let install = &anywhere_calls[1].args;
    assert_eq!(install[0], "--extra-files");
    assert_eq!(install[2], "--flake");
    assert_eq!(install[3], ".#arges");
    assert_eq!(install[4], "--phases");
    assert_eq!(install[5], "install,reboot");
    assert!(out.text().contains("==> Host state restore complete."));

    // Restic ran with the decrypted password in its environment.
    let recorded = calls.lock().unwrap().clone();
    let restic = recorded.iter().find(|call| call.prog == "restic").unwrap();
    assert!(
        matches!(restic.env.last(),Some((k,v)) if k == "RESTIC_PASSWORD" && v == "FAKE-PRIVATE-KEY")
    );
    assert!(
        restic
            .env
            .iter()
            .any(|(k, v)| k == "TOKEN" && v == "a b=c\nd")
    );
    assert!(
        restic
            .args
            .windows(2)
            .any(|w| w[0] == "snapshots" && w[1] == "--host")
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-003"))]
fn reimage_dry_run_prints_steps_without_executing() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    fixture.write(
        "nix/core/secrets/secret_files/restic_password.age",
        "encrypted\n",
    );
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    runner.on(|req| {
        (req.prog == "nix"
            && req
                .args
                .iter()
                .any(|arg| arg.contains("features.backup.enable")))
        .then(|| Outcome::ok(b"true\n".to_vec()))
    });
    runner.on(|req| {
        (req.prog == "nix"
            && req
                .args
                .iter()
                .any(|arg| arg.contains("features.backup.repository")))
        .then(|| Outcome::ok(b"repo:backup\n".to_vec()))
    });
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "root@10.0.0.2", "--dry-run"]));
    assert_eq!(code, 0);
    assert!(call_of(&calls, "nixos-anywhere").is_none());
    assert!(call_of(&calls, "restic").is_none());
    assert!(out.text().contains(
        "==> [DRY RUN] Step 1 (Disko): nixos-anywhere --flake .#arges --phases kexec,disko"
    ));
    assert!(out.text().contains("==> [DRY RUN] Step 2 (Restore):"));
    assert!(
        out.text()
            .contains("==> [DRY RUN] Step 3 (Install & Reboot):")
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-004"))]
fn reimage_single_shot_uses_exact_nixos_anywhere_line() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    runner.respond_prog("nixos-anywhere", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(
        &mut context,
        args(&["arges", "root@10.0.0.2", "--debug", "--", "--extra-flag"]),
    );
    assert_eq!(code, 0);
    let anywhere = call_of(&calls, "nixos-anywhere").unwrap();
    // --extra-files <staging> --flake .#arges --phases <phases> <ssh options>
    // --debug <extras> <target>, in the shell app's order.
    assert_eq!(anywhere.args[0], "--extra-files");
    assert_eq!(anywhere.args[2], "--flake");
    assert_eq!(anywhere.args[3], ".#arges");
    assert_eq!(anywhere.args[4], "--phases");
    assert_eq!(anywhere.args[5], "kexec,disko,install,reboot");
    assert_eq!(
        &anywhere.args[6..12],
        &[
            "--ssh-option",
            "ConnectTimeout=10",
            "--ssh-option",
            "ServerAliveInterval=10",
            "--ssh-option",
            "ServerAliveCountMax=3",
        ][..]
    );
    assert_eq!(anywhere.args[12], "--debug");
    assert_eq!(anywhere.args[13], "--extra-flag");
    assert_eq!(anywhere.args[14], "root@10.0.0.2");
    assert!(out.text().contains("==> Executing nixos-anywhere..."));
    assert!(out.text().contains("==> Host arges re-imaging complete!"));
}

// ---------------------------------------------------------------------------
// rekey-secrets
// ---------------------------------------------------------------------------

fn rekey_fixture() -> Fixture {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.add_host("hades", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    fixture.write("nix/hosts/hades/key.age", "encrypted\n");
    fixture.write("nix/hosts/hades/key.pub", format!("{FAKE_PUB}\n").as_str());
    fixture
}

fn rekey_mocks(runner: &mut MockRunner) {
    runner.on(rage_decrypt_response);
    runner.on(rage_encrypt_response);
    runner.on(ssh_keygen_response);
    runner.on(awk_response);
    runner.on(|req| {
        // `install -m 600 SRC DST`
        if req.prog != "install" || req.args.first().map(String::as_str) != Some("-m") {
            return None;
        }
        let Some((src, dst)) = req
            .args
            .get(2..4)
            .map(|pair| (pair[0].clone(), pair[1].clone()))
        else {
            return Some(Outcome::failed(1));
        };
        fs::copy(&src, &dst).ok()?;
        let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o600));
        Some(Outcome::ok(Vec::new()))
    });
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REKEY-001"))]
fn rekey_verifies_pairs_then_runs_agenix_rekey() {
    let fixture = rekey_fixture();
    let mut runner = MockRunner::new();
    rekey_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = commands::rekey::run(&mut context, args(&[]));
    assert_eq!(code, 0);
    assert!(out.text().contains("[OK] arges: key.age matches key.pub"));
    assert!(out.text().contains("[OK] hades: key.age matches key.pub"));
    assert!(
        out.text()
            .contains("==> All 2 host key pairs verified successfully.")
    );
    let rekey = call_of(&calls, "agenix").unwrap();
    assert_eq!(rekey.args, vec!["rekey"]);
    // The backup identity slot got a throwaway placeholder and was left clean.
    let slot = fs::read_to_string(fixture.path().join("backup.identity")).unwrap();
    assert!(slot.starts_with("# throwaway placeholder"));
    assert_eq!(mode_of(&fixture.path().join("backup.identity")), 0o600);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REKEY-001"))]
fn rekey_aborts_when_a_host_pair_fails() {
    // hades is missing key.age entirely.
    let fixture = rekey_fixture();
    fs::remove_file(fixture.path().join("nix/hosts/hades/key.age")).unwrap();
    let mut runner = MockRunner::new();
    rekey_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, _out, err) = ctx(&fixture, runner);
    let code = commands::rekey::run(&mut context, args(&[]));
    assert_eq!(code, 1);
    assert!(
        err.text()
            .contains("[ERROR] hades: Missing encrypted private key")
    );
    assert!(err.text().contains("FATAL: Host key verification failed!"));
    assert!(!call_of(&calls, "agenix").is_some());
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REKEY-002"))]
fn rekey_check_only_and_passthrough() {
    let fixture = rekey_fixture();
    let mut runner = MockRunner::new();
    rekey_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = commands::rekey::run(&mut context, args(&["--check-only"]));
    assert_eq!(code, 0);
    assert!(
        out.text()
            .contains("==> Verification check passed (--check-only).")
    );
    assert!(!call_of(&calls, "agenix").is_some());

    // Passthrough arguments reach agenix rekey verbatim.
    let fixture = rekey_fixture();
    let mut runner = MockRunner::new();
    rekey_mocks(&mut runner);
    runner.respond_prog("agenix", Outcome::ok(Vec::new()));
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = commands::rekey::run(&mut context, args(&["--force"]));
    assert_eq!(code, 0);
    let rekey = call_of(&calls, "agenix").unwrap();
    assert_eq!(rekey.args, vec!["rekey", "--force"]);
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REKEY-002"))]
fn rekey_edit_delegates_to_agenix_and_propagates_exit_code() {
    let fixture = Fixture::new();
    let mut runner = MockRunner::new();
    runner.on(|req| {
        (req.prog == "agenix" && req.args.first().map(String::as_str) == Some("edit"))
            .then(|| Outcome::failed(42))
    });
    let calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    let code = commands::rekey::run(
        &mut context,
        args(&["edit", "nix/core/secrets/secret_files/x.age"]),
    );
    assert_eq!(code, 42);
    let edit = call_of(&calls, "agenix").unwrap();
    assert_eq!(
        edit.args,
        vec!["edit", "nix/core/secrets/secret_files/x.age"]
    );
}

// ---------------------------------------------------------------------------
// update-disk-layouts
// ---------------------------------------------------------------------------

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-DISKLAYOUTS-001"))]
fn update_disk_layouts_writes_contracts_with_exact_nix_line() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.add_host("hades", false);
    fixture.write("nix/hosts/arges/default.nix", "{}\n");
    let mut runner = MockRunner::new();
    runner.on(|req| {
        (req.prog == "nix" && req.args.iter().any(|arg| arg.contains("disko.devices"))).then(|| {
            if let Stdout::File(path, _) = &req.stdout {
                fs::write(path, b"{\"devices\": []}\n").ok();
            }
            Outcome::ok(Vec::new())
        })
    });
    let calls = runner.call_sink();
    let (mut context, out, _err) = ctx(&fixture, runner);
    let code = commands::disk_layouts::run(&mut context, args(&[]));
    assert_eq!(code, 0);

    let recorded = calls.lock().unwrap().clone();
    let evaluated = recorded.iter().find(|call| call.prog == "nix").unwrap();
    assert_eq!(&evaluated.args[..3], vec!["eval", "--impure", "--json"]);
    assert!(evaluated.args[3].starts_with(".#nixosConfigurations."));
    assert!(evaluated.args[3].contains(".config.disko.devices"));
    assert_eq!(evaluated.args[4], "--apply");
    assert!(evaluated.args[5].contains("diskoLib.sanitizeDiskoDevices"));
    assert_eq!(evaluated.args.len(), 6);
    let layout = fixture.path().join("nix/hosts/arges/disk-layout.json");
    assert_eq!(fs::read_to_string(&layout).unwrap(), "{\"devices\": []}\n");
    assert!(
        out.text()
            .contains("--> Generating nix/hosts/arges/disk-layout.json...")
    );
}

// ---------------------------------------------------------------------------
// Secret handling
// ---------------------------------------------------------------------------

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-001"))]
fn temp_dirs_are_private_and_removed_with_contents() {
    let temp = TempDir::new("nixos-ingest").unwrap();
    assert_eq!(mode_of(temp.path()), 0o700);
    let secret = temp.join("id_ed25519");
    fs::write(&secret, b"FAKE-PRIVATE-KEY\n").unwrap();
    let path = temp.path().to_path_buf();
    drop(temp);
    assert!(!path.exists());
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-001"))]
fn outputs_never_contain_key_material() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted\n");
    fixture.write("nix/hosts/arges/key.pub", format!("{FAKE_PUB}\n").as_str());
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    let calls = runner.call_sink();
    let (mut context, out, err) = ctx(&fixture, runner);
    let code = nxcli_reimage::run(&mut context, args(&["arges", "--dry-run"]));
    assert_eq!(code, 0);
    for text in [out.text(), err.text()] {
        assert!(!text.contains("FAKE-PRIVATE-KEY"));
        // Only the public key may appear, never the encrypted blob contents.
        assert!(!text.contains("FAKE-CIPHERTEXT"));
    }
    // The decrypted key lived only inside the (removed) temp dir.
    assert!(
        calls
            .lock()
            .unwrap()
            .iter()
            .any(|call| call.prog == "rage" && call.args.first().map(String::as_str) == Some("-d"))
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-001"))]
fn backup_identity_slot_gets_throwaway_placeholder() {
    let fixture = Fixture::new();
    let mut runner = MockRunner::new();
    runner.respond_prog(
        "rage-keygen",
        Outcome::ok(b"AGE-SECRET-KEY-THROWAWAY\n".to_vec()),
    );
    let _calls = runner.call_sink();
    let (mut context, _out, _err) = ctx(&fixture, runner);
    // Without AGE_MASTER_IDENTITY the slot gets a throwaway placeholder.
    context.age_master_identity = None;
    let code = commands::rekey::run(&mut context, args(&["--check-only"]));
    assert_eq!(code, 0);
    let slot = fixture.path().join("backup.identity");
    assert!(slot.is_file());
    let contents = fs::read_to_string(&slot).unwrap();
    assert!(contents.starts_with("# throwaway placeholder"));
    assert!(contents.contains("AGE-SECRET-KEY-THROWAWAY"));
    assert_eq!(mode_of(&slot), 0o600);
}

/// One recorded invocation.
#[derive(Clone)]
pub struct Recorded {
    pub prog: String,
    pub args: Vec<String>,
    pub env: Vec<(std::ffi::OsString, std::ffi::OsString)>,
    pub stdin: Option<Vec<u8>>,
}

/// A scripted runner used by the tests: every invocation is recorded and
/// responses are served by the first handler that returns `Some`.
type Handler = Box<dyn Fn(&Request) -> Option<Outcome>>;

/// A scripted runner used by the tests (see [`crate::tests`]).
pub struct MockRunner {
    calls: Arc<Mutex<Vec<Recorded>>>,
    handlers: Vec<Handler>,
    default: Outcome,
}

impl MockRunner {
    pub fn new() -> Self {
        Self {
            calls: Arc::new(Mutex::new(Vec::new())),
            handlers: Vec::new(),
            default: Outcome::ok(Vec::new()),
        }
    }

    /// A handle to the recorded calls, usable after the runner moved into a
    /// [`nxcli_core::commands::Ctx`].
    pub fn call_sink(&self) -> Arc<Mutex<Vec<Recorded>>> {
        self.calls.clone()
    }

    /// Registers a handler consulted on every invocation, in registration
    /// order; the first `Some` response wins.
    pub fn on(&mut self, handler: impl Fn(&Request) -> Option<Outcome> + 'static) {
        self.handlers.push(Box::new(handler));
    }

    /// Convenience: answer every invocation of `prog` with `outcome`.
    pub fn respond_prog(&mut self, prog: &str, outcome: Outcome) {
        let prog = prog.to_string();
        self.on(move |req| (req.prog == prog).then_some(outcome.clone()));
    }
}

impl Runner for MockRunner {
    fn run(&mut self, req: Request) -> io::Result<Outcome> {
        self.calls.lock().unwrap().push(Recorded {
            prog: req.prog.clone(),
            args: req.args.clone(),
            env: req.env.clone(),
            stdin: req.stdin.clone(),
        });
        for handler in &self.handlers {
            if let Some(outcome) = handler(&req) {
                return Ok(outcome);
            }
        }
        Ok(self.default.clone())
    }
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-008"))]
fn hosts_are_single_path_components() {
    for host in [
        "",
        ".",
        "..",
        "/",
        "a/b",
        "../outside",
        "-oProxyCommand=bad",
    ] {
        let input = args(&[host]);
        assert!(matches!(
            cli::ingest_host_keys(&input),
            Parse::Refuse { .. }
        ));
        assert!(matches!(
            cli::ingest_syncthing_ids(&input),
            Parse::Refuse { .. }
        ));
        assert!(matches!(
            cli::pregenerate_syncthing_keys(&input),
            Parse::Refuse { .. }
        ));
        assert!(matches!(reimage_host(&input), Parse::Refuse { .. }));
    }
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-001"))]
fn output_refuses_symlinks() {
    let fixture = Fixture::new();
    let link = fixture.path().join("link");
    std::os::unix::fs::symlink(fixture.backup_key(), &link).unwrap();
    assert!(nxcli_core::fsx::write_file(&link, b"replacement", 0o600).is_err());
    assert_eq!(
        fs::read(fixture.backup_key()).unwrap(),
        b"AGE-SECRET-KEY-BACKUP\n"
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-009"))]
fn runner_preserves_status() {
    let mut runner = nxcli_core::runner::SystemRunner::new(Arc::default());
    for (program, script, status) in [
        ("bash", "exit 42", 42),
        ("bash", "kill -TERM $$", 143),
        ("./nxcli-nonexistent", "", 127),
        (".", "", 126),
    ] {
        assert_eq!(
            runner
                .run(Request::new(program, ["-c", script]).discard_stderr())
                .unwrap()
                .code,
            status
        );
    }
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-002"))]
fn interruption_cleans_slot_and_tempdir() {
    use nxcli_core::fsx::write_file;
    use std::process::Command;

    // Isolate the process-wide signal handlers from parallel tests.
    if std::env::var_os("NXCLI_TEST_SIGNAL").is_some() {
        assert_eq!(
            std::env::current_dir().unwrap().join("backup.identity"),
            PathBuf::from(std::env::var_os("NX_SLOT").unwrap())
        );
        std::process::exit(crate::run(args(&["rekey-secrets"])));
    }
    for (signal, status) in [("INT", 130), ("TERM", 143), ("HUP", 129)] {
        let root = TempDir::new("nxcli-signal").unwrap();
        let host = root.join("nix/hosts/example");
        fs::create_dir_all(&host).unwrap();
        fs::write(host.join("key.age"), "encrypted").unwrap();
        fs::write(host.join("key.pub"), "public").unwrap();
        fs::write(root.join("identity"), "backup").unwrap();
        for (name, script) in [
            (
                "rage",
                r#"test "$(cat "$NX_SLOT")" = backup || exit 1
echo plaintext > "$5"
echo "$5" > decrypted
kill -s "$NXCLI_TEST_SIGNAL" "$PPID"
sleep 0.05"#,
            ),
            ("rage-keygen", "echo placeholder"),
            ("ssh-keygen", "touch unexpected"),
        ] {
            write_file(
                &root.join(name),
                format!("#!/bin/sh\n{script}\n").as_bytes(),
                0o700,
            )
            .unwrap();
        }
        let slot = root.join("backup.identity");
        let result = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "tests::interruption_cleans_slot_and_tempdir"])
            .current_dir(root.path())
            .env(
                "PATH",
                format!(
                    "{}:{}",
                    root.path().display(),
                    std::env::var("PATH").unwrap()
                ),
            )
            .env("TMPDIR", root.path())
            .env("NXCLI_TEST_SIGNAL", signal)
            .env("NX_SLOT", &slot)
            .env("AGE_MASTER_IDENTITY", root.join("identity"))
            .output()
            .unwrap();
        assert_eq!(result.status.code(), Some(status));
        assert!(fs::read_to_string(slot).unwrap().starts_with("# throwaway"));
        let file = fs::read_to_string(root.join("decrypted")).unwrap();
        assert!(!std::path::Path::new(file.trim()).parent().unwrap().exists());
        assert!(!root.join("unexpected").exists());
    }
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-ARGS-008"))]
fn targets_cannot_supply_options() {
    let input = args(&["arges", "--target", "-oProxyCommand=bad"]);
    assert!(matches!(
        cli::ingest_host_keys(&input),
        Parse::Refuse { .. }
    ));
    assert!(matches!(
        cli::ingest_syncthing_ids(&input),
        Parse::Refuse { .. }
    ));
    let runner = MockRunner::new();
    let calls = runner.call_sink();
    let (mut context, _, _) = ctx(&Fixture::new(), runner);
    for target in ["-oProxyCommand=bad", "root@-bad"] {
        assert_eq!(
            nxcli_reimage::run(&mut context, args(&["arges", target])),
            1
        );
    }
    assert!(calls.lock().unwrap().is_empty());
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-SECRETS-001"))]
fn panicking_action_clears_backup_slot() {
    let fixture = Fixture::new();
    let mut runner = MockRunner::new();
    rekey_mocks(&mut runner);
    let (mut context, _, _) = ctx(&fixture, runner);
    let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        nxcli_core::keys::with_backup_slot(&mut context, |ctx| {
            assert!(
                fs::read(&ctx.backup_identity_slot).unwrap()
                    == fs::read(fixture.backup_key()).unwrap()
            );
            panic!("action failed");
        })
    }))
    .unwrap_err();
    assert_eq!(panic.downcast_ref::<&str>(), Some(&"action failed"));
    assert!(
        fs::read_to_string(context.backup_identity_slot)
            .unwrap()
            .starts_with(nxcli_core::keys::THROWAWAY_MARKER)
    );
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-003"))]
fn restic_decryption_failure_prevents_disko() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.age", "encrypted");
    fixture.write("nix/hosts/arges/key.pub", FAKE_PUB);
    for secret in ["restic_password.age", "restic_r2_env.age"] {
        fixture.write(
            &format!("nix/core/secrets/secret_files/{secret}"),
            "encrypted",
        );
        let mut runner = MockRunner::new();
        runner.respond_prog("nix", Outcome::ok(b"true\n".to_vec()));
        runner.on(move |req| {
            (req.prog == "rage" && req.args.last().is_some_and(|arg| arg.ends_with(secret)))
                .then(|| Outcome::failed(1))
        });
        reimage_common_mocks(&mut runner);
        let calls = runner.call_sink();
        let (mut context, _, err) = ctx(&fixture, runner);
        assert_eq!(nxcli_reimage::run(&mut context, args(&["arges"])), 1);
        assert!(err.text().contains("for backup restore"));
        assert!(call_of(&calls, "nixos-anywhere").is_none());
    }
}

#[test]
#[cfg_attr(any(), bloomery("OPS-CLI-REIMAGE-004"))]
fn extra_files_exclude_working_keys() {
    let fixture = Fixture::new();
    fixture.add_host("arges", false);
    fixture.write("nix/hosts/arges/key.pub", FAKE_PUB);
    let mut runner = MockRunner::new();
    reimage_common_mocks(&mut runner);
    runner.on(|req| {
        if req.prog == "timeout"
            && let Stdout::File(path, _) = &req.stdout
        {
            fs::write(path, b"fake key").unwrap();
        }
        if req.prog == "nixos-anywhere" {
            assert_eq!(req.args[0], "--extra-files");
            let root = Path::new(&req.args[1]);
            assert_eq!(mode_of(root), 0o700);
            for file in ["id_ed25519", "id_ed25519.pub", "fetched_host_key"] {
                assert!(!root.join(file).exists());
            }
            for base in ["etc/ssh", "persist/host/etc/ssh"] {
                let key = root.join(base).join("ssh_host_ed25519_key");
                assert_eq!(mode_of(&key), 0o600);
                assert_eq!(fs::read(&key).unwrap(), b"fake key");
                assert_eq!(mode_of(&key.with_extension("pub")), 0o644);
            }
        }
        None
    });
    let calls = runner.call_sink();
    let (mut context, _, _) = ctx(&fixture, runner);
    assert_eq!(nxcli_reimage::run(&mut context, args(&["arges"])), 0);
    assert!(call_of(&calls, "nixos-anywhere").is_some());
}
