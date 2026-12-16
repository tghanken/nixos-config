use crate::decision::{Decision, Observation, cooling_down};
use crate::sample::{leader, parse};

fn name(id: &str) -> String {
    format!("github-runner-{id}.service")
}

fn unit(id: &str, start: u64, state: &str) -> String {
    let result = if state == "failed" {
        "exit-code"
    } else {
        "success"
    };
    format!(
        "Id={}\nLoadState=loaded\nActiveState={state}\nActiveEnterTimestampMonotonic={start}000000\nInactiveExitTimestampMonotonic={start}000000\nNRestarts=7\nResult={result}\n\n",
        name(id)
    )
}

fn active(id: &str, start: u64) -> String {
    unit(id, start, "active")
}

fn simulate(ids: &[&str], output: impl Fn(u64) -> String) -> (u64, Decision) {
    let names: Vec<_> = ids.iter().map(|id| name(id)).collect();
    let mut watch = Observation::new(1000, 300);
    for elapsed in (0..=300).step_by(10) {
        let sample = parse(Some(&output(elapsed)), &names);
        let decision = watch.observe(sample, 1000 + elapsed);
        if decision != Decision::Wait {
            return (elapsed, decision);
        }
    }
    panic!("still waiting after deadline")
}

fn looping(elapsed: u64) -> String {
    active("a", 990 + elapsed / 60 * 60)
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-003"))]
fn repeated_starts() {
    assert_eq!(simulate(&["a"], looping), (300, Decision::Recover));
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-002"))]
fn one_ephemeral_job() {
    let result = simulate(&["a"], |elapsed| match elapsed {
        0..60 => active("a", 990),
        60..120 => unit("a", 990, "activating"),
        _ => active("a", 1120),
    });
    assert_eq!(result, (300, Decision::Listener));
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-001"))]
fn long_job_matures() {
    assert_eq!(
        simulate(&["a"], |_| active("a", 990)),
        (290, Decision::Healthy)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-003"))]
fn failed_unit() {
    assert_eq!(
        simulate(&["a"], |_| unit("a", 990, "failed")),
        (0, Decision::Recover)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-003"))]
fn still_starting() {
    assert_eq!(
        simulate(&["a"], |_| unit("a", 990, "activating")),
        (300, Decision::Recover)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-004"))]
fn cooldown_after_loop() {
    let (elapsed, decision) = simulate(&["a"], looping);
    assert_eq!(decision, Decision::Recover);
    assert!(cooling_down(1000 + elapsed as i64, Some(1000), 3600));
    assert!(!cooling_down(4600, Some(1000), 3600));
    assert!(!cooling_down(1300, None, 3600));
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-001"))]
fn stable_peer_at_deadline() {
    assert_eq!(
        simulate(&["a", "b"], |t| looping(t) + &active("b", 1000)),
        (300, Decision::Healthy)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-002"))]
fn separate_jobs_in_any_order() {
    let result = simulate(&["a", "b"], |t| {
        let a = active("a", if t < 60 { 990 } else { 1060 });
        let b = active("b", if t < 120 { 995 } else { 1120 });
        if t % 20 == 0 { a + &b } else { b + &a }
    });
    assert_eq!(result, (300, Decision::Listener));
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-001"))]
fn eight_stable_runners() {
    let ids: Vec<_> = (1..=8).map(|n| format!("test-org-{n:02}")).collect();
    let names: Vec<_> = ids.iter().map(String::as_str).collect();
    assert_eq!(
        simulate(&names, |_| ids.iter().map(|id| active(id, 600)).collect()),
        (0, Decision::Healthy)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-001"))]
fn no_recent_restart() {
    assert_eq!(
        simulate(&["a"], |_| active("a", 990)
            .replace("NRestarts=7", "NRestarts=0")),
        (0, Decision::Healthy)
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-005"))]
fn failed_queries() {
    assert_eq!(leader(Some("1234\n")), Ok("1234"));
    for pid in [None, Some("0"), Some("012"), Some("bad")] {
        assert_eq!(
            leader(pid),
            Err("query failed - cannot determine container leader".into())
        );
    }
    assert_eq!(
        Observation::new(1000, 300).observe(parse(None, &[name("a")]), 1000),
        Decision::Warn("query failed - cannot read runner units".into())
    );
}

fn warning(ids: &[&str], text: String, reason: &str) {
    assert_eq!(
        simulate(ids, |_| text.clone()),
        (0, Decision::Warn(reason.into()))
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-005"))]
fn wrong_unit_set() {
    let failed = unit("a", 990, "failed");
    warning(&["a", "b"], failed.clone(), "unit count 1 != expected 2");
    warning(
        &["a", "b"],
        failed.repeat(2),
        "duplicate unit github-runner-a.service",
    );
    warning(
        &["a"],
        unit("helper", 990, "failed"),
        "unexpected unit github-runner-helper.service",
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-005"))]
fn absent_unit() {
    warning(
        &["a"],
        active("a", 990).replace("loaded", "not-found"),
        "unit github-runner-a.service is not-found",
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-005"))]
fn malformed_fields() {
    let failed = unit("a", 990, "failed");
    warning(
        &["a"],
        failed.replace("Id=github-runner-a.service\n", ""),
        "missing field Id on unit #1",
    );
    warning(
        &["a"],
        failed.replace("NRestarts=7", "NRestarts=bad"),
        "invalid field NRestarts on unit github-runner-a.service",
    );
    warning(
        &["a"],
        failed.replace("Result=exit-code", ""),
        "missing field Result on unit github-runner-a.service",
    );
    warning(
        &["a"],
        failed.replace(
            "ActiveEnterTimestampMonotonic=990000000",
            "ActiveEnterTimestampMonotonic=-1",
        ),
        "invalid field ActiveEnterTimestampMonotonic on unit github-runner-a.service",
    );
}

#[test]
#[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-003"))]
fn recent_start_at_cutoff_without_a_listener() {
    let output = unit("a", 700, "inactive").replace(
        "ActiveEnterTimestampMonotonic=700000000",
        "ActiveEnterTimestampMonotonic=0",
    );
    assert_eq!(simulate(&["a"], |_| output.clone()), (0, Decision::Recover));
}

mod host {
    use std::fs::{self, Permissions};
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::process::{Command, ExitCode, Termination};
    use std::time::{Duration, SystemTime};
    use std::{env, process};

    struct FakeHost(PathBuf);

    impl FakeHost {
        fn new() -> Self {
            let dir = env::temp_dir().join(format!("runner-health-{}", process::id()));
            fs::create_dir(&dir).unwrap();
            let host = Self(dir);
            host.tool("machinectl", "echo 1234");
            let failed = super::unit("a", 990, "failed") + &super::unit("b", 990, "failed");
            host.tool("nsenter", &format!("printf '%s' '{failed}'"));
            host.tool("systemctl", "test -f last-restart || exit 1\nexit 23");
            host
        }

        fn tool(&self, name: &str, body: &str) {
            let path = self.0.join(name);
            let script = format!(
                "#!/bin/sh\necho {name} >&2\nprintf '%s\\n' {name} \"$@\" >> calls\n{body}\n"
            );
            fs::write(&path, script).unwrap();
            fs::set_permissions(path, Permissions::from_mode(0o700)).unwrap();
        }

        fn command(&self, expected: u8) -> Command {
            // Isolate PATH and capture inherited stderr without changing the test process.
            let mut cmd = Command::new(env::current_exe().unwrap());
            cmd.args([
                "--exact",
                "tests::host::restart_and_cooldown",
                "--nocapture",
            ])
            .current_dir(&self.0)
            .env("PATH", &self.0)
            .env("STATE_DIRECTORY", &self.0)
            .env("WINDOW_SEC", "300")
            .env("COOLDOWN_SEC", "3600")
            .env("EXPECTED_HEALTH_EXIT", expected.to_string());
            cmd
        }
    }

    impl Drop for FakeHost {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    #[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-003"))]
    #[cfg_attr(any(), bloomery("RUNNER-HEALTH-DECISION-004"))]
    fn restart_and_cooldown() {
        if let Ok(code) = env::var("EXPECTED_HEALTH_EXIT") {
            let args = ["test", "github-runner-a.service", "github-runner-b.service"];
            let status = crate::run(args.into_iter().map(String::from)).report();
            assert_eq!(status, ExitCode::from(code.parse::<u8>().unwrap()));
            return;
        }

        let host = FakeHost::new();
        assert_eq!(
            crate::run(["test".into()].into_iter()).unwrap(),
            ExitCode::from(127)
        );
        for (key, value) in [("COOLDOWN_SEC", "bad"), ("STATE_DIRECTORY", "")] {
            let invalid = host.command(1).env(key, value).output().unwrap();
            assert!(invalid.status.success(), "{invalid:?}");
            assert!(!host.0.join("calls").exists());
        }
        let stamp = host.0.join("last-restart");
        let first = host.command(23).output().unwrap();
        assert!(first.status.success(), "{first:?}");
        assert_eq!(first.stderr, b"machinectl\nnsenter\nsystemctl\n");
        assert_commands(&host);

        let file = fs::File::open(&stamp).unwrap();
        file.set_modified(SystemTime::now() - Duration::from_secs(60))
            .unwrap();
        let before = file.metadata().unwrap().modified().unwrap();
        let second = host.command(0).output().unwrap();
        assert!(second.status.success());
        assert_eq!(second.stderr, b"machinectl\nnsenter\n");
        assert!(
            String::from_utf8_lossy(&second.stdout).contains("test suppressed - restart cooldown")
        );
        assert_eq!(fs::metadata(stamp).unwrap().modified().unwrap(), before);
    }

    fn assert_commands(host: &FakeHost) {
        let calls = fs::read_to_string(host.0.join("calls")).unwrap();
        assert_eq!(
            calls.lines().collect::<Vec<_>>(),
            [
                "machinectl",
                "show",
                "test",
                "-p",
                "Leader",
                "--value",
                "nsenter",
                "--target",
                "1234",
                "--all",
                "--",
                "systemctl",
                "show",
                "github-runner-a.service",
                "github-runner-b.service",
                "--all",
                "-p",
                "Id,LoadState,ActiveState,ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic,NRestarts,Result",
                "systemctl",
                "try-restart",
                "container@test.service",
            ]
        );
    }
}
