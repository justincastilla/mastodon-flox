#!/usr/bin/env bash
# One-time: move floxtodon.dev's database from PostgreSQL 14 to 17 by dump and restore.
#
# Run as root on the server AFTER the PostgreSQL 17 change is merged, INSTEAD of deploy.sh.
# The checkout must still be on the PostgreSQL 14 commit: this script dumps with the old
# environment, pulls, restores with the new one, then hands off to deploy.sh. See
# deploy/README.md "Upgrading PostgreSQL" for how to launch it and how to roll back.
#
# Downtime runs from "stopping floxtodon" until deploy.sh restarts it (mostly the asset build).
set -euo pipefail

APP_USER=mastodon
LIVE=/home/$APP_USER/live
DATA_DIR=/var/lib/floxtodon
PGDATA=$DATA_DIR/postgres
APP_DB=mastodon_production
FROM=14
TO=17
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
BACKUPS=$DATA_DIR/backups
DUMP=$BACKUPS/postgres-$FROM-$STAMP.dump
OLD_CLUSTER=$DATA_DIR/postgres-$FROM-$STAMP
PGLOG=$DATA_DIR/postgres-upgrade-$STAMP.log

say() { echo "== $(date -u +%H:%M:%S) $*"; }

# Run a command as the app user inside the production Flox environment. The service is
# stopped while this script runs, so each call is a fresh activation and the hook runs
# (exporting PGDATA, and running initdb when the data directory is missing).
in_env() {
  sudo -u "$APP_USER" -H env CMD="$1" bash -c 'cd ~/live && flox activate -d deploy/server -c "$CMD"'
}
# Same, keeping only the last line of output (the query result, not activation notices).
query() { in_env "$1" | tail -n 1; }

PG_START='pg_ctl -D "$PGDATA" -l '"$PGLOG"' -w -t 120 -o "-k $DB_HOST -p $DB_PORT -c listen_addresses=" start'
PG_STOP='pg_ctl -D "$PGDATA" -w -t 120 -m fast stop'
PSQL='psql -X -h "$DB_HOST" -p "$DB_PORT" -v ON_ERROR_STOP=1 -tA'
COUNTS="SELECT concat_ws(' ', (SELECT count(*) FROM accounts), (SELECT count(*) FROM users), (SELECT count(*) FROM statuses), (SELECT count(*) FROM media_attachments), (SELECT count(*) FROM schema_migrations))"

# --- Preflight: nothing has changed yet ---------------------------------------------------
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ "$(cat "$PGDATA/PG_VERSION")" = "$FROM" ] || { echo "$PGDATA is not a PostgreSQL $FROM cluster" >&2; exit 1; }
sudo -u "$APP_USER" git -C "$LIVE" fetch --quiet origin
sudo -u "$APP_USER" git -C "$LIVE" show origin/main:deploy/server/.flox/env/manifest.toml | grep -q "postgresql_$TO" \
  || { echo "origin/main does not run PostgreSQL $TO yet; merge the change first" >&2; exit 1; }
grep -q "postgresql_$FROM" "$LIVE/deploy/server/.flox/env/manifest.toml" \
  || { echo "the checkout is no longer on PostgreSQL $FROM; was deploy.sh already run?" >&2; exit 1; }
need_kb=$(($(du -sk "$PGDATA" | cut -f1) * 3))
free_kb=$(df -Pk "$DATA_DIR" | awk 'NR==2 {print $4}')
[ "$free_kb" -gt "$need_kb" ] || { echo "not enough disk: need ~${need_kb}K free in $DATA_DIR, have ${free_kb}K" >&2; exit 1; }
install -d -o "$APP_USER" -g "$APP_USER" -m 700 "$BACKUPS"

# Until the old cluster is moved aside, any failure leaves production as it was,
# so put the service back.
restore_service() {
  say "FAILED before anything was changed; restarting floxtodon on PostgreSQL $FROM"
  in_env "$PG_STOP" >/dev/null 2>&1 || true
  systemctl start floxtodon.service
}
trap restore_service ERR

say "stopping floxtodon"
systemctl stop floxtodon.service
for _ in $(seq 60); do [ -e "$PGDATA/postmaster.pid" ] || break; sleep 1; done
[ ! -e "$PGDATA/postmaster.pid" ] || { echo "postgres did not stop" >&2; false; }

# --- Dump with PostgreSQL 14 --------------------------------------------------------------
say "dumping with PostgreSQL $FROM to $DUMP"
in_env "$PG_START"
roles=$(query "$PSQL -d postgres -c \"SELECT string_agg(rolname, ',' ORDER BY rolname) FROM pg_roles WHERE rolname !~ '^pg_'\"")
dbs=$(query "$PSQL -d postgres -c \"SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres'\"")
echo "   roles: $roles   databases: $dbs"
# Only the app role (created by initdb) and database are carried over; stop if there's more.
[ "$roles" = "$APP_USER" ] && [ "$dbs" = "$APP_DB" ] \
  || { echo "unexpected roles or databases; migrate them by hand" >&2; false; }
before=$(query "$PSQL -d $APP_DB -c \"$COUNTS\"")
echo "   accounts users statuses media_attachments schema_migrations: $before"
in_env "pg_dump -h \"\$DB_HOST\" -p \"\$DB_PORT\" -Fc -f $DUMP $APP_DB"
in_env "$PG_STOP"
chmod 600 "$DUMP"
ls -lh "$DUMP"

# --- Switch the checkout and data directory -----------------------------------------------
trap - ERR
trap 'say "FAILED after the switch. Roll back with deploy/README.md \"Upgrading PostgreSQL\". Old cluster: $OLD_CLUSTER  dump: $DUMP"' ERR

say "keeping the PostgreSQL $FROM cluster at $OLD_CLUSTER"
mv "$PGDATA" "$OLD_CLUSTER"
sudo -u "$APP_USER" git -C "$LIVE" pull --ff-only --quiet

# --- Restore into PostgreSQL 17 -----------------------------------------------------------
say "restoring into PostgreSQL $TO (the activation hook runs initdb)"
in_env "$PG_START"
version=$(query "$PSQL -d postgres -c 'SHOW server_version'")
echo "   server_version: $version"
[ "${version%%.*}" = "$TO" ] || { echo "expected PostgreSQL $TO" >&2; false; }
in_env "pg_restore -h \"\$DB_HOST\" -p \"\$DB_PORT\" -d postgres --create --exit-on-error $DUMP"
say "analyzing"
in_env "vacuumdb -h \"\$DB_HOST\" -p \"\$DB_PORT\" -d $APP_DB --analyze-in-stages --quiet"
after=$(query "$PSQL -d $APP_DB -c \"$COUNTS\"")
echo "   accounts users statuses media_attachments schema_migrations: $after"
[ "$before" = "$after" ] || { echo "row counts differ after restore: before=$before after=$after" >&2; false; }
in_env "$PG_STOP"

# --- Normal deploy: dependencies, assets, restart -----------------------------------------
trap - ERR
say "restore verified; running deploy.sh"
bash "$LIVE/deploy/deploy.sh"
say "done. PostgreSQL $FROM cluster kept at $OLD_CLUSTER, dump at $DUMP (delete both once you're satisfied)"
