#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  export APP_NAME="recipes-production"
  export DATABASE_SERVICE="db"
  export RUNNING_SERVICES="db app"

  # Stand-ins for docker and bur. docker lists RUNNING_SERVICES, and bur records its arguments.
  stub_dir="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub_dir"
  cat >"$stub_dir/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' $RUNNING_SERVICES
STUB
  cat >"$stub_dir/bur" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$BATS_TEST_TMPDIR/bur-args"
exit "${BUR_EXIT_CODE:-0}"
STUB
  chmod +x "$stub_dir/docker" "$stub_dir/bur"
  PATH="$stub_dir:$PATH"
}

@test "backs up the app when its database is running" {
  run --separate-stderr bash lib/resources/deploy/backup-with-bur.sh

  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/bur-args")" = "$(printf '%s\n' backup --only recipes-production)" ]
}

@test "skips the backup when the database isn't running yet" {
  export RUNNING_SERVICES=""

  run --separate-stderr bash lib/resources/deploy/backup-with-bur.sh

  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/bur-args" ]
}

@test "fails when bur fails" {
  export BUR_EXIT_CODE=1

  run --separate-stderr bash lib/resources/deploy/backup-with-bur.sh

  [ "$status" -ne 0 ]
}
