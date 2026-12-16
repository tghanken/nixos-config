#!/usr/bin/env bash
# Pass the built github-runner-health executable (default 300-second window).
set -euo pipefail
check=${1:?expected path to github-runner-health}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

sleep() {
  ((BASH_MONOSECONDS += $1))
  ((BASH_MONOSECONDS <= 1300))
}

unit() {
  cat <<UNIT
Id=github-runner-$1.service
ActiveState=${3:-active}
ActiveEnterTimestampMonotonic=${2}000000
InactiveExitTimestampMonotonic=${2}000000
NRestarts=7
Result=${4:-success}

UNIT
}

systemctl() {
  if [[ $1 == try-restart ]]; then
    echo "$*" >>"$STATE_DIRECTORY/calls"
    return
  fi
  local elapsed=$((BASH_MONOSECONDS - 1000))
  local latest=$((990 + elapsed / 60 * 60))
  case "$scenario" in
  loop | cooldown) unit a "$latest" ;;
  single)
    if ((elapsed < 60)); then
      unit a 990
    elif ((elapsed < 120)); then
      unit a 990 activating
    else
      unit a 1120
    fi
    ;;
  long) unit a 990 ;;
  failed) unit a 990 failed exit-code ;;
  stable-peer)
    unit a "$latest"
    unit b 1000
    ;;
  separate)
    unit a "$((990 + (elapsed >= 60) * 70))"
    unit b "$((995 + (elapsed >= 120) * 125))"
    ;;
  esac
}

simulate() (
  scenario=$1
  STATE_DIRECTORY=$tmp/$scenario
  mkdir "$STATE_DIRECTORY"
  unset BASH_MONOSECONDS
  BASH_MONOSECONDS=1000
  if [[ $scenario == cooldown ]]; then touch "$STATE_DIRECTORY/last-restart"; fi
  # shellcheck disable=SC1090
  source "$check" test "${2:-1}"
)

run_case() {
  local output calls=$tmp/$1/calls
  output=$(simulate "$1" "${3:-1}")
  echo "$1 - $output"
  [[ $output == "test $2" ]]
  if [[ $2 == restarting* ]]; then
    [[ $(<"$calls") == "try-restart container@test.service" ]]
  else
    [[ ! -e $calls ]]
  fi
}

run_case loop 'restarting - runner units unhealthy'
run_case single 'suppressed - active listener'
run_case long healthy
run_case failed 'restarting - runner units unhealthy'
run_case cooldown 'suppressed - restart cooldown'
run_case stable-peer healthy 2
run_case separate 'suppressed - active listener' 2
