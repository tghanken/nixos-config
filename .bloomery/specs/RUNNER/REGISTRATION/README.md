---
id: REGISTRATION
name: Runner Registration
tagline: Register one ephemeral runner set per GitHub owner container.
description: |
  The registration feature turns runner declarations into one NixOS
  container per GitHub owner, each running ephemeral GitHub Actions runner
  services authenticated with a dedicated agenix token.
---

# Runner Registration

Declarations live in `services.github-runner-containers.runners` on the
host; each entry names an owner and optionally a repository. Runners are
grouped by owner into containers, and each container gets its own PAT so
tokens are not shared across personal and organization boundaries.

## Design documents

- [Container layout](design/registration.md)

## Requirements

- [Container contract requirements](requirements/CONTAINERS.toml)
