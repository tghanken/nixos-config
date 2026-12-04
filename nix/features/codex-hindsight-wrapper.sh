#!/bin/sh
# OpenRig launch_wrapper that gives a Codex seat its own Hindsight bank.
#
# Install it on the daemon's PATH (OpenRig accepts only an absolute path or a bare
# command name), then set `launch_wrapper: ["codex-hindsight-wrapper"]` on the
# members that should have it. OpenRig refuses to launch a seat whose wrapper is
# missing, so install it before adding the field. The wrapper is carried across
# runtime switches; anything other than Codex passes through unchanged.
#
# The bank follows seat-banks.json: actionable-<rig>-<pod>-<member>, from the seat
# address OpenRig sets in OPENRIG_SESSION_NAME (<pod>-<member>@<rig>).
child="$1"
shift
case "${child##*/}" in
codex)
  session="${OPENRIG_SESSION_NAME:?OPENRIG_SESSION_NAME is not set}"
  rig="${session#*@}"
  seat="${session%@*}"
  url="${HINDSIGHT_ENDPOINT:-http://127.0.0.1:8888}/mcp/actionable-${rig}-${seat%%-*}-${seat#*-}/"
  exec "$child" -c "mcp_servers.hindsight.url=\"$url\"" -c 'mcp_servers.hindsight.enabled=true' "$@"
  ;;
*)
  exec "$child" "$@"
  ;;
esac
