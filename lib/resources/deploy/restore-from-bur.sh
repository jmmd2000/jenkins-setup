#!/usr/bin/env bash
# Replaces the database of a non-production environment with the newest bur backup of another app.
# Run it in the environment's deploy folder. It deletes the identity file when it ends.
#
# Needs DEPLOY_ENV, DATABASE_SERVICE, SOURCE_APP and IDENTITY_FILE.
set -euo pipefail

: "${DEPLOY_ENV:?DEPLOY_ENV is not set}"
: "${DATABASE_SERVICE:?DATABASE_SERVICE is not set}"
: "${SOURCE_APP:?SOURCE_APP is not set}"
: "${IDENTITY_FILE:?IDENTITY_FILE is not set}"

trap 'rm -f "$IDENTITY_FILE"' EXIT

if [ "$DEPLOY_ENV" = "production" ]; then
  echo "Refusing to restore over production." >&2
  exit 1
fi

# The library sends this script on standard input (bash -s). Each command gets /dev/null instead,
# so none of them can swallow the rest of the script.

# The database can't be dropped while the app is connected to it. The Start stage starts the app again.
docker compose ps --status running --services </dev/null | { grep -vx "$DATABASE_SERVICE" || true; } | xargs -r docker compose stop

container="$(docker compose ps --format '{{.Name}}' "$DATABASE_SERVICE" </dev/null)"
database="$(docker compose exec -T "$DATABASE_SERVICE" printenv POSTGRES_DB </dev/null)"

echo "Restoring the newest backup of $SOURCE_APP into $DEPLOY_ENV."
bur restore "$SOURCE_APP" --latest --into "$container" --as "$database" --yes --no-safety-backup -i "$IDENTITY_FILE" </dev/null
