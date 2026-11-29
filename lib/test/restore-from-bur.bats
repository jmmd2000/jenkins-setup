#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  export DEPLOY_ENV="staging"
  export DATABASE_SERVICE="db"
  export SOURCE_APP="album-reviews-production"
  export IDENTITY_FILE="$BATS_TEST_TMPDIR/identity"
  echo "AGE-SECRET-KEY-TEST" >"$IDENTITY_FILE"

  # Stand-ins for docker and bur that record what they were asked to do.
  stub_dir="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub_dir"
  # Like docker compose exec, the stub reads whatever is on standard input.
  cat >"$stub_dir/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$BATS_TEST_TMPDIR/calls"
cat >/dev/null
case "$*" in
  "compose ps --status running --services") printf '%s\n' db api web ;;
  "compose ps --format {{.Name}} db") echo "album-reviews-staging-db-1" ;;
  "compose exec -T db printenv POSTGRES_DB") echo "album-reviews-staging" ;;
esac
STUB
  cat >"$stub_dir/bur" <<'STUB'
#!/usr/bin/env bash
echo "bur $*" >>"$BATS_TEST_TMPDIR/calls"
exit "${BUR_EXIT_CODE:-0}"
STUB
  chmod +x "$stub_dir/docker" "$stub_dir/bur"
  PATH="$stub_dir:$PATH"
}

@test "stops the app, then restores the source's newest backup under this environment's database name" {
  run --separate-stderr bash lib/resources/deploy/restore-from-bur.sh

  [ "$status" -eq 0 ]
  grep -qx "docker compose stop api web" "$BATS_TEST_TMPDIR/calls"
  grep -qx "bur restore album-reviews-production --latest --into album-reviews-staging-db-1 --as album-reviews-staging --yes --no-safety-backup -i $IDENTITY_FILE" "$BATS_TEST_TMPDIR/calls"
}

@test "refuses to restore over production" {
  export DEPLOY_ENV="production"

  run --separate-stderr bash lib/resources/deploy/restore-from-bur.sh

  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/calls" ]
}

@test "deletes the identity file whether the restore works or not" {
  export BUR_EXIT_CODE=1

  run --separate-stderr bash lib/resources/deploy/restore-from-bur.sh

  [ "$status" -ne 0 ]
  [ ! -e "$IDENTITY_FILE" ]
}

@test "still restores when sent on standard input, as the library runs it" {
  run --separate-stderr bash -s <lib/resources/deploy/restore-from-bur.sh

  [ "$status" -eq 0 ]
  grep -q "^bur restore album-reviews-production" "$BATS_TEST_TMPDIR/calls"
}
