#!/usr/bin/env bash
# Backs up an environment's database with bur before a deploy. Skips when the database isn't running yet, as on a first deploy.
# Run it in the environment's deploy folder.
#
# Needs APP_NAME and DATABASE_SERVICE.
set -euo pipefail

: "${APP_NAME:?APP_NAME is not set}"
: "${DATABASE_SERVICE:?DATABASE_SERVICE is not set}"

if ! docker compose ps --status running --services | grep -qx "$DATABASE_SERVICE"; then
  echo "The $DATABASE_SERVICE service isn't running, so there's nothing to back up."
  exit 0
fi

bur backup --only "$APP_NAME"
