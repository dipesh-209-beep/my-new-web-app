#!/usr/bin/env bash
#
# scripts/backup.sh -- timestamped, restorable PostgreSQL backup of the
# route-finder database.
#
#   scripts/backup.sh            # one backup, prune old ones
#   KEEP=14 scripts/backup.sh    # keep 14 instead of the default 7
#
# Writes backups/ktm_bus_route_finder-<UTC timestamp>.dump (gitignored).
# Custom format (-Fc), not SQL text: compressed, and restorable in
# parallel with pg_restore. Text format is only readable if you also
# remember to gzip it.
#
# Deliberate choices worth knowing about:
#
#   * pg_dump runs *inside* the db container. A host-installed pg_dump
#     may be a different major version than the server, and pg_dump
#     refuses to dump from a newer server with an older client. Running
#     inside the container guarantees the versions match, and means the
#     script works on a machine with no PostgreSQL client at all.
#   * The password is read from the database container's existing
#     POSTGRES_PASSWORD environment and exported only inside its exec shell;
#     it is never copied into a Docker CLI argument or the host process list.
#   * Every backup is checked with `pg_restore --list`, then actually restored
#     into a uniquely named temporary database. This exercises the restore SQL
#     and data loading without touching the source database.
#   * Pruning happens only after both verifications, so failed backups never
#     delete the previous good backup on their way out.
#
# This backs up the whole database, including admin_audit_log. That table
# is the record of who changed what, and a backup taken without it is a
# partial record at best -- see docs/security.md for the retention
# discussion.
set -euo pipefail
umask 077

DB_NAME="${DB_NAME:-ktm_bus_route_finder}"
DB_USER="${DB_USER:-ktm_bus}"
DB_MAINTENANCE_USER="${DB_MAINTENANCE_USER:-ktm_bus_maintenance}"
DB_CONTAINER="${DB_CONTAINER:-ktm_bus_db}"
BACKUP_DIR="${BACKUP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/backups}"
KEEP="${KEEP:-7}"

if [[ ! "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]]; then
    echo "error: DB_NAME must be a simple PostgreSQL identifier (1-63 letters, digits or underscores)" >&2
    exit 2
fi
if [[ ! "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ || ! "$DB_MAINTENANCE_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ || "$DB_USER" == "$DB_MAINTENANCE_USER" ]]; then
    echo "error: DB_USER and DB_MAINTENANCE_USER must be distinct simple PostgreSQL role names" >&2
    exit 2
fi
if [[ ! "$KEEP" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: KEEP must be a positive integer" >&2
    exit 2
fi

timestamp() { date -u +%Y%m%dT%H%M%SZ; }

# Docker injects POSTGRES_PASSWORD into the database container. Read it
# there instead of placing the secret in a docker exec command-line argument.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! docker ps --format '{{.Names}}' | grep -Fqx -- "$DB_CONTAINER"; then
    echo "error: container '$DB_CONTAINER' is not running." >&2
    echo "       start it with 'make up' (dev) or 'make up-prod'." >&2
    exit 1
fi

docker_db() {
    docker exec -i "$DB_CONTAINER" sh -c \
        'export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is not set in DB container}"; exec "$@"' \
        sh "$@"
}

mkdir -p "$BACKUP_DIR"
out="$BACKUP_DIR/${DB_NAME}-$(timestamp)-$$.dump"
verify_db=""
verify_db_created=0
cleanup() {
    if [[ "$verify_db_created" == "1" ]]; then
        docker_db \
            dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$verify_db" >/dev/null 2>&1 || true
    fi
    rm -f "$out.tmp"
}
trap cleanup EXIT

echo "==> dumping $DB_NAME to $(basename "$out")"
# Dump as the local-only maintenance superuser, not the restricted
# application login. The latter cannot read PostGIS-owned schemas such as
# tiger; omitting those schemas would make this archive incomplete. The
# archive still excludes owner and ACL metadata, and restores transfer all
# recreated objects to DB_USER in restore.sh.
docker_db \
    pg_dump --username "$DB_MAINTENANCE_USER" --dbname "$DB_NAME" \
            --format custom --compress 9 --no-owner --no-privileges \
    > "$out.tmp"

# `pg_restore --list` reads the archive's table of contents. If that
# succeeds the archive is structurally valid and can actually be read
# back; if it fails, the file on disk is a truncated stream.
echo "==> verifying archive"
if ! docker_db \
        pg_restore --list < "$out.tmp" > /dev/null 2>"$out.verify.log"; then
    echo "error: archive did not verify; keeping the log at $out.verify.log" >&2
    cat "$out.verify.log" >&2
    rm -f "$out.tmp"
    exit 1
fi
rm -f "$out.verify.log"

# An archive TOC can be readable while a restore statement or table data fails.
# Restore into a scratch database on this same server before publishing the dump.
verify_db="${DB_NAME:0:30}_verify_$(date -u +%H%M%S)_$$"
echo "==> test-restoring into temporary database $verify_db"
if ! docker_db \
        createdb --username "$DB_MAINTENANCE_USER" "$verify_db"; then
    echo "error: could not create the temporary restore-verification database" >&2
    exit 1
fi
verify_db_created=1
if ! docker_db \
        pg_restore --exit-on-error --username "$DB_MAINTENANCE_USER" --dbname "$verify_db" \
                   --no-owner --no-privileges < "$out.tmp" > /dev/null 2>"$out.restore.log"; then
    echo "error: archive could not be restored into the temporary verification database" >&2
    cat "$out.restore.log" >&2
    exit 1
fi
rm -f "$out.restore.log"
docker_db \
    dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$verify_db"
verify_db_created=0
echo "==> actual restore verification passed"

mv "$out.tmp" "$out"
chmod 600 "$out"
entries="$(docker_db \
    pg_restore --list < "$out" | grep -c '^[0-9]' || true)"
size="$(du -h "$out" | cut -f1)"
echo "==> ok: $size, $entries table-of-contents entries"

# Prune oldest, newest $KEEP retained. Deliberately after the verify.
mapfile -t old < <(ls -1t "$BACKUP_DIR"/${DB_NAME}-*.dump 2>/dev/null | tail -n "+$((KEEP + 1))")
if (( ${#old[@]} )); then
    echo "==> pruning ${#old[@]} backup(s) beyond KEEP=$KEEP"
    rm -f "${old[@]}"
fi

# Reminder that matters: a backup nobody has restored from is untested.
echo
echo "Local copy: $out"
echo "This is on this machine only. Copy it somewhere else:"
echo "  docker cp $out <host>:/path/ && sync"
echo "Archive list and scratch-database restore both passed. Keep an off-host copy and rehearse disaster recovery separately."
