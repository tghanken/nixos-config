# GitHub Actions runners on NixOS

Self-hosted runners for hercules (and any host that imports
`flake.modules.utils.github-runner`).

## Layout

- **One NixOS container per GitHub owner** (`tghanken`, `actionable-work`, …)
- **One agenix PAT per owner** — mounted only into that owner's container
- **`num` ephemeral `services.github-runners` units per repository** inside
  the owner container (default `num = 1`)

Example on hercules (`num = 4` each):

| Container                        | PAT secret                          | Repos                       |
| -------------------------------- | ----------------------------------- | --------------------------- |
| `github-runners-tghanken`        | `github_runner_tghanken.age`        | `nixos-config`, `seneschal` |
| `github-runners-actionable-work` | `github_runner_actionable_work.age` | whole org (`repo = null`)   |

Shared with the host (by design): read-only `/nix/store`, read-only nix-daemon
socket, and the Docker socket only when `dockerSocket = true` (off by default; no
runner uses it today, since all CI only runs Nix). Containers **do not** run their own
`nix-daemon` when store sharing is enabled — a second daemon on the shared
socket would replace the host socket and break Nix for the whole machine.
Isolation is for **tokens / runner state**, not for build sandboxing.

With `shareNixStore` enabled, the container and runner use the host's
`nix.package` (Determinate Nix on hercules). Evaluation happens in the client,
so a dev shell that puts another `nix` first on `PATH` can change the thunk
counts reported by `NIX_SHOW_STATS`.

## Job permissions and store visibility

Jobs run as ordinary Nix clients. The default `allowed-users = *` lets
`github-runner` build and fetch substitutes. If you restrict that list, include
the runner alongside other authorized users. Keep it out of `trusted-users`
because trusted clients can override sandbox and signature checks, effectively
giving jobs root access on the daemon's machine.

With `shareNixStore = true`, the host daemon performs substitutions using the
host's `nix.settings.substituters` and `nix.settings.trusted-public-keys`.
Configure any additional caches and keys there. Check each repository for
workflow flags or flake `nixConfig` that assume jobs can authorize new caches.
Client-side settings such as `eval-cores` still work. With sharing disabled,
each container runs its own daemon and uses its own cache settings. Ordinary
builds and substitutions need no daemon trust in that mode either.

**Known limitation.** Every job with store sharing enabled can read the entire
host `/nix/store`, including sources from other repositories built on the host.
The read-only mount prevents writes but leaves those sources visible. Separate
stores per owner would close this exposure across owners at the cost of more
disk space and less reuse of build outputs.

This repository skips self-hosted jobs for pull requests from forks. Apply
the same guard to other repositories using these runners.

## Authentication: what to use

The nixpkgs `services.github-runners` module accepts a file containing either:

1. **Fine-grained PAT** (recommended)
2. **Classic PAT**
3. **Runner registration token** (not recommended — expires in ~1 hour)

There is **no first-class GitHub App support** in the module today. A GitHub App
is nicer long-term (short-lived tokens, org install, no user-owned secret), but
you would need a small wrapper that mints a registration token into the
`tokenFile` before the runner starts. Until then, use fine-grained PATs.

Registration tokens from the “Add runner” UI are a bad fit for NixOS: any
reconfigure after expiry fails with opaque `404`s.

## Fine-grained PAT (recommended)

Create one PAT **per owner** (Settings → Developer settings → Fine-grained tokens,
or org → Settings → Personal access tokens if using an org-owned token).

### Resource owner

- Personal repos: your user (`tghanken`)
- Org repos: the organization (`actionable-work`)

### Repository access

- **Only select repositories** you register runners for  
  (e.g. `nixos-config` + `seneschal`, or `actionable`)

### Permissions

Under **Repository permissions**:

| Permission         | Access         | Why                                                       |
| ------------------ | -------------- | --------------------------------------------------------- |
| **Administration** | Read and write | Required to create/manage self-hosted runners on the repo |

That is the permission GitHub exposes for “repository self-hosted runners”.
nixpkgs documents it as _Read and Write access to … repository self hosted runners_;
in the fine-grained UI this maps to **Administration** (not the separate Actions
permission).

If Administration alone fails registration, also try:

| Permission   | Access                                       |
| ------------ | -------------------------------------------- |
| **Actions**  | Read and write                               |
| **Metadata** | Read-only (usually required / auto-included) |

### Org-wide runners (optional)

If you later register at `https://github.com/<org>` instead of per-repo URLs:

- Resource owner = organization
- Repository access = **All repositories** (or the set you care about)
- Organization permissions: **Self-hosted runners** → Read and write

Set `repo = null` on a runner entry to register at the org URL. Per-repo entries
need only repo Administration on the listed repos. Org runners also need the
org runner group (Default) to allow the repositories, including public ones.

### Token file format

Exactly one line, **no trailing newline**:

```bash
# create / update the agenix secret (opens $EDITOR)
just es github_runner_tghanken
# paste the token with no newline, or from a file:
# printf '%s' "$TOKEN" | … into the editor buffer
```

Secret names (hyphens → underscores):

- `encrypted/github_runner_tghanken.age`
- `encrypted/github_runner_actionable_work.age`

Public keys for those secrets are in `nix/modules/secrets/secret_files/secrets.nix`
(hercules host key + your user keys).

## Classic PAT (fallback)

| Use case          | Classic scope |
| ----------------- | ------------- |
| User/repo runners | `repo`        |
| Org-wide runners  | `admin:org`   |

Prefer fine-grained tokens; classic scopes are broader than needed.

## Labels / `runs-on`

Default labels from GitHub: `self-hosted`, `Linux`, `X64`.  
This module also adds `nixos` and the hostname (e.g. `hercules`).

```yaml
jobs:
  build:
    runs-on: [self-hosted, nixos, hercules]
```

Do not add a redundant `linux` label.

Runners are **ephemeral** (`ephemeral = true`): each job gets a fresh
registration, which avoids stale credentials after GitHub deletes idle
runners. GitHub runner names look like
`tghanken-nixos-config-hercules-01` (zero-padded index).

## Verification

The [runner specification](../../.bloomery/specs/RUNNER/README.md)
separates manual registration checks from automated recovery scenarios.
Run `nix develop path:. --command bloomery check --check '*:github-runner-health:test'`
to test the [Rust watchdog](../../packages/rust/bins/github-runner-health)
with simulated systemd responses and clocks. Use
`bloomery spec trace RUNNER-HEALTH-DECISION-001` in the dev shell to
find the tests for stable listeners.

## Automatic recovery

By default, each owner gets a host timer named `<container>-health.timer`.
It runs every 10 minutes with up to 30 seconds of jitter. One runner
continuously active for at least five minutes protects the whole container,
whether waiting for work or running a job.

The check looks for a recent automatic restart with no stable runner, or
a container where every runner is failed or activating. It checks the start
time because the restart count also includes earlier jobs. A young active
listener may already have a job, so the check samples again every 10 seconds
for up to five minutes. Each unit can restart once after a job, even if
several jobs finish together. If the same unit starts again at least twice
during the wait and no runner reaches stability, the check restarts the
container even if a young listener is active at the deadline. Two short
jobs on the same runner can also meet this threshold.

The host uses `machinectl` to find the container leader and `nsenter` to query
the configured services directly inside the container. Failed queries or
incomplete samples log a warning and skip recovery until the next check.
These checks exit successfully so the service stays out of the failed state.

Bloomery builds the Rust watchdog in `packages/rust/bins/github-runner-health`
and exposes it as the flake package `github-runner-health`. The host service
passes the container name and expected unit names as arguments, sets
`WINDOW_SEC` and `COOLDOWN_SEC` from `healthCheck.windowSec` and
`healthCheck.cooldownSec`, and puts systemd and util-linux on `PATH`.
The decision logic uses parsed samples, monotonic time and the previous
restart attempt. The I/O layer runs the commands, updates the stamp in
`STATE_DIRECTORY` and logs the outcome.

The host records each attempt in `/var/lib/<container>-health/last-restart`
before requesting a restart, limiting recovery to once per hour per owner
even during a GitHub outage. To change the defaults, set these options on
the host.

```nix
services.github-runner-containers.healthCheck = {
  enable = true;
  intervalSec = 600;
  windowSec = 300;
  cooldownSec = 3600;
};
```

### Investigating a stall

The root cause still needs to be captured ([#157, option 3](https://github.com/tghanken/nixos-config/issues/157)).
On the host, replace `<container>` with the owner container name. Check the
watchdog decision and capture the runner logs before a manual restart.
Look for registration failures involving replacement or saved credentials.

```bash
journalctl -u '<container>-health.service' --since -2h
journalctl -M <container> -u 'github-runner-*' --since -2h
systemctl restart container@<container>
```

## Parallelism (`num`)

Set `num` on a repo entry to register that many parallel runners (same
labels, same PAT). Hercules uses `num = 4`.

```nix
services.github-runner-containers.runners = [
  {
    owner = "tghanken";
    repo = "nixos-config";
    num = 4;
  }
];
```

## Deploy checklist

1. Create the two fine-grained PATs with the scopes above
2. `just es github_runner_tghanken` and `just es github_runner_actionable_work`
3. Deploy hercules
4. Confirm containers: `machinectl list` → `github-runners-tghanken`, `github-runners-actionable_work`
5. Confirm runners under each repo’s **Settings → Actions → Runners**
   (expect `num` online runners per repo; remove any old unsuffixed names)

## Adding a repo

```nix
services.github-runner-containers.runners = [
  # …
  {
    owner = "tghanken";
    repo = "new-repo";
    num = 2;
  }
];
```

If the owner is new, add `encrypted/github_runner_<owner>.age` to `secrets.nix`
and create the PAT/secret. If the owner already exists, extend that owner’s
fine-grained PAT repository list to include the new repo.
