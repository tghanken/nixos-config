//! Hand-written argument parsers for the `nxcli` subcommands implemented
//! in this crate (`reimage-host` lives in the `nxcli-reimage` crate). The
//! flag sets, positional orders and exit codes mirror the shell apps
//! exactly.

use nxcli_core::cli::{Parse, Unknown, unbound, unknown_option};

pub const USAGE_INGEST_HOST_KEYS: &str = "\
Usage: ingest-host-keys [host...] [options]

Connects to running NixOS hosts over SSH, retrieves their active
/etc/ssh/ssh_host_ed25519_key, updates nix/hosts/<host>/key.pub,
and encrypts it into nix/hosts/<host>/key.age using admin master keys.

Options:
  --target <target> Target SSH connection string (valid only when a single host is specified)
  --force           Overwrite existing key.pub and key.age
  --dry-run         Verify remote host keys without modifying files
  -h, --help        Show this help message

Examples:
  ingest-host-keys                       # Ingests all reachable hosts
  ingest-host-keys arges                 # Ingests arges (targets root@arges)
  ingest-host-keys arges --target root@192.168.1.50
  ingest-host-keys hades poseidon zeus
";

pub const USAGE_INGEST_SYNCTHING_IDS: &str = "\
Usage: ingest-syncthing-ids [host...] [options]

Connects to running NixOS workstations over SSH, queries Syncthing for its
device ID, and saves it to nix/hosts/<host>/syncthing.id for automatic peer discovery.

Options:
  --target <target> Target SSH connection string (valid only when a single host is specified)
  -h, --help        Show this help message

Examples:
  ingest-syncthing-ids                   # Ingests from all configured workstations
  ingest-syncthing-ids hercules
  ingest-syncthing-ids pegasus --target root@100.64.0.5
";

pub const USAGE_PREGENERATE_SYNCTHING_KEYS: &str = "\
Usage: pregenerate-syncthing-keys [host...] [options]

Pregenerates Syncthing TLS keypair (cert.pem & key.pem) and Device ID
(syncthing.id) for NixOS workstations before initial deployment.
Encrypts key.pem with master age recipients to nix/hosts/<host>/syncthing.key.age.

Options:
  -f, --force       Overwrite existing Syncthing keys if present
  --no-rekey        Do not run agenix rekey after key generation
  -h, --help        Show this help message

Examples:
  pregenerate-syncthing-keys                # Pregenerate for all workstations missing keys
  pregenerate-syncthing-keys hercules
  pregenerate-syncthing-keys pegasus --force
";

pub struct IngestHostKeys {
    pub hosts: Vec<String>,
    pub target: Option<String>,
    pub force: bool,
    pub dry_run: bool,
}

pub fn ingest_host_keys(args: &[String]) -> Parse<IngestHostKeys> {
    let mut parsed = IngestHostKeys {
        hosts: Vec::new(),
        target: None,
        force: false,
        dry_run: false,
    };
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-h" | "--help" => return Parse::Help,
            "--target" => match args.get(index + 1) {
                Some(value) if value.starts_with('-') => {
                    return unknown_option(value, Unknown::Strict);
                }
                Some(value) => {
                    parsed.target = Some(value.clone());
                    index += 2;
                }
                None => return unbound("$2"),
            },
            "--force" => {
                parsed.force = true;
                index += 1;
            }
            "--dry-run" => {
                parsed.dry_run = true;
                index += 1;
            }
            arg if arg.starts_with('-') => return unknown_option(arg, Unknown::Strict),
            host if nxcli_core::cli::invalid_host(host) => {
                return nxcli_core::cli::refuse_host(host);
            }
            host => {
                parsed.hosts.push(host.to_string());
                index += 1;
            }
        }
    }
    if parsed.hosts.len() > 1 && parsed.target.is_some() {
        return Parse::Refuse {
            message: "ERROR: --target can only be used with a single host.".to_string(),
            usage_on_stderr: false,
            code: 1,
        };
    }
    Parse::Ok(parsed)
}

pub struct IngestSyncthingIds {
    pub hosts: Vec<String>,
    pub target: Option<String>,
}

pub fn ingest_syncthing_ids(args: &[String]) -> Parse<IngestSyncthingIds> {
    let mut parsed = IngestSyncthingIds {
        hosts: Vec::new(),
        target: None,
    };
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-h" | "--help" => return Parse::Help,
            "--target" => match args.get(index + 1) {
                Some(value) if value.starts_with('-') => {
                    return unknown_option(value, Unknown::Plain);
                }
                Some(value) => {
                    parsed.target = Some(value.clone());
                    index += 2;
                }
                None => return unbound("$2"),
            },
            arg if arg.starts_with('-') => return unknown_option(arg, Unknown::Plain),
            host if nxcli_core::cli::invalid_host(host) => {
                return nxcli_core::cli::refuse_host(host);
            }
            host => {
                parsed.hosts.push(host.to_string());
                index += 1;
            }
        }
    }
    Parse::Ok(parsed)
}

pub struct PregenerateSyncthingKeys {
    pub hosts: Vec<String>,
    pub force: bool,
    pub do_rekey: bool,
}

pub fn pregenerate_syncthing_keys(args: &[String]) -> Parse<PregenerateSyncthingKeys> {
    let mut parsed = PregenerateSyncthingKeys {
        hosts: Vec::new(),
        force: false,
        do_rekey: true,
    };
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-h" | "--help" => return Parse::Help,
            "-f" | "--force" => {
                parsed.force = true;
                index += 1;
            }
            "--no-rekey" => {
                parsed.do_rekey = false;
                index += 1;
            }
            arg if arg.starts_with('-') => return unknown_option(arg, Unknown::Plain),
            host if nxcli_core::cli::invalid_host(host) => {
                return nxcli_core::cli::refuse_host(host);
            }
            host => {
                parsed.hosts.push(host.to_string());
                index += 1;
            }
        }
    }
    Parse::Ok(parsed)
}

pub struct RekeySecrets {
    /// `rekey-secrets edit <file>`: the arguments handed to `agenix edit`.
    pub edit: Option<Vec<String>>,
    pub check_only: bool,
    pub passthrough: Vec<String>,
}

pub fn rekey_secrets(args: &[String]) -> Parse<RekeySecrets> {
    if args.first().map(String::as_str) == Some("edit") {
        return Parse::Ok(RekeySecrets {
            edit: Some(args[1..].to_vec()),
            check_only: false,
            passthrough: Vec::new(),
        });
    }
    let mut check_only = false;
    let mut passthrough = Vec::new();
    for arg in args {
        if arg == "--check-only" {
            check_only = true;
        } else {
            passthrough.push(arg.clone());
        }
    }
    Parse::Ok(RekeySecrets {
        edit: None,
        check_only,
        passthrough,
    })
}
