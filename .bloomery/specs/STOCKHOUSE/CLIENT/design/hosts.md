# Host configuration

Both host roles import the Stockhouse client through the core modules.
Each host trusts the tenant and cache signers, uses sealed device credentials
and keeps direct access to public caches. Only Hercules publishes builds
through the server backend. Bloomery submits outputs explicitly as the
interactive user via `stockhouse push --stdin`.

See [sign-in and fallback](../../../../../nix/services/stockhouse.md).
