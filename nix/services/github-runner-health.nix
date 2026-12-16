# Builds the per-owner-container GitHub runner health check script.
#
# Extracted from github-runner.nix so the flake check can run
# github-runner-health-test.sh against the exact production script without
# evaluating a full NixOS configuration. See .bloomery/specs/RUNNER/HEALTH.
{
  pkgs,
  windowSec,
  cooldownSec,
}:
pkgs.writeShellApplication {
  name = "github-runner-health";
  runtimeInputs = [pkgs.systemd pkgs.util-linux pkgs.gawk pkgs.coreutils];
  text = ''
    container=$1
    shift
    : "''${1:?expected runner units}"
    window=${toString windowSec}
    stamp="$STATE_DIRECTORY/last-restart"

    decide() {
      local leader units
      # machined knows the leader even when systemctl -M cannot reach the bus.
      if ! leader=$(machinectl show "$container" -p Leader --value) || [[ ! $leader =~ ^[1-9][0-9]*$ ]]; then
        echo "suppressed - query failed - cannot determine container leader"
        return
      fi
      if ! units=$(nsenter --target "$leader" --all -- systemctl show "$@" --all \
        -p Id,LoadState,ActiveState,ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic,NRestarts,Result); then
        echo "suppressed - query failed - cannot read runner units"
        return
      fi

      # Both clocks are monotonic. NRestarts alone includes old and successful jobs.
      awk -v names="$*" -v cutoff="$(( (BASH_MONOSECONDS - window) * 1000000 ))" '
        BEGIN {
          RS = ""; FS = "\n"; allDown = 1
          expected = split(names, ids, " ")
          for (i in ids) wanted[ids[i]] = 1
          split("Id LoadState ActiveState Result ActiveEnterTimestampMonotonic InactiveExitTimestampMonotonic NRestarts", fields, " ")
        }
        {
          delete p
          for (i = 1; i <= NF; i++) {
            split($i, pair, "=")
            p[pair[1]] = pair[2]
          }
          id = p["Id"]
          if (!id) reason = "missing field Id on unit #" NR
          else if (!(id in wanted)) reason = "unexpected unit " id
          else if (id in starts) reason = "duplicate unit " id
          else {
            for (i in fields) {
              field = fields[i]
              if (p[field] == "") reason = "missing field " field " on unit " id
              else if (field ~ /Monotonic$|^NRestarts$/ && p[field] !~ /^[0-9]+$/)
                reason = "invalid field " field " on unit " id
            }
            if (!reason && p["LoadState"] != "loaded") reason = "unit " id " is " p["LoadState"]
          }
          state = p["ActiveState"]
          entered = p["ActiveEnterTimestampMonotonic"]
          starts[id] = started = p["InactiveExitTimestampMonotonic"]
          retries = p["NRestarts"]
          if (state == "active") {
            active = 1
            if (entered > 0 && entered <= cutoff) stable = 1
          }
          if (state != "failed" && state != "activating") allDown = 0
          if (state == "failed" || p["Result"] != "success") failure = 1
          if (retries > 0 && started > 0 && started >= cutoff) recent = 1
        }
        END {
          if (NR != expected) { print "suppressed - unit count " NR " != expected " expected; exit }
          if (reason) { print "suppressed - " reason; exit }
          if (stable || (!allDown && !recent)) print "healthy"
          else if (active) print "listening"
          else if (allDown && !failure) print "starting"
          else print "unhealthy"
          for (id in starts) print id, starts[id]
        }
      ' <<< "$units"
    }

    # A young listener can already be working. Wait for it to exit or mature.
    # One new start per unit is normal after an ephemeral job. Count changes
    # by unit ID, regardless of query order, and let any stable peer veto
    # recovery through the final sample.
    declare -A previous=() changes=()
    looping=0
    deadline=$((BASH_MONOSECONDS + window))
    while true; do
      sample=$(decide "$@")
      {
        read -r decision
        while read -r id started; do
          lastStart=''${previous[$id]:-0}
          if (( started > lastStart )); then
            if (( lastStart > 0 )); then
              changes[$id]=$(( ''${changes[$id]:-0} + 1 ))
              if (( changes[$id] >= 2 )); then looping=1; fi
            fi
            previous[$id]=$started
          fi
        done
      } <<< "$sample"
      case "$decision" in
        "suppressed - "*)
          echo "<4>$container $decision" >&2
          exit 0
          ;;
        healthy) echo "$container healthy"; exit 0 ;;
        unhealthy) break ;;
        listening|starting)
          if (( BASH_MONOSECONDS >= deadline )); then
            if [[ "$decision" == starting ]] || (( looping )); then break; fi
            echo "$container suppressed - active listener"
            exit 0
          fi
          sleep 10
          ;;
        *) echo "Unexpected health decision: $decision" >&2; exit 2 ;;
      esac
    done

    if [[ -e "$stamp" ]]; then
      last=$(stat -c %Y "$stamp")
      if (( EPOCHSECONDS - last < ${toString cooldownSec} )); then
        echo "$container suppressed - restart cooldown"
        exit 0
      fi
    fi
    touch "$stamp"
    echo "$container restarting - runner units unhealthy"
    systemctl try-restart "container@$container.service"
  '';
}
