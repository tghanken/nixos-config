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
