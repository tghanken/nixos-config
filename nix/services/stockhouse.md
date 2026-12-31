# Stockhouse on every host

> **Paused (2026-12-30).** The proxy, sign-in and uploader are switched off on
> every host, the shared lab client packages included, until the new lab version
> is ready. To resume, set `paused = false` in `stockhouse.nix` and
> `active = true` in `nix/checks/stockhouse.test.nix`. Sealed tokens and the
> upload queue stay in the persist volume meanwhile.
> `nix/checks/vm-network.sh` needs the `stockhouse` user and does not run while
> paused.

For the organization 1 move use the [shared lab client](../../docs/runbooks/lab.md#shared-lab-client)
procedure on Hercules. The defaults below describe the ordinary fleet.

Run `sudo stockhouse-auth login --device` once per host, approve with MFA
in the browser, then run `sudo stockhouse-auth status`. Each host seals its
own tokens. On hosts with impermanence, the key and state survive rollback.
Only Hercules uploads build outputs. After switching Hercules, log out
and back in as `tghanken` to pick up the `stockhouse-push` group and
`BLOOMERY_PUSH`. Explicit mode disables the build hook and store rescans.

Bloomery checks in this user's session send eligible outputs to
`stockhouse push --stdin` after passing or failing. The environment
overrides each repository's push command. Keep the default stdin delivery
mode. Run `BLOOMERY_PUSH=0 bloomery check` to skip uploads for one run.
For a plain Nix build, use `nix build --print-out-paths | stockhouse push --stdin`.

Nix queries cache.nixos.org and the existing caches directly alongside the
loopback proxy. If the lab is unreachable or still returns 401 after any
permitted refresh, the proxy returns 503. Nix can use another substituter
or build locally with `fallback = true`. Offline builds still need local
sources and build dependencies.

Nix allows one download attempt and one second to connect. That limit only
covers the connection to the proxy for lab requests. Stockhouse separately
allows two seconds to connect or wait between reads from the lab and three
seconds for OAuth connections and reads. These are per-operation limits.
