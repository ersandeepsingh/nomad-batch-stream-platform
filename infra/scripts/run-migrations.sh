#!/bin/sh
# Applies pending schema migrations. Runs INSIDE the db-migrate task.
#
# POSIX sh, not bash: the postgres:alpine image has no bash. Keep it that way.
#
# Connection settings come from the environment, rendered by the job's
# templates: PGHOST and PGPORT from Nomad service discovery, PGPASSWORD from a
# Nomad variable. psql reads all of them itself, so no credential ever appears
# on a command line.
#
# CONTRACT FOR MIGRATION AUTHORS
#
#   1. Migrations are immutable. Once applied, a file is never edited. This
#      script records a SHA-256 per migration and aborts if a previously
#      applied file has changed, because schema silently diverging between
#      environments is worse than a failed deploy.
#
#   2. Migration DDL must be idempotent — CREATE TABLE IF NOT EXISTS, CREATE
#      INDEX IF NOT EXISTS, and so on. Each migration runs inside a transaction
#      holding an advisory lock, so two concurrent runners cannot interleave,
#      but the loser of that race re-executes the DDL before finding the
#      version already recorded. Idempotent DDL makes that a no-op instead of
#      an error.

set -eu

# Arbitrary but fixed. Every runner contends on this one key, so only one
# migration transaction can be in flight against this database at a time.
LOCK_KEY=8127465301

log() { printf '[migrate] %s\n' "$*"; }

# --- wait for the database to actually answer -------------------------------
#
# The Nomad service check on PostgreSQL is TCP-only, because Nomad's native
# service discovery does not support script checks. TCP says the port is open;
# PostgreSQL opens its port while still recovering. pg_isready is the first
# point in the whole deployment where "the database can serve queries" is
# actually established, which is why this loop matters rather than being
# defensive boilerplate.

log "waiting for postgres at $PGHOST:$PGPORT"
attempt=0
until pg_isready -q -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE"; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 60 ]; then
    log "ERROR: postgres did not become ready within 60s"
    exit 1
  fi
  sleep 1
done
log "postgres is ready"

psql_do() {
  psql -v ON_ERROR_STOP=1 -q "$@"
}

# --- migration ledger -------------------------------------------------------

psql_do -c "
  CREATE TABLE IF NOT EXISTS schema_migrations (
    version     text        PRIMARY KEY,
    checksum    text        NOT NULL,
    applied_at  timestamptz NOT NULL DEFAULT now()
  );"

applied=0
skipped=0

for file in /local/migrations/*.sql; do
  [ -f "$file" ] || continue

  version=$(basename "$file" .sql)
  checksum=$(sha256sum "$file" | cut -d' ' -f1)
  recorded=$(psql_do -tAc "SELECT checksum FROM schema_migrations WHERE version = '$version';")

  if [ -n "$recorded" ]; then
    if [ "$recorded" != "$checksum" ]; then
      log "ERROR: $version was already applied, but the file has changed."
      log "       recorded checksum: $recorded"
      log "       current checksum:  $checksum"
      log "       Migrations are immutable. Add a new migration instead of editing this one."
      exit 1
    fi
    log "skip   $version (already applied)"
    skipped=$((skipped + 1))
    continue
  fi

  log "apply  $version"

  # One transaction per migration: take the advisory lock, run the DDL, record
  # the version. --single-transaction means a failure part-way through leaves
  # neither the schema change nor the ledger entry behind.
  #
  # ON CONFLICT DO NOTHING covers the concurrent-runner race: if another
  # runner committed this version while we waited on the lock, the idempotent
  # DDL is a no-op and this insert is too.
  psql_do --single-transaction \
    -c "SELECT pg_advisory_xact_lock($LOCK_KEY);" \
    -f "$file" \
    -c "INSERT INTO schema_migrations (version, checksum)
        VALUES ('$version', '$checksum')
        ON CONFLICT (version) DO NOTHING;"

  applied=$((applied + 1))
done

log "complete: $applied applied, $skipped already present"
log "current schema:"
psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" \
  -c "SELECT version, applied_at FROM schema_migrations ORDER BY version;"
