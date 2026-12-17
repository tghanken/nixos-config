//! `ingest-syncthing-ids`: query workstations over SSH for their Syncthing
//! device ID and save it for automatic peer discovery.

use nxcli_core::cli::Parse;
use nxcli_core::commands::{Ctx, refuse_with_usage};

use crate::cli;

/// The remote query script, byte-for-byte the argument the shell app passed
/// to `ssh`.
const REMOTE_QUERY: &str = "
        if [ -f /home/tghanken/.config/syncthing/cert.pem ] && command -v syncthing >/dev/null 2>&1; then
          syncthing --home /home/tghanken/.config/syncthing --device-id 2>/dev/null
        elif [ -f /home/tghanken/.config/syncthing/config.xml ]; then
          grep -oP \"(?<=<device id=\\\")[^\\\"]*\" /home/tghanken/.config/syncthing/config.xml | head -n 1
        elif [ -f /persist/user/home/tghanken/.config/syncthing/config.xml ]; then
          grep -oP \"(?<=<device id=\\\")[^\\\"]*\" /persist/user/home/tghanken/.config/syncthing/config.xml | head -n 1
        fi
      ";

pub fn run(ctx: &mut Ctx, args: Vec<String>) -> i32 {
    match cli::ingest_syncthing_ids(&args) {
        Parse::Ok(parsed) => ingest(ctx, parsed),
        Parse::Help => {
            ctx.say(cli::USAGE_INGEST_SYNCTHING_IDS.trim_end_matches('\n'));
            0
        }
        Parse::Refuse {
            message,
            usage_on_stderr,
            code,
        } => refuse_with_usage(
            ctx,
            cli::USAGE_INGEST_SYNCTHING_IDS,
            &message,
            usage_on_stderr,
            code,
        ),
    }
}

fn ingest(ctx: &mut Ctx, parsed: cli::IngestSyncthingIds) -> i32 {
    let hosts = if parsed.hosts.is_empty() {
        ctx.workstation_hosts().unwrap_or_default()
    } else {
        parsed.hosts
    };

    ctx.say(&format!(
        "==> Ingesting Syncthing device IDs for: {}",
        hosts.join(" ")
    ));

    for host in &hosts {
        let target = parsed.target.clone().unwrap_or(format!("root@{host}"));
        let out_file = if ctx.repo(&format!("nix/hosts/{host}/syncthing")).is_dir() {
            ctx.repo(&format!("nix/hosts/{host}/syncthing/id"))
        } else {
            ctx.repo(&format!("nix/hosts/{host}/syncthing.id"))
        };

        ctx.say(&format!(
            "--> Fetching Syncthing ID from {host} ({target})..."
        ));
        // `... 2>/dev/null || true`: a failing query is tolerated, and the
        // shell strips trailing newlines from the command substitution.
        let device_id = ctx
            .run(
                nxcli_core::runner::Request::new(
                    "ssh",
                    [
                        "-o",
                        "BatchMode=yes",
                        "-o",
                        "ConnectTimeout=5",
                        target.as_str(),
                        REMOTE_QUERY,
                    ],
                )
                .capture()
                .discard_stderr(),
            )
            .ok()
            .filter(|outcome| outcome.code == 0)
            .map(|outcome| outcome.stdout_str())
            .unwrap_or_default();
        let device_id = device_id.trim_end_matches('\n');

        if !device_id.is_empty() {
            if let Err(error) =
                nxcli_core::fsx::write_file(&out_file, format!("{device_id}\n").as_bytes(), 0o644)
            {
                ctx.warn(&format!(
                    "ERROR: Could not write {out_file}: {error}",
                    out_file = out_file.display()
                ));
                return 1;
            }
            ctx.say(&format!(
                "    Saved device ID to {out_file}: {device_id}",
                out_file = out_file.display()
            ));
        } else {
            ctx.warn(&format!(
                "    WARNING: Could not retrieve Syncthing device ID from {host}. Is Syncthing running?"
            ));
        }
    }

    ctx.say("==> Ingestion complete.");
    0
}
