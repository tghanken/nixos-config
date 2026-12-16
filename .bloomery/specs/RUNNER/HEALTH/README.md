---
id: HEALTH
name: Runner Health
tagline: Watch runner units and recover unhealthy owner containers.
description: |
  The health feature samples the runner units inside each owner container
  through the container leader, classifies the container state, and
  restarts the container only when the evidence says the runners are down
  and a restart may help.
---

# Runner Health

A systemd timer runs `github-runner-health` per owner container. The Rust binary
reads unit state with `systemctl show` inside the container's leader
namespace and decides between healthy, listening, starting, unhealthy and
suppressed outcomes, with a restart cooldown.

## Design documents

- [Health decision](design/health-check.md)

## Requirements

- [Decision requirements](requirements/DECISION.toml)
