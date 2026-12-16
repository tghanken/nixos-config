---
id: RUNNER
name: GitHub Runners
tagline: Self-hosted GitHub Actions runners in per-owner NixOS containers.
description: |
  The runner area owns the self-hosted GitHub Actions runner service: one
  NixOS container per GitHub owner, dedicated agenix tokens per owner, and
  the health checker that watches runner units and recovers unhealthy
  containers.
---

# GitHub Runners

Runners run in per-owner containers on the hosts that declare
`services.github-runner-containers`. See `nix/services/github-runner.nix`
for the module and `nix/services/github-runner.md` for the operations docs.

## Features

- [Health](HEALTH/README.md)
- [Registration](REGISTRATION/README.md)
