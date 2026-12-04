---
name: hindsight-memory
description: Recall earlier work and retain verified findings in the current OpenRig seat's Hindsight memory bank. Use when a task depends on prior sessions or yields knowledge a successor in this seat will need.
---

# Hindsight memory

Use the bank your `hindsight` MCP server is configured for:

- An HTTP server whose URL is `http://127.0.0.1:8888/mcp/<bank>/` uses the bank in its last path segment. Seats that a rig spec gives a named bank are configured this way.
- The `openrig-hindsight` stdio proxy, whose only argument is `http://127.0.0.1:8888/mcp/`, uses the bank named by `OPENRIG_NODE_ID`.

The bank belongs to the seat, not the runtime or the session: it persists when the session restarts, a successor takes over the seat, or the seat switches between Claude Code and Codex. Hindsight creates a bank on its first write.

Include the project or repository name in queries and retained entries so results are easy to identify. Verify recalled findings against the current task before relying on them. Retain concise decisions, verified results, and lessons that will matter in later sessions. Keep secrets and raw transcripts out of the bank.

Use the Hindsight `recall` and `retain` MCP tools. Do not call destructive tools such as `delete_bank` or `clear_memories` unless the person asked for it.

If no Hindsight MCP tool is registered, the seat has no bank configured: say so and skip memory operations. Do not guess a bank: a seat with a named bank must not fall back to the `OPENRIG_NODE_ID` bank, and no seat may use another seat's bank. If you know your seat's own bank, it is also reachable over HTTP. Pass valid JSON and use `curl --fail-with-body` so API errors remain visible.

```bash
bank="your-seat-bank"  # replace with this seat's own bank, never another seat's
base="http://127.0.0.1:8888/v1/default/banks/$bank/memories"
curl --fail-with-body --silent --show-error \
  --json '{"query":"nixos-config Hindsight backup and recovery decisions"}' \
  "$base/recall"
curl --fail-with-body --silent --show-error \
  --json '{"items":[{"content":"nixos-config: Hindsight backups stream a database export into Restic."}]}' \
  "$base"
```
