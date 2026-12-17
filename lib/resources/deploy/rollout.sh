#!/usr/bin/env bash
# Swaps one compose service to a new version without dropping a request, or puts things right after a swap that
# failed or was cut off. It never removes a copy of the service before another copy is healthy.
# Run it in the deploy folder.
#
# Needs ACTION (swap or undo), SERVICE and HEALTH_URL, and COMMIT for a swap.
# RESOLVE (host:port:address, passed to curl --resolve) and START_SECONDS (120) are optional.
#
# Exits 0 when it worked or had nothing to do, 1 when a swap failed and was undone, and 2 when it stopped and a
# person must look.
set -euo pipefail

# The library sends this script on standard input (bash -s). Every function is read before main runs on the last
# line, and every command gets /dev/null as its input, so no command can swallow the rest of the script.

state_file=.rollout-state
lock_file=.rollout-lock

# Prints healthy, unhealthy or starting for a running copy, stopped for a stopped one, and gone when it is removed.
health() {
  local container="$1"
  docker inspect --format '{{if .State.Running}}{{.State.Health.Status}}{{else}}stopped{{end}}' "$container" \
    2>/dev/null </dev/null || echo gone
}

copies() {
  docker compose ps --all --quiet "$SERVICE" </dev/null
}

count_copies() {
  copies | wc -w
}

wait_for_health() {
  local container="$1" wanted="$2" seconds="$3"
  local try current
  for try in $(seq "$seconds"); do
    current="$(health "$container")"
    if [ "$current" = "$wanted" ]; then
      return 0
    fi
    if [ $((try % 15)) -eq 0 ]; then
      echo "Waiting for ${container:0:12}: $current"
    fi
    sleep 1
  done
  return 1
}

# Creates /tmp/drain in the copy. Its health check then fails, and Traefik stops sending it visitors when Docker
# reports it unhealthy. The copy keeps running.
drain() {
  local container="$1"
  if [ "$(health "$container")" != healthy ]; then
    return 0
  fi
  docker exec "$container" touch /tmp/drain </dev/null
  if ! wait_for_health "$container" unhealthy 60; then
    echo "The copy did not drain."
    return 1
  fi
  # Traefik needs a moment to act on the health event.
  sleep 3
}

remove() {
  local container="$1"
  docker stop --time 30 "$container" >/dev/null </dev/null && docker rm "$container" >/dev/null </dev/null
}

# Passes when the public address gives the commit ten times in a row, within 60 tries.
public_check() {
  local expected_sha="$1"
  local resolve_flags=()
  if [ -n "${RESOLVE:-}" ]; then
    resolve_flags=(--resolve "$RESOLVE")
  fi

  local good=0
  for _ in $(seq 60); do
    if curl --silent --fail --max-time 5 "${resolve_flags[@]}" "$HEALTH_URL" </dev/null | grep -q "\"gitSHA\":\"$expected_sha\""; then
      good=$((good + 1))
    else
      good=0
    fi
    if [ "$good" -eq 10 ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

undo() {
  local all old="" new=""
  all="$(copies)"
  if [ "$(wc -w <<<"$all")" -le 1 ]; then
    echo "One copy is there, so there is nothing to undo."
    rm -f "$state_file"
    return 0
  fi

  if [ -f "$state_file" ]; then
    read -r old new <"$state_file"
  fi
  if [ -z "$new" ] || ! grep -qx "$old" <<<"$all" || ! grep -qx "$new" <<<"$all"; then
    echo "NEEDS A PERSON: there are several copies and no record of which is old. All are left running." >&2
    return 2
  fi

  docker exec "$old" rm -f /tmp/drain </dev/null || true
  if ! wait_for_health "$old" healthy 60; then
    echo "NEEDS A PERSON: the old copy did not come back. Both are left running." >&2
    return 2
  fi
  sleep 3

  if ! drain "$new"; then
    echo "NEEDS A PERSON: the new copy did not drain. Both are left running." >&2
    return 2
  fi
  if ! remove "$new"; then
    echo "NEEDS A PERSON: the new copy could not be removed. The old copy takes the visitors." >&2
    return 2
  fi
  rm -f "$state_file"
  echo "UNDONE: the old copy serves alone."
}

fail_swap() {
  local reason="$1"
  echo "FAILED: $reason"
  if ! undo; then
    exit 2
  fi
  exit 1
}

swap() {
  local old new
  if [ "$(count_copies)" -ne 1 ]; then
    echo "Expected one copy. Run the undo first."
    exit 2
  fi
  old="$(copies)"
  if [ "$(health "$old")" != healthy ]; then
    echo "The running copy is not healthy."
    exit 2
  fi

  local started=true
  docker compose up --detach --no-deps --no-recreate --scale "$SERVICE=2" "$SERVICE" </dev/null 2>&1 || started=false
  new="$(copies | grep -vx "$old" || true)"
  if [ -z "$new" ]; then
    echo "FAILED: no new copy was made."
    exit 1
  fi
  # The undo reads this to tell the copies apart.
  echo "$old $new" >"$state_file"

  if [ "$started" = false ]; then
    fail_swap "the new copy did not start"
  fi
  if ! wait_for_health "$new" healthy "${START_SECONDS:-120}"; then
    fail_swap "the new copy never became healthy"
  fi
  sleep 3
  if ! drain "$old"; then
    fail_swap "the old copy did not drain"
  fi
  if ! public_check "$COMMIT"; then
    fail_swap "the new copy failed the public check"
  fi

  remove "$old"
  rm -f "$state_file"
  echo "OK: $COMMIT serves alone."
}

main() {
  : "${ACTION:?ACTION is not set}"
  : "${SERVICE:?SERVICE is not set}"
  : "${HEALTH_URL:?HEALTH_URL is not set}"

  # One run at a time. An undo waits for a swap that is still going after its connection dropped.
  exec 9>"$lock_file"
  flock --wait 300 9

  case "$ACTION" in
    swap)
      : "${COMMIT:?COMMIT is not set}"
      swap
      ;;
    undo)
      undo
      ;;
    *)
      echo "ACTION must be swap or undo." >&2
      exit 2
      ;;
  esac
}

main
