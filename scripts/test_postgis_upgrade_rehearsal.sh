#!/usr/bin/env bash
# Disposable, CI-only PostgreSQL/PostGIS major-version restore rehearsal.
# This proves logical-restore mechanics only; the pinned 3.7.0 target is not
# production-approved. See docs/production-db-migration-gate.md before changing
# the target digest or promoting any image for a production cutover.
#
# Clones the migrated/imported PostgreSQL 15 / PostGIS 3.4 CI database, removes
# only legacy optional geocoder extensions from that disposable clone using
# DROP EXTENSION ... RESTRICT (never CASCADE), backs up the clone, and restores
# into a fresh PostgreSQL 17 / PostGIS 3.7 container.
#
# The source database and its data directory are never modified or reused by
# the new image. This is a rehearsal, not a production migration procedure.
set -euo pipefail

: "${SOURCE_DB_CONTAINER:?SOURCE_DB_CONTAINER must identify the running source DB container}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_USER="${DB_USER:-ktm_bus}"
DB_MAINTENANCE_USER="${DB_MAINTENANCE_USER:-ktm_bus_maintenance}"
SOURCE_DB_NAME="${SOURCE_DB_NAME:-${DB_NAME:-ktm_bus_route_finder}}"
TARGET_DB_NAME="${TARGET_DB_NAME:-${SOURCE_DB_NAME}}"
MIGRATION_SOURCE_DB="${MIGRATION_SOURCE_DB:-postgis_rehearsal_${GITHUB_RUN_ID:-$$}}"
TARGET_DB_CONTAINER="${TARGET_DB_CONTAINER:-ktm_bus_postgis37_rehearsal_ci}"
TARGET_IMAGE="${TARGET_IMAGE:-postgis/postgis:17-3.7@sha256:188e1d7cc374050c24805fa1e92b97f542dab6ddd402bbfd7eee5e4e6a6afa08}"
TARGET_DB_PASSWORD="${TARGET_DB_PASSWORD:-ci-only-postgis-migration-password}"

for name in "$SOURCE_DB_NAME" "$TARGET_DB_NAME" "$MIGRATION_SOURCE_DB" "$DB_USER" "$DB_MAINTENANCE_USER"; do
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || {
        echo "error: invalid PostgreSQL identifier: $name" >&2
        exit 2
    }
done
[[ "$DB_USER" != "$DB_MAINTENANCE_USER" ]] || { echo "error: database roles must be distinct" >&2; exit 2; }
[[ "$SOURCE_DB_CONTAINER" != "$TARGET_DB_CONTAINER" ]] || { echo "error: source and target container names must differ" >&2; exit 2; }

if ! docker ps --format '{{.Names}}' | grep -Fqx -- "$SOURCE_DB_CONTAINER"; then
    echo "error: source database container '$SOURCE_DB_CONTAINER' is not running" >&2
    exit 1
fi
if docker ps -a --format '{{.Names}}' | grep -Fqx -- "$TARGET_DB_CONTAINER"; then
    echo "error: target container '$TARGET_DB_CONTAINER' already exists; refusing to reuse it" >&2
    exit 1
fi
if db_exists="$(docker exec "$SOURCE_DB_CONTAINER" sh -c \
    'export PGPASSWORD="${POSTGRES_PASSWORD:?}"; psql -At --username "$1" --dbname postgres -c "SELECT 1 FROM pg_database WHERE datname = '\''$2'\''"' \
    sh "$DB_MAINTENANCE_USER" "$MIGRATION_SOURCE_DB" 2>/dev/null)" && [[ "$db_exists" == "1" ]]; then
    echo "error: migration source database '$MIGRATION_SOURCE_DB' already exists; refusing to reuse it" >&2
    exit 1
fi

# Docker supplies the DB password inside each container. Do not copy it into
# docker exec arguments or the host process list.
db_exec() {
    local container="$1"
    shift
    docker exec -i "$container" sh -c \
        'export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is not set in DB container}"; exec "$@"' \
        sh "$@"
}

psql_scalar() {
    local container="$1" user="$2" database="$3" sql="$4"
    db_exec "$container" psql --set=ON_ERROR_STOP=1 --username "$user" \
        --dbname "$database" --tuples-only --no-align -c "$sql" | tr -d '\r'
}

source_server="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" "SHOW server_version")"
source_postgis="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" "SELECT postgis_lib_version()")"
[[ "$source_server" == 15.* ]] || { echo "error: expected PostgreSQL 15 source, got '$source_server'" >&2; exit 1; }
source_extensions="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" \
    "SELECT COALESCE(string_agg(extname || '=' || extversion, ', ' ORDER BY extname), '') FROM pg_extension")"
echo "==> source extensions: $source_extensions"

tmp_env="$(mktemp)"
backup_dir="$(mktemp -d)"
chmod 600 "$tmp_env"
target_started=0
migration_db_created=0
cleanup() {
    if [[ "$migration_db_created" == "1" ]]; then
        db_exec "$SOURCE_DB_CONTAINER" dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$MIGRATION_SOURCE_DB" >/dev/null 2>&1 || true
    fi
    if [[ "$target_started" == "1" ]]; then
        docker rm --force --volumes "$TARGET_DB_CONTAINER" >/dev/null 2>&1 || true
    fi
    rm -f "$tmp_env"
    rm -rf "$backup_dir"
}
trap cleanup EXIT

# Clone the live test database. All potentially destructive extension cleanup
# takes place only in this isolated clone, never in the source DB.
echo "==> cloning source database into disposable migration source '$MIGRATION_SOURCE_DB'"
db_exec "$SOURCE_DB_CONTAINER" createdb --username "$DB_MAINTENANCE_USER" \
    --owner "$DB_USER" --template "$SOURCE_DB_NAME" "$MIGRATION_SOURCE_DB"
migration_db_created=1

# PostGIS 3.7 no longer ships these optional extensions. The application does
# not reference either one. RESTRICT is intentional: if a non-extension
# object depends on them, abort rather than cascade-delete user objects.
db_exec "$SOURCE_DB_CONTAINER" psql --set=ON_ERROR_STOP=1 \
    --username "$DB_MAINTENANCE_USER" --dbname "$MIGRATION_SOURCE_DB" \
    --command "DROP EXTENSION IF EXISTS postgis_tiger_geocoder RESTRICT; DROP EXTENSION IF EXISTS address_standardizer RESTRICT;"
remaining_extensions="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$MIGRATION_SOURCE_DB" \
    "SELECT COALESCE(string_agg(extname, ',' ORDER BY extname), '') FROM pg_extension WHERE extname IN ('postgis_tiger_geocoder', 'address_standardizer')")"
[[ -z "$remaining_extensions" ]] || {
    echo "error: removed extensions remain in disposable migration source: $remaining_extensions" >&2
    exit 1
}

# Back up and verify the cloned database with the repository's real production
# backup script, using the old server's own pg_dump/pg_restore binaries.
DB_CONTAINER="$SOURCE_DB_CONTAINER" DB_NAME="$MIGRATION_SOURCE_DB" \
    DB_USER="$DB_USER" DB_MAINTENANCE_USER="$DB_MAINTENANCE_USER" \
    BACKUP_DIR="$backup_dir" "$REPO_ROOT/scripts/backup.sh"
archive="$(find "$backup_dir" -maxdepth 1 -type f -name '*.dump' -print -quit)"
[[ -n "$archive" && -r "$archive" ]] || { echo "error: no verified migration archive was created" >&2; exit 1; }

# Use an env file rather than CLI arguments for the disposable test password.
cat > "$tmp_env" <<EOF
# Match production's role/bootstrap order: the image initializes the
# application database as the local maintenance superuser, installs PostGIS,
# then the mounted hardening script creates the restricted application role.
POSTGRES_USER=$DB_MAINTENANCE_USER
POSTGRES_PASSWORD=$TARGET_DB_PASSWORD
POSTGRES_DB=ktm_bus_route_finder
POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256
EOF

echo "==> starting disposable target: $TARGET_IMAGE"
docker run --detach --platform linux/amd64 --name "$TARGET_DB_CONTAINER" \
    --env-file "$tmp_env" \
    --volume "$REPO_ROOT/deploy/postgres-init/99-harden-ktm-bus.sql:/docker-entrypoint-initdb.d/99-harden-ktm-bus.sql:ro" \
    "$TARGET_IMAGE" >/dev/null
target_started=1

# Wait for PostGIS image init and the repository's final role-hardening script.
target_ready=""
for _ in $(seq 1 90); do
    target_ready="$(docker exec "$TARGET_DB_CONTAINER" psql --username "$DB_MAINTENANCE_USER" \
        --dbname ktm_bus_route_finder --tuples-only --no-align -c \
        "SELECT CASE WHEN current_setting('server_version_num')::int >= 170000 \
          AND EXISTS (SELECT 1 FROM pg_extension WHERE extname='postgis') \
          AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname='$DB_USER' AND rolcanlogin AND NOT rolsuper AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolreplication AND NOT rolbypassrls) \
          AND EXISTS (SELECT 1 FROM pg_authid WHERE rolname='$DB_MAINTENANCE_USER' AND rolcanlogin AND rolsuper AND rolpassword IS NULL) \
          THEN 'ready' ELSE 'waiting' END" 2>/dev/null || true)"
    [[ "$target_ready" == "ready" ]] && break
    sleep 2
done
[[ "$target_ready" == "ready" ]] || {
    echo "error: target PostGIS container did not complete initialization and role hardening" >&2
    docker logs "$TARGET_DB_CONTAINER" >&2 || true
    exit 1
}

target_server="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_MAINTENANCE_USER" postgres "SHOW server_version")"
target_postgis="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_MAINTENANCE_USER" ktm_bus_route_finder "SELECT postgis_lib_version()")"
[[ "$target_server" == 17.* ]] || { echo "error: expected PostgreSQL 17 target, got '$target_server'" >&2; exit 1; }
[[ "$target_postgis" == 3.7.0 ]] || { echo "error: expected PostGIS 3.7.0 target, got '$target_postgis'" >&2; exit 1; }

# The PostGIS image and production hardening script initialize the
# conventional application database first. Remove that disposable bootstrap
# database, then create a truly blank template0 target so the archive recreates
# the application's PostGIS extension at the version carried by this image.
db_exec "$TARGET_DB_CONTAINER" dropdb --if-exists --username "$DB_MAINTENANCE_USER" "$TARGET_DB_NAME"
db_exec "$TARGET_DB_CONTAINER" createdb --username "$DB_MAINTENANCE_USER" \
    --owner "$DB_USER" --template template0 "$TARGET_DB_NAME"

echo "==> restoring PostgreSQL $source_server / PostGIS $source_postgis data into PostgreSQL $target_server / PostGIS $target_postgis"
DB_CONTAINER="$TARGET_DB_CONTAINER" DB_NAME="$TARGET_DB_NAME" \
    DB_USER="$DB_USER" DB_MAINTENANCE_USER="$DB_MAINTENANCE_USER" \
    FILE="$archive" "$REPO_ROOT/scripts/restore.sh"

# Compare all six imported application tables. This catches silent row loss
# independently of whether pg_restore exits successfully.
tables=(operators stops routes route_stops route_operators fare_rules)
row_counts() {
    local container="$1" database="$2" table
    for table in "${tables[@]}"; do
        printf '%s=' "$table"
        psql_scalar "$container" "$DB_USER" "$database" "SELECT count(*) FROM $table"
    done
}
source_counts="$(row_counts "$SOURCE_DB_CONTAINER" "$SOURCE_DB_NAME")"
target_counts="$(row_counts "$TARGET_DB_CONTAINER" "$TARGET_DB_NAME")"
if [[ "$source_counts" != "$target_counts" ]]; then
    echo "error: row counts differ after cross-version restore" >&2
    echo "source:" >&2; printf '%s\n' "$source_counts" >&2
    echo "target:" >&2; printf '%s\n' "$target_counts" >&2
    exit 1
fi

# Compare sample geography serialization and rounded geography distance.
source_geom="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" \
    "SELECT ST_AsText(geom::geometry) FROM stops WHERE stop_id='S0072'")"
target_geom="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT ST_AsText(geom::geometry) FROM stops WHERE stop_id='S0072'")"
[[ -n "$source_geom" && "$source_geom" == "$target_geom" ]] || {
    echo "error: restored sample geography differs (S0072)" >&2
    echo "source=$source_geom target=$target_geom" >&2
    exit 1
}
distance_sql="SELECT round(ST_Distance(a.geom, b.geom)::numeric, 3) FROM stops a JOIN stops b ON a.stop_id='S0072' AND b.stop_id='S0326'"
source_distance="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" "$distance_sql")"
target_distance="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" "$distance_sql")"
[[ "$source_distance" == "$target_distance" ]] || {
    echo "error: restored ST_Distance result differs: source=$source_distance target=$target_distance" >&2
    exit 1
}

# Check extension version, GiST index, coordinate trigger and trigger execution.
postgis_version="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT extversion || '|' || postgis_lib_version() FROM pg_extension WHERE extname='postgis'")"
[[ "$postgis_version" == "3.7.0|3.7.0" ]] || {
    echo "error: target database PostGIS extension/library mismatch: $postgis_version" >&2
    exit 1
}
index_count="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND tablename='stops' AND indexname='idx_stops_geom' AND indexdef ILIKE '%USING gist%'")"
trigger_count="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT count(*) FROM pg_trigger WHERE tgrelid='public.stops'::regclass AND tgname='trg_stops_set_geom' AND NOT tgisinternal")"
[[ "$index_count" == "1" && "$trigger_count" == "1" ]] || {
    echo "error: spatial index or stop-coordinate trigger is missing (index=$index_count trigger=$trigger_count)" >&2
    exit 1
}
trigger_probe="$(db_exec "$TARGET_DB_CONTAINER" psql --set=ON_ERROR_STOP=1 --username "$DB_USER" \
    --dbname "$TARGET_DB_NAME" --tuples-only --no-align -c \
    "BEGIN; INSERT INTO stops (stop_id, stop_name, lat, lng) VALUES ('MIGRATION_PROBE_17', 'migration probe', 27.700000, 85.300000); SELECT CASE WHEN ST_SRID(geom::geometry)=4326 AND abs(ST_X(geom::geometry)-85.3)<0.000001 AND abs(ST_Y(geom::geometry)-27.7)<0.000001 THEN 'trigger-ok' ELSE 'trigger-failed' END FROM stops WHERE stop_id='MIGRATION_PROBE_17'; ROLLBACK;" \
    | tr -d '\r' | grep -x 'trigger-ok' || true)"
[[ "$trigger_probe" == "trigger-ok" ]] || {
    echo "error: PostGIS 3.7 coordinate trigger did not populate geography correctly" >&2
    exit 1
}

echo "==> cross-version PostgreSQL/PostGIS logical restore rehearsal passed"
echo "    optional geocoder extensions were removed from the disposable clone with RESTRICT only"
echo "    source: PostgreSQL $source_server / PostGIS $source_postgis"
echo "    target: PostgreSQL $target_server / PostGIS $target_postgis"
printf '    imported rows: %s\n' "$source_counts"
echo "    sample geography, ST_Distance, GiST index, trigger, and restricted DB role verified"
