# Billet coverage and gaps

The [pinned NixOS renderer](https://github.com/actionable-work/billet/blob/a189a8398b3b1858646148e0bb9565a876670a6a/lib/nixos.nix)
exports a host module and a capability report. Its validation check hashes
the manifest. To check actual files, `nix/checks/billet.test.nix` imports the
three process definitions into an isolated NixOS evaluation and reads each
generated unit derivation. No service starts. The fixture uses Billet's
shared nobody account and finite resource limits only for rendering.

The check reads the native service files independently of the Billet
renderer. It encodes each native literal command in Billet syntax and
compares the entire ExecStart line, including store paths. The backup
fixture enables the otherwise unused wrapper to exercise the nixpkgs
server option. See [Billet services](../../../../../docs/billet.md) for
the validation checks and numbered gaps that prevent host activation.
