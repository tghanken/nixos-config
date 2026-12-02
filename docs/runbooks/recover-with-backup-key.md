# Recover fleet access with the Bitwarden backup key

Use this runbook when neither master YubiKey is available (both lost or broken), or when you
are starting from a brand-new machine that has never run this fleet. It gets you from "I have
my Bitwarden login" to "I can rekey secrets and reimage or deploy any host".

## How the keys fit together

| Key                                            | Where it lives                             | Can decrypt                        |
| ---------------------------------------------- | ------------------------------------------ | ---------------------------------- |
| Master YubiKey 5 NFC (serial 20572006)         | the YubiKey, PIV slot 1                    | every master-encrypted file        |
| Master YubiKey 5C NFC (serial 19325438)        | the YubiKey, PIV slot 1                    | every master-encrypted file        |
| Offline backup key (`age1uedls5…`)             | Bitwarden secure note, nowhere else        | every master-encrypted file        |
| Host SSH key (`/etc/ssh/ssh_host_ed25519_key`) | each host, `/persist/host`                 | that host's rekeyed secrets only   |
| Per-host user SSH key                          | `nix/hosts/<host>/user-ssh/id_ed25519.age` | nothing; SSH and GitHub login only |

"Master-encrypted files" are everything under `nix/core/secrets/secret_files/`, each host's
`nix/hosts/<host>/key.age`, and `nix/hosts/<host>/syncthing/key.age`. Their recipients are
listed in `nix/users/tghanken.master-recipients`. Hosts never see the master keys: agenix-rekey
re-encrypts each secret to the host's SSH key under `nix/core/secrets/rekeyed/<host>/`.

The tooling (`just rekey-secrets`, `just edit-secret`, `just reimage`) decrypts with:

1. `$AGE_MASTER_IDENTITY`, if set: a file holding the backup key, then
2. any connected master YubiKey (needs `pcscd` and `age-plugin-yubikey`).

## 1. Get a working machine

Any Linux machine with Nix (flakes enabled) works. A NixOS installer USB is fine. You need
`git` and network access to GitHub.

```bash
git clone https://github.com/tghanken/nixos-config.git
cd nixos-config
```

The repository is public, so the HTTPS clone needs no credentials. To push, log in with
`gh auth login` (browser flow) until the machine has its own SSH key (step 5).

## 2. Load the backup key from Bitwarden

Find the Bitwarden secure note holding the NixOS master backup age key (it contains a line
starting with `AGE-SECRET-KEY-1…` and the public key `age1uedls5…`). Copy it into a file that
only you can read, outside the repo:

```bash
umask 077
mkdir -p ~/.config/age
$EDITOR ~/.config/age/master-backup.txt    # paste the note, save
export AGE_MASTER_IDENTITY=~/.config/age/master-backup.txt
```

Check it is the right key. The output must match the last recipient in
`nix/users/tghanken.master-recipients`:

```bash
nix shell nixpkgs#rage -c rage-keygen -y "$AGE_MASTER_IDENTITY"
grep '^age1' nix/users/tghanken.master-recipients | tail -n1
```

## 3. Confirm you can decrypt

```bash
nix run .#rekey-secrets -- --check-only
```

Every host should report `[OK] <host>: key.age matches key.pub`.

## 4. Do the work you came for

Keep `AGE_MASTER_IDENTITY` exported in the shell for all of these.

- **Rekey after changing a secret or adding a host:** `just rekey-secrets`
- **Edit a secret:** `just edit-secret <name>`
- **Reimage a host** (from a machine on the same LAN as the target, using its LAN IP):
  `just reimage <host> root@<lan-ip>`. This decrypts the host's SSH identity and the restic
  credentials, restores `/persist/host` and `/persist/user` from the latest restic snapshots,
  and installs.
- **Deploy:** `just deploy <host>` needs SSH access to the host. If no per-host user key you
  hold is authorized yet, first do step 5, then deploy from the installer or the host itself
  with `sudo nixos-rebuild switch --flake .#<host>`.

The tooling copies the backup key into `~/.cache/agenix-rekey/backup.identity` only while a
command runs, and puts a throwaway key back there when it finishes.

## 5. Give the new machine its own login key (if it will stay in the fleet)

If the machine you are on will become a fleet host, give it a per-host user key so you can SSH
and push from it without the backup key:

```bash
host=<new-host-name>
mkdir -p nix/hosts/$host/user-ssh
tmp=$(mktemp -d)
ssh-keygen -t ed25519 -N "" -C "tghanken@$host" -f $tmp/k
nix shell nixpkgs#rage nixpkgs#age-plugin-yubikey -c \
  rage -e -R <(grep '^age1' nix/users/tghanken.master-recipients) -o nix/hosts/$host/user-ssh/id_ed25519.age $tmp/k
cp $tmp/k.pub nix/hosts/$host/user-ssh/id_ed25519.pub
cat $tmp/k.pub >> nix/users/tghanken.keys
rm -rf $tmp
just rekey-secrets
```

Then add the public key to GitHub (`gh ssh-key add nix/hosts/$host/user-ssh/id_ed25519.pub`).

## 6. Replace a lost YubiKey

Do this as soon as possible: until then the backup key in Bitwarden is one of only two ways in.

1. On a machine with `pcscd` running (any workstation in this fleet), plug in the new YubiKey
   and generate an identity:

   ```bash
   age-plugin-yubikey --generate --name tghanken-master-<model> \
     --pin-policy once --touch-policy cached > nix/users/master-identities/yubikey-<model>.pub
   ```

2. Edit `nix/users/tghanken.master-recipients`: add the new `age1yubikey1…` recipient (it is
   in the `Recipient:` comment of the new file) and delete the lost key's line. Delete the lost
   key's `.pub` file from `nix/users/master-identities/`.
3. Re-encrypt every master-encrypted file to the new recipient set, decrypting with the backup
   key (or the remaining YubiKey):

   ```bash
   R=$(grep '^age1' nix/users/tghanken.master-recipients | sed 's/^/-r /' | tr '\n' ' ')
   tmp=$(mktemp -d); chmod 700 $tmp
   for f in $(find nix -name '*.age' -not -path 'nix/core/secrets/rekeyed/*'); do
     nix shell nixpkgs#rage nixpkgs#age-plugin-yubikey -c sh -c \
       "rage -d -i \"$AGE_MASTER_IDENTITY\" -o $tmp/p '$f' && rage -e $R -o $tmp/n $tmp/p && cp $tmp/n '$f'"
   done
   rm -rf $tmp
   ```

4. `just rekey-secrets`, then commit and open a pull request. Every host picks up the change at
   its next deploy.

## 7. Replace the backup key (if Bitwarden may be compromised)

Generate a new key with `rage-keygen -o new-backup.txt`, store it in Bitwarden as a new secure
note, replace the last line of `nix/users/tghanken.master-recipients` with its public key, and
re-encrypt as in step 6.3 (decrypting with a YubiKey). Delete the old note and the local file.

## 8. Clean up

```bash
shred -u ~/.config/age/master-backup.txt
unset AGE_MASTER_IDENTITY
```

Never commit the backup key, never copy it to a fleet host's persistent storage, and never add
it to agenix: a host that can decrypt it can decrypt every secret in the fleet.
