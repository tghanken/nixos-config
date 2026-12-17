# Stockhouse on every host

Run `sudo stockhouse-auth login --device` once per host, approve with MFA
in the browser, then run `sudo stockhouse-auth status`. Each host seals its
own tokens. On hosts with impermanence, the key and state survive rollback.
Only Hercules uploads build outputs.

Nix queries cache.nixos.org and the existing caches directly alongside the
loopback proxy. If the lab is unreachable or still returns 401 after any
permitted refresh, the proxy returns 503. Nix can use another substituter
or build locally with `fallback = true`. Offline builds still need local
sources and build dependencies.

Nix allows one download attempt and one second to connect. That limit only
covers the connection to the proxy for lab requests. Stockhouse separately
allows two seconds to connect or wait between reads from the lab and three
seconds for OAuth connections and reads. These are per-operation limits.
