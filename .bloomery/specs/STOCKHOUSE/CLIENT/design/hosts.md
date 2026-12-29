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

## Shared lab

The ordinary host definitions stay on the pilot. Two explicit Hercules
packages select the organization 1 client. Verification keeps the proxy
manual and turns off upload and lease activity. The shared client resumes
those jobs after acceptance. Both use the existing sealed store, select
the four organization 1 OAuth paths and pin uploads to v2. Neither runs
the upgrade timer that would select the ordinary host again.

Both packages provide a manual browser unit for private visits. It uses the
running lab bridge and replaces only its filter table. Host startup of
the lab service and browser unit shutdown both install the original policy.
An in-guest reboot can leave QEMU running. Close the exception before
rebooting or resetting the guest. The exception belongs to
the desktop UID for the duration of a visit. Name resolution and TLS
verification stay with the browser. See the
[operator steps](../../../../../docs/runbooks/lab.md#shared-lab-client).
