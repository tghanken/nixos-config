# Billet services

[nix/services/billets.nix](../nix/services/billets.nix) defines runner health,
the local model TCP proxy and the Restic REST server. Native NixOS modules
still provide activation and host integration. The Billet units render in
isolation and never start during checks.

## Checks

Run `timeout 1800 nix develop path:. --command bloomery check`.
The `billets` callback in [flake.nix](../flake.nix) registers three manifest
checks with Bloomery.

- `billet:runner-health:validate`
- `billet:model-proxy:validate`
- `billet:restic-rest-server:validate`

[billet-units](../nix/checks/billet.test.nix) also builds systemd files and
compares each complete rendered `ExecStart` with its native counterpart.
It joins native continuation lines and writes the literal words using
Billet's double quotes and `:` prefix, which disables variable expansion.
Store paths, argument order and argument count must match exactly.
The runner and proxy use Hercules units. The backup check enables the
wrapper with defaults in a separate NixOS evaluation.

The old wrapper set the nonexistent `services.restic.rest-server` option.
No host enabled it, so the error went unnoticed. The fixture exposed the
mistake and the wrapper now sets `services.restic.server`.

## Gaps in the pinned renderer

1. Billet starts services at multi-user.target with Type=exec and requires
   finite CPU and memory limits. The host units have no such quotas.
   Billet requires numeric non-root identities and creates accounts for
   non-default IDs. The checks use nobody and fixture-only limits.
2. Runner health needs a root oneshot, per-container StateDirectory,
   systemd and util-linux on PATH, and timer-only activation. Billet lacks
   OnBootSec, OnUnitActiveSec, accuracy and jitter controls. Some owner
   unit names exceed its 31-character limit.
3. Billet records secret references. It cannot rekey and materialize
   agenix-rekey token files or mount them for individual runners.
4. NixOS runner containers run multiple services, including a container-local
   nix-daemon when store sharing is disabled. They need bind mounts and can share the host store
   and daemon socket. A single-process image cannot represent this system.
5. Model proxies need DynamicUser and TCP socket activation with ListenStream,
   BindToDevice, FreeBind and startup and shutdown ordering. Billet supports
   private Unix connections. Interface firewall rules stay on the host.
6. Gufo supplies the model sync oneshot and timer. The llama-swap module
   generates and validates routing, groups and preload settings. Billet
   cannot extend those units with mount dependencies, ordered sync, the
   shared gufo account, GPU groups, unlimited locked memory and writable
   cache paths. Directory ownership and editor settings stay on the host.
7. Restic needs a simple service and a required TCP socket with ReusePort
   and FreeBind. Billet lacks this activation and the native combination
   of a restic account, restricted address families, private networking
   and a writable repository path. Persistence stays on the host.
