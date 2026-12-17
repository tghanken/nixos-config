//! The `reimage-host` argument parser and usage text. The flag set,
//! positional order and exit codes mirror the former shell app exactly.

use nxcli_core::cli::{Parse, Unknown, unbound, unknown_option};

pub const USAGE_REIMAGE_HOST: &str = "\
Usage: reimage-host <host> [target] [options] [-- <extra nixos-anywhere args...>]

Idempotently re-images a host while preserving its SSH host identity and
agenix-rekey decryption capability across full disk wipes. Automatically
detects and restores the latest Restic backup into /persist/host and
/persist/user if available.

Arguments:
  host              Name of the host in self.nixosConfigurations (e.g. arges, hercules)
  target            Target SSH connection string (default: root@<host>)

Options:
  --new-key         Generate a new host keypair even if key.pub exists in repo
  --no-kexec        Skip kexec phase (use if target is already booted in an installer)
                    (equivalent to --phases disko,install,reboot)
  --kexec           Enable kexec phase (default: kexec,disko,install,reboot)
  --phases <p>      Explicit nixos-anywhere phases (default: kexec,disko,install,reboot)
  --no-restore      Do not attempt to restore Restic backups
  --ssh-timeout <t> Set SSH connect and command timeout in seconds (default: 10)
  --dry-run         Print commands and inspect staged keys without executing
  --debug           Enable bash xtrace and pass --debug to nixos-anywhere
  -h, --help        Show this help message
";

pub struct ReimageHost {
    pub host: Option<String>,
    pub target: Option<String>,
    pub phases: String,
    pub no_restore: bool,
    pub dry_run: bool,
    pub debug: bool,
    pub new_key: bool,
    pub ssh_timeout: String,
    pub extra_args: Vec<String>,
}

pub fn reimage_host(args: &[String]) -> Parse<ReimageHost> {
    let mut parsed = ReimageHost {
        host: None,
        target: None,
        phases: "kexec,disko,install,reboot".to_string(),
        no_restore: false,
        dry_run: false,
        debug: false,
        new_key: false,
        ssh_timeout: "10".to_string(),
        extra_args: Vec::new(),
    };
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "-h" | "--help" => return Parse::Help,
            "--new-key" => {
                parsed.new_key = true;
                index += 1;
            }
            "--no-kexec" => {
                parsed.phases = "disko,install,reboot".to_string();
                index += 1;
            }
            "--kexec" => {
                parsed.phases = "kexec,disko,install,reboot".to_string();
                index += 1;
            }
            "--phases" => match args.get(index + 1) {
                Some(value) => {
                    parsed.phases = value.clone();
                    index += 2;
                }
                None => return unbound("$2"),
            },
            "--no-restore" => {
                parsed.no_restore = true;
                index += 1;
            }
            "--dry-run" => {
                parsed.dry_run = true;
                index += 1;
            }
            "--debug" => {
                parsed.debug = true;
                index += 1;
            }
            "--ssh-timeout" => match args.get(index + 1) {
                Some(value) => {
                    parsed.ssh_timeout = value.clone();
                    index += 2;
                }
                None => return unbound("$2"),
            },
            "--" => {
                parsed.extra_args.extend(args[index + 1..].iter().cloned());
                break;
            }
            arg if arg.starts_with('-') => return unknown_option(arg, Unknown::Strict),
            positional => {
                if parsed.host.is_none() {
                    if nxcli_core::cli::invalid_host(positional) {
                        return nxcli_core::cli::refuse_host(positional);
                    }
                    parsed.host = Some(positional.to_string());
                } else if parsed.target.is_none() {
                    parsed.target = Some(positional.to_string());
                } else {
                    parsed.extra_args.push(positional.to_string());
                }
                index += 1;
            }
        }
    }
    Parse::Ok(parsed)
}
