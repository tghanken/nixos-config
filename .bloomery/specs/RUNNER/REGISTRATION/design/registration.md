# Container layout

Each distinct owner in `services.github-runner-containers.runners` gets one
systemd-nspawn container named `github-runners-<owner>` (underscores and dots
sanitized to dashes, since container names disallow underscores). Every
declaration for that owner expands into `num` ephemeral runner services with
unique name suffixes (`-01`, `-02`, …) so parallel jobs cannot collide.

An entry with `repo = null` registers an organization-level runner serving
every repository the org's runner group allows; otherwise the runner is
scoped to the named repository. Runner names combine owner, scope and host
name so the same declaration stays unique across hosts.

Authentication: each owner needs `encrypted/github_runner_<owner>.age`
(hyphens and dots become underscores in the secret name). The container
bind-mounts only its own token file read-only, so a container compromise
cannot read another owner's PAT.

Runner services run with `Restart = mkForce "always"`: nixpkgs ships
`Restart=on-success`, which only covers the ephemeral exit-after-job flow and
would leave a runner dead after a failed start (e.g. a transient network
error during registration) until the next deploy.

With `shareNixStore` (default), containers bind-mount the host `/nix/store`
and the host nix-daemon socket read-only, run with `nix.enable = false` and
`NIX_REMOTE=daemon`, so jobs reuse host builds instead of fighting over a
container-local daemon on the shared socket.

With `bloomeryDaemon.socket` set (hercules), CI jobs lease Nix evaluations and
builds from the host's Bloomery admission daemon, the same one local checks
use, so CI and local runs share one set of machine caps. Systemd starts the
daemon under its own user on first connection. Systemd keeps the mode 0660 socket in the persistent
`/run/bloomery` directory, group `bloomery` with a fixed gid. Each container
bind-mounts the directory read-only, not the socket, so even a socket unit restart that
replaces the socket stays visible. Containers share host user ids, so the
container defines the group with the host's gid and the runner joins it. Jobs
get `BLOOMERY_DAEMON_SOCKET` and `BLOOMERY_DAEMON_PRIORITY=normal`. A daemon
that is down only makes a check warn and run without admission.
