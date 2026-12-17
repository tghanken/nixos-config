//! External command execution behind an injectable trait so tests can assert
//! the exact command lines the shell tools used to run.

use std::ffi::OsString;
use std::io::{self, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};

static SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn record_signal(signal: i32) {
    SIGNAL.store(signal, Ordering::Relaxed);
}

pub fn install_handlers() -> io::Result<()> {
    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
        // SAFETY: the handler has the C signal ABI and only stores an atomic integer.
        if unsafe { libc::signal(signal, record_signal as *const () as libc::sighandler_t) }
            == libc::SIG_ERR
        {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

pub fn interrupted() -> Option<i32> {
    let signal = SIGNAL.load(Ordering::Relaxed);
    (signal != 0).then_some(128 + signal)
}

/// Where a child process's standard output goes for one invocation.
pub enum Stdout {
    /// Write to the CLI's stdout, like a shell command without redirection.
    Inherit,
    /// Capture into [`Outcome::stdout`], like `$(...)`.
    Capture,
    /// Discard, like `>/dev/null`.
    Null,
    /// Write to a file, creating or truncating it like a shell `>` redirect.
    File(PathBuf, u32),
}

/// One external invocation. `prog` and `args` mirror a shell command line
/// exactly. A nonempty `env` replaces the child environment. `stdin`
/// feeds data through a pipe, mirroring `printf | prog`.
pub struct Request {
    pub prog: String,
    pub args: Vec<String>,
    pub env: Vec<(OsString, OsString)>,
    pub stdin: Option<Vec<u8>>,
    pub stdout: Stdout,
    pub stderr_null: bool,
    pub(crate) cleanup: bool,
}

impl Request {
    fn command(&self) -> io::Result<Command> {
        let mut cmd = Command::new(&self.prog);
        cmd.args(&self.args);
        if !self.env.is_empty() {
            cmd.env_clear();
        }
        cmd.envs(self.env.iter().map(|(k, v)| (k, v)));
        if self.stdin.is_some() {
            cmd.stdin(Stdio::piped());
        }
        cmd.stdout(match &self.stdout {
            Stdout::Inherit => Stdio::inherit(),
            Stdout::Capture => Stdio::piped(),
            Stdout::Null => Stdio::null(),
            Stdout::File(path, mode) => Stdio::from(crate::fsx::output(path, *mode)?),
        });
        cmd.stderr(if self.stderr_null {
            Stdio::null()
        } else {
            Stdio::inherit()
        });
        Ok(cmd)
    }

    pub fn new(prog: impl Into<String>, args: impl IntoIterator<Item = impl Into<String>>) -> Self {
        Self {
            prog: prog.into(),
            args: args.into_iter().map(Into::into).collect(),
            env: Vec::new(),
            stdin: None,
            stdout: Stdout::Inherit,
            stderr_null: false,
            cleanup: false,
        }
    }

    pub fn env(mut self, env: Vec<(OsString, OsString)>) -> Self {
        self.env = env;
        self
    }

    pub fn stdin(mut self, data: impl Into<Vec<u8>>) -> Self {
        self.stdin = Some(data.into());
        self
    }

    pub fn capture(mut self) -> Self {
        self.stdout = Stdout::Capture;
        self
    }

    pub fn null_stdout(mut self) -> Self {
        self.stdout = Stdout::Null;
        self
    }

    pub fn stdout_file(mut self, path: impl Into<PathBuf>, mode: u32) -> Self {
        self.stdout = Stdout::File(path.into(), mode);
        self
    }

    pub fn discard_stderr(mut self) -> Self {
        self.stderr_null = true;
        self
    }
}

/// The result of one invocation.
#[derive(Clone)]
pub struct Outcome {
    pub code: i32,
    pub stdout: Vec<u8>,
}

impl Outcome {
    pub fn ok(stdout: impl Into<Vec<u8>>) -> Self {
        Self {
            code: 0,
            stdout: stdout.into(),
        }
    }

    pub fn failed(code: i32) -> Self {
        Self {
            code,
            stdout: Vec::new(),
        }
    }

    pub fn stdout_str(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }

    /// Mirrors `set -e`: `Some(code)` when an unguarded command failed and
    /// the subcommand must abort with that exit code.
    pub fn aborted(&self) -> Option<i32> {
        (self.code != 0).then_some(self.code)
    }
}

pub trait Runner {
    fn run(&mut self, req: Request) -> io::Result<Outcome>;
}

/// Runs real child processes. `trace` mirrors `set -x`: every command line
/// is printed to stderr before it runs.
pub struct SystemRunner {
    trace: Arc<AtomicBool>,
}

impl SystemRunner {
    pub fn new(trace: Arc<AtomicBool>) -> Self {
        Self { trace }
    }
}

impl Runner for SystemRunner {
    fn run(&mut self, req: Request) -> io::Result<Outcome> {
        if !req.cleanup
            && let Some(code) = interrupted()
        {
            return Ok(Outcome::failed(code));
        }
        if self.trace.load(Ordering::Relaxed) {
            let _ = writeln!(io::stderr(), "{} {}", req.prog, req.args.join(" "));
        }
        let mut cmd = req.command()?;
        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(error) => {
                if !req.stderr_null {
                    let _ = writeln!(io::stderr(), "{}: {error}", req.prog);
                }
                return Ok(Outcome::failed(match error.kind() {
                    io::ErrorKind::NotFound => 127,
                    io::ErrorKind::PermissionDenied => 126,
                    _ => 1,
                }));
            }
        };
        if let (Some(data), Some(mut handle)) = (req.stdin.as_ref(), child.stdin.take())
            && let Err(error) = handle.write_all(data)
            && error.kind() != io::ErrorKind::BrokenPipe
        {
            child.wait()?;
            return Err(error);
        }
        let output = child.wait_with_output()?;
        let status = output.status;
        let code = status
            .code()
            .unwrap_or_else(|| status.signal().map(|signal| 128 + signal).unwrap_or(1));
        Ok(Outcome {
            code: if req.cleanup {
                code
            } else {
                interrupted().unwrap_or(code)
            },
            stdout: output.stdout,
        })
    }
}
