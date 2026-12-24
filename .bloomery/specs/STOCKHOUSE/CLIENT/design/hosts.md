# Host configuration

Both host roles import the Stockhouse client through the core modules.
Each host trusts the tenant and cache signers, uses sealed device credentials
and keeps direct access to public caches. Only Hercules publishes builds
through the server backend. Bloomery submits outputs explicitly as the
interactive user via `stockhouse push --stdin`.

See [sign-in and fallback](../../../../../nix/services/stockhouse.md).

## Local route

Hercules runs the guest that serves the private cache, so it can reach it over
the host bridge instead of through the public edge. The guest's firewall rules
on Hercules admit connections to its declared ports from the `stockhouse` user
only, and the replies. Nothing is declared until the guest serves the route.

The guest's certificate comes from its own private authority. Declaring the
cache name for the guest adds a hosts entry and requires that authority's
public root. Only the Stockhouse proxy, uploader and lease services trust it,
together with the public roots; the system trust store does not change.
Clients keep their URL and verify the certificate for that name. There is no
automatic fallback: removing the name restores the public route.
