//! Argument-parsing primitives shared by every `nxcli` subcommand parser.
//!
//! The exit-code and output conventions mirror the shell apps: `-h` and
//! `--help` print the usage text and exit 0, unknown options print a message
//! plus the usage text and exit 1, and a missing option value exits 1 the
//! way bash's unbound `$2` did.

/// Outcome of parsing one subcommand's arguments.
pub enum Parse<T> {
    Ok(T),
    /// `-h`/`--help` was seen: print the usage text to stdout, exit 0.
    Help,
    /// Parsing refused: `message` goes to stderr, then the usage text (to
    /// stdout unless `usage_on_stderr`), exit with `code`.
    Refuse {
        message: String,
        usage_on_stderr: bool,
        code: i32,
    },
}

/// bash's unbound `$2` message and exit status (1), emitted when an option
/// that requires a value is the last argument.
pub fn unbound<T>(variable: &str) -> Parse<T> {
    Parse::Refuse {
        message: format!("nxcli: {variable}: unbound variable"),
        usage_on_stderr: false,
        code: 1,
    }
}

/// Unknown-option refusals, one per wording the shell apps used.
pub enum Unknown {
    /// `ERROR: Unknown option '<arg>'` on stderr, then the usage text.
    Strict,
    /// `Unknown option: <arg>` on stderr, then the usage text.
    Plain,
}

/// Builds the refusal for an unknown option in the given wording.
pub fn unknown_option<T>(arg: &str, style: Unknown) -> Parse<T> {
    let (message, usage_on_stderr) = match style {
        Unknown::Strict => (format!("ERROR: Unknown option '{arg}'"), true),
        Unknown::Plain => (format!("Unknown option: {arg}"), false),
    };
    Parse::Refuse {
        message,
        usage_on_stderr,
        code: 1,
    }
}

pub fn invalid_host(host: &str) -> bool {
    matches!(host, "" | "." | "..") || host.contains('/') || host.starts_with('-')
}

pub fn refuse_host<T>(host: &str) -> Parse<T> {
    Parse::Refuse {
        message: format!("ERROR: Invalid host '{host}'"),
        usage_on_stderr: true,
        code: 1,
    }
}
