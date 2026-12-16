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
LoadState=loaded
ActiveState=${3:-active}
ActiveEnterTimestampMonotonic=${2}000000
InactiveExitTimestampMonotonic=${2}000000
NRestarts=7
Result=${4:-success}

UNIT
}

machinectl() {
  [[ $* == 'show test -p Leader --value' ]] || return 1
  if [[ $scenario == leader ]]; then
    echo 0
    return
  fi
  echo 1234
}

nsenter() {
  [[ $* == "--target 1234 --all -- systemctl show ${services[*]} --all -p Id,LoadState,ActiveState,ActiveEnterTimestampMonotonic,InactiveExitTimestampMonotonic,NRestarts,Result" ]] || return 1
  shift 4
  inside_container=1 "$@"
}

systemctl() {
  if [[ $1 == try-restart ]]; then
    echo "$*" >>"$STATE_DIRECTORY/calls"
    return
  fi
  [[ ${inside_container:-0} == 1 ]] || return 1
  local elapsed=$((BASH_MONOSECONDS - 1000))
  local latest=$((990 + elapsed / 60 * 60))
  case "$scenario" in
  query)
    echo "cannot connect to socket" >&2
    return 1
    ;;
  absent) unit a 990 | sed 's/LoadState=loaded/LoadState=not-found/' ;;
  helper) unit helper 990 failed exit-code ;;
  mismatch) unit a 990 failed exit-code ;;
  missing) unit a 990 failed exit-code | grep -v '^Result=' ;;
  eight)
    local index
    for index in {01..08}; do unit "test-org-$index" 600; done
    ;;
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
  services=(github-runner-a.service)
  case "$2" in
  2) services+=(github-runner-b.service) ;;
  8) services=(github-runner-test-org-{01..08}.service) ;;
  esac
  # shellcheck disable=SC1090
  source "$check" test "${services[@]}"
)

run_case() {
  local output calls=$tmp/$1/calls
  output=$(simulate "$1" "${3:-1}" 2>"$tmp/$1.err")
  echo "$1 - ${output:-$(<"$tmp/$1.err")}"
  if [[ $2 == '<4>'* ]]; then
    [[ -z $output && $(<"$tmp/$1.err") == "${4:-}$2" ]]
  else
    [[ $output == "test $2" && ! -s $tmp/$1.err ]]
  fi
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
run_case query '<4>test suppressed - query failed - cannot read runner units' 1 $'cannot connect to socket\n'
run_case mismatch '<4>test suppressed - unit count 1 != expected 2' 2
run_case missing '<4>test suppressed - missing field Result on unit github-runner-a.service'
run_case leader '<4>test suppressed - query failed - cannot determine container leader'
run_case absent '<4>test suppressed - unit github-runner-a.service is not-found'
run_case helper '<4>test suppressed - unexpected unit github-runner-helper.service'
run_case eight healthy 8
