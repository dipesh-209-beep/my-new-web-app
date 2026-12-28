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

if ! docker ps --format '{{.Names}}' | grep -Fqx -- "$DB_CONTAINER"; then
    echo "error: container '$DB_CONTAINER' is not running" >&2
    exit 1
fi

# The database container already has POSTGRES_PASSWORD in its environment.
# Export it only inside the exec shell; never pass it through Docker CLI args.
docker_db() {
    docker exec -i "$DB_CONTAINER" sh -c \
        'export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is not set in DB container}"; exec "$@"' \
        sh "$@"
}

psql_q() {
    docker_db \
        psql --set=ON_ERROR_STOP=1 --username "$DB_USER" --dbname "$1" \
             --tuples-only --no-align -c "$2"
}

if ! psql_q postgres "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -qx '1'; then
    echo "error: database '$DB_NAME' does not exist or could not be verified" >&2
    exit 1
fi

# Do not turn a failed inspection into "0 rows". Unknown database state must
# never be interpreted as an empty target.
if ! rows="$(psql_q "$DB_NAME" "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r','m') AND n.nspname = 'public' AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')")"; then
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
        docker_db \
            dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$verify_db" >/dev/null 2>&1 || true
    fi
    rm -f "$out" "$out_toc" "$out_list" "$out_error" "$out_restore_sql"
}
trap cleanup EXIT

echo "==> archive: $FILE ($(du -h "$FILE" | cut -f1))"
echo "==> target:  $DB_NAME (public tables currently: $rows)"

# Parse the archive TOC once and fail explicitly if pg_restore cannot read it.
if ! docker_db \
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
if ! docker_db \
        createdb --username "$DB_MAINTENANCE_USER" "$verify_db"; then
    echo "error: could not create the temporary restore-verification database" >&2
    exit 1
fi
verify_db_created=1
if ! docker_db \
        pg_restore --exit-on-error --single-transaction --username "$DB_MAINTENANCE_USER" \
                   --dbname "$verify_db" --no-owner --no-privileges \
                   < "$FILE" > /dev/null 2> "$out_error"; then
    echo "error: incoming archive failed a full restore into the temporary database" >&2
    cat "$out_error" >&2
    exit 1
fi
if ! docker_db \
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

echo "==> preparing the restore SQL and application-object ownership transfer"
if ! docker_db \
        pg_restore --clean --if-exists --no-owner --no-privileges --file - < "$FILE" > "$out_restore_sql"; then
    echo "error: could not generate restore SQL from the validated archive" >&2
    exit 1
fi

# pg_restore runs as the maintenance superuser so it can recreate extensions
# and extension-owned objects. A blanket REASSIGN OWNED is unsafe: PostgreSQL
# refuses to reassign extension objects (including PostGIS) that are required
# by the database system. Transfer only ordinary application-owned objects,
# and deliberately leave extension members with their extension owner.
cat >> "$out_restore_sql" <<EOF

-- Transfer restored application objects without changing extension members.
DO \\$restore_owner\\$
DECLARE
    old_owner oid := '$DB_MAINTENANCE_USER'::regrole;
    new_owner name := '$DB_USER';
    item record;
BEGIN
    FOR item IN
        SELECT n.nspname
        FROM pg_namespace n
        WHERE n.nspowner = old_owner
          AND n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_namespace'::regclass
                AND d.objid = n.oid
                AND d.deptype = 'e'
          )
        ORDER BY n.nspname
    LOOP
        EXECUTE format('ALTER SCHEMA %I OWNER TO %I', item.nspname, new_owner);
    END LOOP;

    FOR item IN
        SELECT n.nspname, c.relname, c.relkind
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relowner = old_owner
          AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
          AND n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_class'::regclass
                AND d.objid = c.oid
                AND d.deptype = 'e'
          )
        ORDER BY n.nspname, c.relname
    LOOP
        CASE item.relkind
            WHEN 'S' THEN
                EXECUTE format('ALTER SEQUENCE %I.%I OWNER TO %I', item.nspname, item.relname, new_owner);
            WHEN 'v' THEN
                EXECUTE format('ALTER VIEW %I.%I OWNER TO %I', item.nspname, item.relname, new_owner);
            WHEN 'm' THEN
                EXECUTE format('ALTER MATERIALIZED VIEW %I.%I OWNER TO %I', item.nspname, item.relname, new_owner);
            WHEN 'f' THEN
                EXECUTE format('ALTER FOREIGN TABLE %I.%I OWNER TO %I', item.nspname, item.relname, new_owner);
            ELSE
                EXECUTE format('ALTER TABLE %I.%I OWNER TO %I', item.nspname, item.relname, new_owner);
        END CASE;
    END LOOP;

    FOR item IN
        SELECT n.nspname, t.typname, t.typtype
        FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE t.typowner = old_owner
          AND t.typrelid = 0
          AND t.typtype IN ('c', 'd', 'e', 'r', 'm')
          AND n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_type'::regclass
                AND d.objid = t.oid
                AND d.deptype = 'e'
          )
        ORDER BY n.nspname, t.typname
    LOOP
        IF item.typtype = 'd' THEN
            EXECUTE format('ALTER DOMAIN %I.%I OWNER TO %I', item.nspname, item.typname, new_owner);
        ELSE
            EXECUTE format('ALTER TYPE %I.%I OWNER TO %I', item.nspname, item.typname, new_owner);
        END IF;
    END LOOP;

    FOR item IN
        SELECT n.nspname, p.proname, p.prokind,
               pg_get_function_identity_arguments(p.oid) AS identity_args
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE p.proowner = old_owner
          AND n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_proc'::regclass
                AND d.objid = p.oid
                AND d.deptype = 'e'
          )
        ORDER BY n.nspname, p.proname
    LOOP
        IF item.prokind = 'p' THEN
            EXECUTE format('ALTER PROCEDURE %I.%I(%s) OWNER TO %I',
                           item.nspname, item.proname, item.identity_args, new_owner);
        ELSIF item.prokind = 'a' THEN
            EXECUTE format('ALTER AGGREGATE %I.%I(%s) OWNER TO %I',
                           item.nspname, item.proname, item.identity_args, new_owner);
        ELSE
            EXECUTE format('ALTER FUNCTION %I.%I(%s) OWNER TO %I',
                           item.nspname, item.proname, item.identity_args, new_owner);
        END IF;
    END LOOP;

    FOR item IN
        SELECT oid
        FROM pg_largeobject_metadata
        WHERE lomowner = old_owner
    LOOP
        EXECUTE format('ALTER LARGE OBJECT %s OWNER TO %I', item.oid, new_owner);
    END LOOP;
END
\\$restore_owner\\$;
EOF

echo "==> restoring transactionally and assigning application-object ownership to $DB_USER"
if ! docker_db \
        psql --set=ON_ERROR_STOP=1 --single-transaction --username "$DB_MAINTENANCE_USER" \
             --dbname "$DB_NAME" < "$out_restore_sql"; then
    echo >&2
    echo "error: restore or application-object ownership transfer failed; PostgreSQL rolled back the transaction." >&2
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
