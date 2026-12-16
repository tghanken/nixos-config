mod decision;
mod sample;
#[cfg(test)]
mod tests;

use decision::{Decision, Observation, cooling_down};
use std::error::Error;
use std::fs::{self, File, FileTimes};
use std::os::unix::{fs::MetadataExt, process::ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{env, io, thread};

const PROPERTIES: &str = "Id,LoadState,ActiveState,ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic,NRestarts,Result";

fn query(command: &mut Command) -> Option<String> {
    let output = command.stderr(Stdio::inherit()).output().ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

fn sample(container: &str, units: &[String]) -> sample::Sample {
    let pid =
        query(Command::new("machinectl").args(["show", container, "-p", "Leader", "--value"]));
    let leader = sample::leader(pid.as_deref())?;
    let output = query(
        Command::new("nsenter")
            .args(["--target", leader, "--all", "--", "systemctl", "show"])
            .args(units)
            .args(["--all", "-p", PROPERTIES]),
    );
    sample::parse(output.as_deref(), units)
}

// systemd timestamps use CLOCK_MONOTONIC. Instant has no public epoch.
fn monotonic_seconds() -> io::Result<u64> {
    let mut time = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: time is writable for the duration of the call.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut time) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(time.tv_sec as u64)
}

fn recover(container: &str, stamp: &Path, cooldown: i64) -> Result<ExitCode, Box<dyn Error>> {
    let last = match fs::metadata(stamp) {
        Ok(meta) => Some(meta.mtime()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e.into()),
    };
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs() as i64;
    if cooling_down(now, last, cooldown) {
        println!("{container} suppressed - restart cooldown");
        return Ok(ExitCode::SUCCESS);
    }
    // Record even an unsuccessful attempt, preserving any existing contents.
    let attempt = SystemTime::now();
    File::options()
        .create(true)
        .append(true)
        .open(stamp)?
        .set_times(FileTimes::new().set_accessed(attempt).set_modified(attempt))?;
    println!("{container} restarting - runner units unhealthy");
    let status = Command::new("systemctl")
        .args(["try-restart", &format!("container@{container}.service")])
        .status()?;
    Ok(ExitCode::from(
        status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or_default()) as u8,
    ))
}

fn main() -> Result<ExitCode, Box<dyn Error>> {
    run(env::args().skip(1))
}

fn run(mut args: impl Iterator<Item = String>) -> Result<ExitCode, Box<dyn Error>> {
    let container = args.next().ok_or("expected container")?;
    let units: Vec<_> = args.collect();
    if units.first().is_none_or(String::is_empty) {
        eprintln!("expected runner units");
        return Ok(ExitCode::from(127));
    }
    let window = env::var("WINDOW_SEC")?.parse()?;
    let cooldown: i64 = env::var("COOLDOWN_SEC")?.parse()?;
    if cooldown <= 0 {
        return Err("COOLDOWN_SEC must be positive".into());
    }
    let state = PathBuf::from(env::var("STATE_DIRECTORY")?);
    if !state.is_dir() {
        return Err("STATE_DIRECTORY must be an existing directory".into());
    }
    let stamp = state.join("last-restart");
    let mut observation = Observation::new(monotonic_seconds()?, window);
    loop {
        match observation.observe(sample(&container, &units), monotonic_seconds()?) {
            Decision::Wait => {
                thread::sleep(Duration::from_secs(10));
                continue;
            }
            Decision::Warn(reason) => eprintln!("<4>{container} suppressed - {reason}"),
            Decision::Healthy => println!("{container} healthy"),
            Decision::Listener => println!("{container} suppressed - active listener"),
            Decision::Recover => return recover(&container, &stamp, cooldown),
        }
        return Ok(ExitCode::SUCCESS);
    }
}
