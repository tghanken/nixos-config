---
name: hindsight-memory
description: Recall earlier work and retain verified findings in the current OpenRig seat's Hindsight memory bank. Use when a task depends on prior sessions or yields knowledge a successor in this seat will need.
---

# Hindsight memory

Use the bank named by `OPENRIG_NODE_ID`. This ID belongs to the seat and persists when its session restarts or a successor takes over the same seat. Hindsight creates the bank on its first write. If the seat ID is missing, skip memory operations.

Include the project or repository name in queries and retained entries so results are easy to identify. Verify recalled findings against the current task before relying on them. Retain concise decisions, verified results, and lessons that will matter in later sessions. Keep secrets and raw transcripts out of the bank.

Use the Hindsight `recall` and `retain` MCP tools when available. Otherwise call the same bank over HTTP. Pass valid JSON and use `curl --fail-with-body` so API errors remain visible.

```bash
: "${OPENRIG_NODE_ID:?Run this from an OpenRig seat}"
base="http://127.0.0.1:8888/v1/default/banks/$OPENRIG_NODE_ID/memories"
curl --fail-with-body --silent --show-error \
  --json '{"query":"nixos-config Hindsight backup and recovery decisions"}' \
  "$base/recall"
curl --fail-with-body --silent --show-error \
  --json '{"items":[{"content":"nixos-config: Hindsight backups stream a database export into Restic."}]}' \
  "$base"
```
