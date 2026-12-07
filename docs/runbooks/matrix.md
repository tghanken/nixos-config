# Matrix Homeserver Runbook (tuwunel)

Declarative Matrix stack in `nix/services/matrix.nix`: a [tuwunel](https://matrix-construct.github.io/tuwunel/)
homeserver (single Rust binary, embedded RocksDB) behind nginx with TLS and
`.well-known` discovery, suitable for Element X (Sliding Sync is built into
modern tuwunel — no separate sliding-sync proxy is needed).

The stack ships **disabled**. Enabling it is a four-step process because it
needs public DNS, a Let's Encrypt-registered email, and an agenix secret.

## 1. DNS

Point these at the host running the stack (or at your Cloudflare tunnel/proxy
in front of it):

| Record              | Value            | Notes                               |
| ------------------- | ---------------- | ----------------------------------- |
| `matrix.<domain>` A | host IP / tunnel | Homeserver + federation             |
| `<domain>` A        | host IP / tunnel | Serves `/.well-known/matrix/*` only |

Federation uses port 443 via `.well-known` (the legacy port 8448 is not used).
If the apex domain is already served elsewhere (e.g. Cloudflare proxy), proxy
`/.well-known/matrix/server` and `/.well-known/matrix/client` through to this
host instead — nginx serves the exact JSON documents itself — and set
`services.matrix.serveWellKnown = false` so this host does not also try to
serve the apex vhost and request a certificate for a domain whose DNS does
not point here.

## 2. Registration token secret

Registration stays closed; accounts are created on demand with a token.

```sh
# The secret file contains the raw token on one line, e.g.:
#   openssl rand -hex 32
just edit-secret matrix_registration_token
just rekey-secrets
```

`just edit-secret` asks for an expiry afterwards: answer `never` (that is
already what `nix/core/secrets/rotation.nix` records). Rotate the token
itself by editing the secret and redeploying: the tuwunel unit has a
`restartTriggers` entry on the rekeyed secret, so the redeploy restarts the
service and the new token takes effect (tuwunel reads the token file only at
startup).

The secret is staged for the tuwunel unit by systemd as a `LoadCredential`
and tuwunel reads it via `registration_token_file` from
`/run/credentials/tuwunel.service/registration-token` — the `DynamicUser`
sandbox never touches `/run/agenix`, and the token never lands in the
world-readable unit environment or the Nix store.

## 3. Enable on a host

In `nix/hosts/<host>/default.nix`:

```nix
imports = [
  ../../roles/server.nix
  ../../services/matrix.nix
];

security.acme.acceptTerms = true; # explicit opt-in to Let's Encrypt's ToS

services.matrix = {
  enable = true;
  serverName = "example.com";   # user IDs become @user:example.com
  acmeEmail = "you@example.com";
  allowRegistration = true;      # token-gated; requires the secret above
  allowFederation = true;        # false for strictly private + bridged
  maxUploadSizeMB = 50;          # MiB
};
```

Then `just deploy <host>`. Verify discovery:

```sh
curl -s https://<domain>/.well-known/matrix/server   # {"m.server":"matrix.<domain>:443"}
curl -s https://<domain>/.well-known/matrix/client   # {"m.homeserver":{"base_url":"https://matrix.<domain>"}}
curl -s https://matrix.<domain>/_matrix/client/versions
```

## 4. Create accounts

> **The first account registered on the server becomes the server admin.**
> Register your own admin account first, before inviting anyone else.

Easiest route: sign up in Element (desktop or web) — choose "create account",
enter `<domain>`, and paste the registration token when prompted; the client
handles the registration session flow for you. The token is whatever you put
in the secret (on the host, root can read it: `sudo cat
/run/agenix/matrix_registration_token`).

Via the API, registration is two-step: the first request without a session
returns a 401 whose body names a `session` parameter; the second request
completes registration with that session:

```sh
BASE=https://matrix.<domain>/_matrix/client/v3
TOKEN=...   # from the secret

# Step 1: get a session (401 response contains "session": "...")
curl -si -X POST $BASE/register -H 'Content-Type: application/json' -d '{}'

# Step 2: register with the session and token (the session ID goes inside
# the auth object, not in the URL)
SESSION=...  # from step 1
curl -s -X POST $BASE/register -H 'Content-Type: application/json' -d "{
  \"username\": \"taylor\",
  \"password\": \"...\",
  \"auth\": {
    \"type\": \"m.login.registration_token\",
    \"token\": \"$TOKEN\",
    \"session\": \"$SESSION\"
  }
}"
```

Matrix has no invite-based account creation: with `allowRegistration =
false`, nobody can register through the client API. The admin is whoever
registered first, so **the first account needs `allowRegistration = true`**
(plus the token secret): register it, then turn registration off again if you
want a closed server. After that, the server admin creates new accounts as one
message in the `#admins:<domain>` room:

```
!admin users create-user <username> [password]
```

Alternatively, turn token registration back on (`allowRegistration = true`
plus the secret) whenever you need to onboard accounts yourself.

## Operations

- **Storage:** the tuwunel unit runs as `DynamicUser` with `StateDirectory`,
  so systemd keeps the RocksDB database in `/var/lib/private/tuwunel` and
  symlinks `/var/lib/tuwunel` to it. The module persists the real path from
  `/persist/host/var/lib/private/tuwunel` (Tier 3: impermanent root rollback
  safe, ZFS-snapshotted). It is excluded from the generic `host-state` Restic
  job and backed up by the dedicated `tuwunel` job below.
- **Backups:** a dedicated `restic-backups-tuwunel` job copies the database
  consistently: it stops tuwunel before the copy and starts it afterwards
  (even if the backup fails), and the live directory is excluded from the
  generic `host-state` job. The homeserver is offline while the job runs, so
  it waits at most 15 minutes for a repository lock (e.g. the primary's
  prune) before giving up; tuwunel is then restarted and the next night
  retries. Run it manually with
  `systemctl start restic-backups-tuwunel.service` (or `restic-tuwunel`).
- **Logs:** `journalctl -u tuwunel -f`.

## Room architecture (post-deploy convention)

| Room tier           | E2EE              | Access                      | Purpose                                        |
| ------------------- | ----------------- | --------------------------- | ---------------------------------------------- |
| Internal work / ops | Enabled (default) | Invite-only (internal team) | Daily engineering, private notes               |
| Bot & agent rooms   | Disabled          | Invite-only + bot users     | CI alerts, webhook relays, OpenRig seat status |
| External support    | Disabled          | Invite-only (token/bridged) | Client/partner channels, no verification pain  |

## Clients

- **Desktop:** `element-desktop` is installed on all workstations
  (`nix/roles/workstation/apps.nix`). Sign in with `<domain>`.
- **Android:** Element X from F-Droid/Play Store; it reads
  `/.well-known/matrix/client` automatically and pushes via Element's Sygnal
  gateway (FCM).
- **Bridges (later):** add `services.mautrix-slack` / `services.mautrix-discord`
  as a separate module piping partner channels into dedicated unencrypted
  rooms when partners won't leave Slack/Discord.
