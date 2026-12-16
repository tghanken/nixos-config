# Runner health decisions

The health checker runs inside the host as a systemd oneshot service per
owner container (`<container>-health.service`, started by a jittered timer).
It cannot query systemd inside the container directly, so it resolves the
container leader PID with `machinectl show` and reads the runner units with
`systemctl show` through `nsenter --target <leader> --all`.

Each sample classifies the container:

- A unit is expected by name; unexpected, duplicate, missing, or malformed
  unit records abort the sample with a `suppressed - <reason>` diagnostic
  logged through syslog (`<4>`). A unit count mismatch against the expected
  runner unit list is also suppressed.
- `healthy` means any listener has been active for at least the stability
  window (`windowSec`, default 300 s), or at least one unit is neither failed
  nor activating and no unit restarted within the window. A stable peer
  prevents recovery even on the final sample.
- Otherwise, an active listener yields `listening`. If every unit is failed
  or activating and none shows a failure, the verdict is `starting`.
- All remaining samples are `unhealthy` and trigger immediate recovery.
  This includes an all-down group with a failed unit or a non-success result.

For `listening` and `starting`, the checker samples every 10 seconds until
the deadline. It counts new starts separately for each unit. At the deadline,
it requests recovery if the verdict is still `starting` or the same unit
restarted at least twice. Otherwise it leaves the young listener running,
even if several units each restarted once after finishing jobs.

Recovery is `systemctl try-restart container@<container>.service`, throttled
by a per-container stamp file in the service state directory
(`cooldownSec`, default 3600 s). Suppressed outcomes never restart the
container: the host cannot distinguish its own query failures from real
outages, and guessing would restart healthy runners.

Rust tests in `packages/rust/bins/github-runner-health/src/tests.rs` feed
simulated systemd responses through the parser and decision logic. They
advance a monotonic clock between samples and check cooldown against the
wall-clock timestamp of the previous attempt.
