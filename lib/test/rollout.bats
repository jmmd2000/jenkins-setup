#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  cd "$BATS_TEST_TMPDIR" || exit 1
  script="$BATS_TEST_DIRNAME/../resources/deploy/rollout.sh"
  export SERVICE="app"
  export HEALTH_URL="https://example.com/health"
  export RESOLVE="example.com:443:127.0.0.1"
  export COMMIT="abc1234"
  export ACTION="swap"

  # Each line of the containers file is a copy of the service and its health. The run starts with one healthy copy.
  echo "old healthy" >containers

  # A stand-in for docker that keeps the copies in the containers file and records every call. Like the real
  # docker compose exec, it reads all of standard input.
  # A new copy starts as NEW_HEALTH. UP_FAILS makes compose up fail after it makes the copy. DRAIN_STUCK keeps
  # a drained copy healthy. OLD_STUCK keeps the old copy unhealthy after its drain is taken away.
  mkdir bin
  cat >bin/docker <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
echo "docker $*" >>"$BATS_TEST_TMPDIR/calls"
containers="$BATS_TEST_TMPDIR/containers"

set_health() {
  sed -i "s/^$1 .*/$1 $2/" "$containers"
}

case "$1 $2" in
  "compose ps")
    cut -d " " -f 1 "$containers"
    ;;
  "compose up")
    echo "new ${NEW_HEALTH:-healthy}" >>"$containers"
    [ -z "${UP_FAILS:-}" ]
    ;;
  "inspect --format")
    health="$(awk -v id="${*: -1}" '$1 == id { print $2 }' "$containers")"
    [ -n "$health" ] && echo "$health"
    ;;
  "exec "*)
    if [ "$3" = touch ] && [ -z "${DRAIN_STUCK:-}" ]; then
      set_health "$2" unhealthy
    fi
    if [ "$3" = rm ] && ! { [ "$2" = old ] && [ -n "${OLD_STUCK:-}" ]; }; then
      set_health "$2" healthy
    fi
    ;;
  "stop "*)
    set_health "${*: -1}" stopped
    ;;
  "rm "*)
    sed -i "/^$2 /d" "$containers"
    ;;
esac
STUB

  # A stand-in for curl that answers with the commit in PUBLIC_SHA.
  cat >bin/curl <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
echo "curl $*" >>"$BATS_TEST_TMPDIR/calls"
echo "{\"status\":\"ok\",\"gitSHA\":\"${PUBLIC_SHA:-abc1234}\"}"
STUB

  # The bats image has the BusyBox flock, which has no --wait. This one drops it and waits as long as it takes.
  cat >bin/flock <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --wait ]; then
  shift 2
fi
exec /usr/bin/flock "$@"
STUB

  # The waits in the script count tries, so sleep does nothing here.
  printf '#!/usr/bin/env bash\n' >bin/sleep
  chmod +x bin/docker bin/curl bin/flock bin/sleep
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "swaps to a healthy new copy, draining the old one before it stops" {
  run bash "$script"

  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: abc1234 serves alone."* ]]
  [ "$(cat containers)" = "new healthy" ]
  [ ! -e .rollout-state ]
  drain_line="$(grep -n "docker exec old touch /tmp/drain" calls | cut -d: -f1)"
  stop_line="$(grep -n "docker stop --time 30 old" calls | cut -d: -f1)"
  [ "$drain_line" -lt "$stop_line" ]
  grep -q -- "--resolve example.com:443:127.0.0.1 https://example.com/health" calls
}

@test "still swaps when sent on standard input, as the library runs it" {
  run bash -s <"$script"

  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: abc1234 serves alone."* ]]
  [ "$(cat containers)" = "new healthy" ]
}

@test "removes a new copy that never becomes healthy, and never drains the old one" {
  run env NEW_HEALTH=starting bash "$script"

  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: the new copy never became healthy"* ]]
  [[ "$output" == *"UNDONE"* ]]
  [ "$(cat containers)" = "old healthy" ]
  [ "$(grep -c "docker exec old touch" calls)" -eq 0 ]
}

@test "prints progress every 15 tries while the new copy is not healthy, then fails and undoes" {
  run env NEW_HEALTH=starting START_SECONDS=45 bash "$script"

  [ "$status" -eq 1 ]
  [ "$(grep -c "^Waiting for new: starting$" <<<"$output")" -eq 3 ]
  last_progress_line="$(grep -n "^Waiting for new" <<<"$output" | tail -n 1 | cut -d: -f1)"
  failed_line="$(grep -n "^FAILED: the new copy never became healthy" <<<"$output" | cut -d: -f1)"
  undone_line="$(grep -n "^UNDONE: the old copy serves alone." <<<"$output" | cut -d: -f1)"
  [ "$last_progress_line" -lt "$failed_line" ]
  [ "$failed_line" -lt "$undone_line" ]
}

@test "removes a new copy that compose could not start" {
  run env UP_FAILS=1 NEW_HEALTH=stopped bash "$script"

  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: the new copy did not start"* ]]
  [ "$(cat containers)" = "old healthy" ]
}

@test "brings the old copy back when the new one fails the public check" {
  run env PUBLIC_SHA=other bash "$script"

  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: the new copy failed the public check"* ]]
  [ "$(cat containers)" = "old healthy" ]
  grep -q "docker exec old rm -f /tmp/drain" calls
  [ ! -e .rollout-state ]
}

@test "leaves both copies running when the old one cannot come back" {
  run env PUBLIC_SHA=other OLD_STUCK=1 bash "$script"

  [ "$status" -eq 2 ]
  [[ "$output" == *"NEEDS A PERSON: the old copy did not come back."* ]]
  [ "$(cat containers)" = "$(printf 'old unhealthy\nnew healthy')" ]
  [ "$(grep -c "docker stop" calls)" -eq 0 ]
}

@test "keeps the old copy when it does not drain" {
  run env DRAIN_STUCK=1 bash "$script"

  [ "$status" -eq 2 ]
  [[ "$output" == *"FAILED: the old copy did not drain"* ]]
  grep -q "^old healthy$" containers
  [ "$(grep -c "docker stop --time 30 old" calls)" -eq 0 ]
}

@test "refuses to swap when there are two copies" {
  echo "new healthy" >>containers

  run bash "$script"

  [ "$status" -eq 2 ]
  [ "$(grep -c "docker compose up" calls)" -eq 0 ]
}

@test "refuses to swap when the running copy is not healthy" {
  echo "old unhealthy" >containers

  run bash "$script"

  [ "$status" -eq 2 ]
  [ "$(grep -c "docker compose up" calls)" -eq 0 ]
}

@test "undoes a swap that was cut off after the old copy drained" {
  printf 'old unhealthy\nnew healthy\n' >containers
  echo "old new" >.rollout-state

  run env ACTION=undo bash "$script"

  [ "$status" -eq 0 ]
  [[ "$output" == *"UNDONE: the old copy serves alone."* ]]
  [ "$(cat containers)" = "old healthy" ]
  [ ! -e .rollout-state ]
}

@test "the undo changes nothing when one copy is there" {
  run env ACTION=undo bash "$script"

  [ "$status" -eq 0 ]
  [ "$(cat containers)" = "old healthy" ]
  [ "$(grep -c -e "docker stop" -e "docker exec" calls)" -eq 0 ]
}

@test "the undo leaves every copy running when it has no record of which is old" {
  printf 'old healthy\nnew healthy\n' >containers

  run env ACTION=undo bash "$script"

  [ "$status" -eq 2 ]
  [[ "$output" == *"NEEDS A PERSON"* ]]
  [ "$(wc -l <containers)" -eq 2 ]
  [ "$(grep -c "docker stop" calls)" -eq 0 ]
}

@test "a second run waits for the one that holds the lock" {
  (
    exec 9>.rollout-lock
    flock 9
    /bin/sleep 1
    echo "lock released" >>calls
  ) &
  /bin/sleep 0.3

  run env ACTION=undo bash "$script"
  wait

  [ "$status" -eq 0 ]
  [ "$(head -n 1 calls)" = "lock released" ]
}
