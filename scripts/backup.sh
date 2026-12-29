#!/bin/bash
# Usage: backup.sh [dumps|sqlite|apps|nextcloud|photos ...] (default: all, then prune)
set -uo pipefail
cd "$(dirname "$0")/.." || exit

env_var() { grep -E "^$1=" .env | tail -1 | cut -d= -f2- | tr -d "\"'"; }
APPS=$(env_var APPS_DIR)
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-/Volumes/bkp/backup/restic}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-$HOME/.config/restic/homeserver.pass}"
SQLITE_APPS=(prata dieta homeassistant matrix)
failed=0

dump() {
  local name=$1
  shift
  restic backup -q --stdin-filename "$name.sql" --stdin-from-command -- docker exec "$@"
}

dumps() {
  local pids=() pid
  dump immich postgres sh -c 'pg_dumpall --clean --if-exists -U "$POSTGRES_USER"' &
  pids+=($!)
  dump n8n n8n-postgres sh -c 'pg_dumpall --clean --if-exists -U "$POSTGRES_USER"' &
  pids+=($!)
  dump guacamole guacamole-postgres sh -c 'pg_dumpall --clean --if-exists -U "$POSTGRES_USER"' &
  pids+=($!)
  dump heaper -u postgres heaper pg_dumpall --clean --if-exists &
  pids+=($!)
  dump nextcloud nextcloud-db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb-dump -uroot --single-transaction --databases "$MYSQL_DATABASE"' &
  pids+=($!)
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
}

# Opening a live WAL database from macOS bypasses the VM's locks, so stop the writers instead.
# shellcheck disable=SC2086 # one container name per word
sqlite() {
  running=$(docker ps --format '{{.Names}}' | grep -xE "$(
    IFS='|'
    echo "${SQLITE_APPS[*]}"
  )")
  trap 'docker start $running >/dev/null' EXIT
  [ -z "$running" ] || docker stop $running >/dev/null || failed=1
  restic backup -q "${SQLITE_APPS[@]/#/$APPS/}" || failed=1
  [ -z "$running" ] || docker start $running >/dev/null || failed=1
  trap - EXIT
}

# Raw database folders are covered by the dumps.
apps() {
  local skip=(immich xcode android llm tdarr tdarr-node cloudreve nginx-proxy-manager adguard logs
    "${SQLITE_APPS[@]}" '*/postgres*' nextcloud jellyfin/cache heaper/thumbnails)
  restic backup -q "${skip[@]/#/--exclude=$APPS/}" "$APPS" .env || failed=1
}

# Only each profile's files: trash, versions and previews live in sibling folders.
nextcloud() {
  restic backup -q "$APPS"/nextcloud/html/data/*/files || failed=1
}

photos() {
  local lib
  lib=$(env_var IMMICH_UPLOAD_LOCATION)
  restic backup -q "$lib/library" "$lib/upload" "$lib/profile" || failed=1
}

if [ $# -gt 0 ]; then
  for part in "$@"; do "$part" || failed=1; done
else
  dumps
  sqlite
  apps
  nextcloud
  photos
  restic forget -q --keep-daily 7 --keep-weekly 4 --prune || failed=1
fi

[ $failed -eq 0 ] && echo "$(date '+%F %T') backup ok" || echo "$(date '+%F %T') backup FAILED"
exit $failed
