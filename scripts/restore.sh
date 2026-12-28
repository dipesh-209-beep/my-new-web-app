#!/usr/bin/env bash
#
# scripts/restore.sh -- restore a dump produced by scripts/backup.sh.
#
#   make restore-backup FILE=backups/ktm_bus_route_finder-....dump
#   DB_NAME=ktm_bus_sectest make restore-backup FILE=...   # into a scratch db
#
# Refuses to run against a database that already has data unless
# FORCE_REPLACE=1, and even then it takes a safety backup first. The incoming
# archive is fully test-restored into a disposable database before the target
# is touched. The final restore is one transaction, so a restore error rolls
# back rather than leaving a half-cleaned/half-loaded target.
#
#   -h / --dry-run   list the archive contents and stop
#   FORCE_REPLACE=1  allow restoring over a non-empty database
#
# pg_restore runs inside the db container to avoid client/server version skew.
set -euo pipefail

# Accept configuration in either form:
#   FILE=x ./scripts/restore.sh
#   ./scripts/restore.sh FILE=x
DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run|-n) DRY_RUN=1 ;;
        -h|--help) sed -n '2,25p' "${BASH_SOURCE[0]}"; exit 0 ;;
        --*) echo "error: unknown option '$arg'" >&2; exit 2 ;;
        *=*) export "$arg" ;;
        *)  echo "error: unexpected argument '$arg' (use KEY=value)" >&2; exit 2 ;;
    esac
done

DB_NAME="${DB_NAME:-ktm_bus_route_finder}"
DB_USER="${DB_USER:-ktm_bus}"
DB_MAINTENANCE_USER="${DB_MAINTENANCE_USER:-ktm_bus_maintenance}"
DB_CONTAINER="${DB_CONTAINER:-ktm_bus_db}"

# DB_NAME is used in SQL as a string literal and as a PostgreSQL database
# identifier. Keep it deliberately simple rather than accepting arbitrary SQL.
if [[ ! "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]]; then
    echo "error: DB_NAME must be a simple PostgreSQL identifier (1-63 letters, digits or underscores)" >&2
    exit 2
fi
if [[ ! "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ || ! "$DB_MAINTENANCE_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ || "$DB_USER" == "$DB_MAINTENANCE_USER" ]]; then
    echo "error: DB_USER and DB_MAINTENANCE_USER must be distinct simple PostgreSQL role names" >&2
    exit 2
fi

if [[ -z "${FILE:-}" ]]; then
    echo "error: FILE is required, e.g. FILE=backups/ktm_bus_route_finder-20260927T120000Z.dump" >&2
    exit 2
fi
if [[ ! -f "$FILE" || ! -r "$FILE" ]]; then
    echo "error: archive does not exist or is not readable: $FILE" >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
POSTGRES_PASSWORD="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
if [[ -z "$POSTGRES_PASSWORD" ]]; then
    echo "error: POSTGRES_PASSWORD not found in $ENV_FILE -- run 'make backend-env'" >&2
    exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -Fqx -- "$DB_CONTAINER"; then
    echo "error: container '$DB_CONTAINER' is not running" >&2
    exit 1
fi

psql_q() {
    docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        psql --set=ON_ERROR_STOP=1 --username "$DB_USER" --dbname "$1" \
             --tuples-only --no-align -c "$2"
}

if ! psql_q postgres "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -qx '1'; then
    echo "error: database '$DB_NAME' does not exist or could not be verified" >&2
    exit 1
fi

# Do not turn a failed inspection into "0 rows". Unknown database state must
# never be interpreted as an empty target.
if ! rows="$(psql_q "$DB_NAME" "SELECT count(*) FROM pg_class WHERE relkind IN ('r','m') AND relnamespace = 'public'::regnamespace")"; then
    echo "error: could not inspect target database '$DB_NAME'; refusing to restore" >&2
    exit 1
fi
if [[ ! "$rows" =~ ^[0-9]+$ ]]; then
    echo "error: target database inspection returned an invalid row count: $rows" >&2
    exit 1
fi

out="$(mktemp)"
out_toc="${out}.toc"
out_list="${out}.list"
out_error="${out}.error"
out_restore_sql="${out}.restore.sql"
verify_db=""
verify_db_created=0
cleanup() {
    if [[ "$verify_db_created" == "1" ]]; then
        echo "warning: removing leftover restore-verification database '$verify_db'" >&2
        docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
            dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$verify_db" >/dev/null 2>&1 || true
    fi
    rm -f "$out" "$out_toc" "$out_list" "$out_error" "$out_restore_sql"
}
trap cleanup EXIT

echo "==> archive: $FILE ($(du -h "$FILE" | cut -f1))"
echo "==> target:  $DB_NAME (public tables currently: $rows)"

# Parse the archive TOC once and fail explicitly if pg_restore cannot read it.
if ! docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        pg_restore --list < "$FILE" > "$out_toc" 2> "$out_error"; then
    echo "error: archive table-of-contents validation failed" >&2
    cat "$out_error" >&2
    exit 1
fi

if [[ "$DRY_RUN" == "1" ]]; then
    # pg_restore --list emits dumpId; tableoid oid TAG [schema] name owner.
    # Strip the three leading numeric fields; TAG may contain two words.
    echo "==> contents (dry run, nothing written):"
    {
        sed -E 's/^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+//' "$out_toc" \
          | grep -E '^TABLE( DATA)? ' || true
    } | sed -E 's/[[:space:]]+[^[:space:]]+$//' | sort > "$out_list"
    sed 's/^/  /' "$out_list"
    printf '\n  %s tables, %s table-data sections\n' \
        "$(grep -c '^TABLE ' "$out_list" || true)" \
        "$(grep -c '^TABLE DATA ' "$out_list" || true)"
    exit 0
fi

if [[ "$rows" != "0" && "${FORCE_REPLACE:-0}" != "1" ]]; then
    cat >&2 <<EOF

error: '$DB_NAME' already has $rows public tables. Refusing to restore over it.

    This would DROP and replace objects in that database. If that is
    what you want, re-run with FORCE_REPLACE=1 -- a safety backup of the
    current contents is taken first.

    To restore somewhere harmless first and check the result:

        docker exec $DB_CONTAINER createdb -U $DB_USER ktm_bus_scratch
        DB_NAME=ktm_bus_scratch make restore-backup FILE=$FILE

EOF
    exit 1
fi

# Test the incoming archive, not only its TOC, in a newly-created database.
# This generated name is valid and shorter than PostgreSQL's 63-byte limit.
verify_db="${DB_NAME:0:25}_restore_verify_$(date -u +%H%M%S)_$$"
echo "==> test-restoring archive into temporary database $verify_db"
if ! docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        createdb --username "$DB_MAINTENANCE_USER" "$verify_db"; then
    echo "error: could not create the temporary restore-verification database" >&2
    exit 1
fi
verify_db_created=1
if ! docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        pg_restore --exit-on-error --single-transaction --username "$DB_MAINTENANCE_USER" \
                   --dbname "$verify_db" --no-owner --no-privileges \
                   < "$FILE" > /dev/null 2> "$out_error"; then
    echo "error: incoming archive failed a full restore into the temporary database" >&2
    cat "$out_error" >&2
    exit 1
fi
if ! docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$verify_db"; then
    echo "error: could not remove the temporary restore-verification database" >&2
    exit 1
fi
verify_db_created=0
echo "==> incoming archive passed full restore verification"

if [[ "$rows" != "0" ]]; then
    echo "==> FORCE_REPLACE set: taking a safety backup of the current contents first"
    KEEP=7 "$REPO_ROOT/scripts/backup.sh" || {
        echo "error: safety backup failed; not proceeding" >&2
        exit 1
    }
fi

echo "==> preparing the restore SQL and ownership transfer"
if ! docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        pg_restore --clean --if-exists --no-owner --no-privileges --file - < "$FILE" > "$out_restore_sql"; then
    echo "error: could not generate restore SQL from the validated archive" >&2
    exit 1
fi
printf '\nREASSIGN OWNED BY %s TO %s;\n' "$DB_MAINTENANCE_USER" "$DB_USER" >> "$out_restore_sql"

echo "==> restoring in one transaction and returning object ownership to $DB_USER"
if ! docker exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$DB_CONTAINER" \
        psql --set=ON_ERROR_STOP=1 --single-transaction --username "$DB_MAINTENANCE_USER" \
             --dbname "$DB_NAME" < "$out_restore_sql"; then
    echo >&2
    echo "error: restore or ownership transfer failed; PostgreSQL rolled back the transaction." >&2
    echo "       Do not start the application until the target database is inspected." >&2
    exit 1
fi

echo "==> restored. Sanity check:"
psql_q "$DB_NAME" "SELECT 'stops=' || count(*) FROM stops" 2>/dev/null || echo "  (stops table absent -- expected if the archive predates it)"
psql_q "$DB_NAME" "SELECT 'routes=' || count(*) FROM routes" 2>/dev/null || true
echo
echo "Remember to check the migration version matches the code you are about to run:"
echo "  docker exec $DB_CONTAINER psql -U $DB_USER -d $DB_NAME -c 'SELECT * FROM alembic_version'"
echo "  (then 'alembic upgrade head' in backend/ if it is behind)"
