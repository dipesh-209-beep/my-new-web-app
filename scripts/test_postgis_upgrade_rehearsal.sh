#!/usr/bin/env bash
# Disposable, CI-only PostgreSQL/PostGIS major-version restore rehearsal.
#
# Rehearses a real custom-format backup from the current PostgreSQL 15 /
# PostGIS 3.4 service into a fresh PostgreSQL 17 / PostGIS 3.7 container.
# It deliberately creates a NEW empty database with template0; it never mounts
# or reuses the source database's data directory.
#
# Required:
#   FILE                 verified pg_dump -Fc archive from the source DB
#   SOURCE_DB_CONTAINER  running PostgreSQL 15/PostGIS 3.4 source container
#
# Optional:
#   TARGET_IMAGE         immutable image ref (defaults to the reviewed amd64 digest)
#   DB_USER / DB_MAINTENANCE_USER
#   SOURCE_DB_NAME / TARGET_DB_NAME
#
# This is a rehearsal, not a production migration procedure. Production must
# first inventory extensions, architecture, storage, data size and restore
# duration, then rehearse against an actual off-host backup.
set -euo pipefail

: "${FILE:?FILE must point to a verified PostgreSQL custom-format archive}"
: "${SOURCE_DB_CONTAINER:?SOURCE_DB_CONTAINER must identify the running source DB container}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_USER="${DB_USER:-ktm_bus}"
DB_MAINTENANCE_USER="${DB_MAINTENANCE_USER:-ktm_bus_maintenance}"
SOURCE_DB_NAME="${SOURCE_DB_NAME:-${DB_NAME:-ktm_bus_route_finder}}"
TARGET_DB_NAME="${TARGET_DB_NAME:-${SOURCE_DB_NAME}}"
TARGET_DB_CONTAINER="${TARGET_DB_CONTAINER:-ktm_bus_postgis37_rehearsal_ci}"
TARGET_IMAGE="${TARGET_IMAGE:-postgis/postgis:17-3.7@sha256:188e1d7cc374050c24805fa1e92b97f542dab6ddd402bbfd7eee5e4e6a6afa08}"
TARGET_DB_PASSWORD="${TARGET_DB_PASSWORD:-ci-only-postgis-migration-password}"

[[ -r "$FILE" ]] || { echo "error: backup archive is missing or unreadable: $FILE" >&2; exit 1; }
[[ "$SOURCE_DB_CONTAINER" != "$TARGET_DB_CONTAINER" ]] || { echo "error: source and target container names must differ" >&2; exit 2; }
[[ "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ && "$DB_MAINTENANCE_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || {
    echo "error: invalid database role identifier" >&2; exit 2;
}
[[ "$DB_USER" != "$DB_MAINTENANCE_USER" ]] || { echo "error: database roles must be distinct" >&2; exit 2; }

if ! docker ps --format '{{.Names}}' | grep -Fqx -- "$SOURCE_DB_CONTAINER"; then
    echo "error: source database container '$SOURCE_DB_CONTAINER' is not running" >&2
    exit 1
fi
if docker ps -a --format '{{.Names}}' | grep -Fqx -- "$TARGET_DB_CONTAINER"; then
    echo "error: target container '$TARGET_DB_CONTAINER' already exists; refusing to reuse it" >&2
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

# The new image intentionally does not bundle these extensions. They are not
# used by this application, but an existing database that has them installed
# needs a separate, explicit extension migration plan before moving to 3.7.
removed_extensions="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" \
    "SELECT COALESCE(string_agg(extname, ',' ORDER BY extname), '') FROM pg_extension WHERE extname IN ('postgis_tiger_geocoder', 'address_standardizer')")"
if [[ -n "$removed_extensions" ]]; then
    echo "error: source DB has extensions not bundled by PostGIS 3.7: $removed_extensions" >&2
    echo "       use a separately validated extension migration before upgrading" >&2
    exit 1
fi

source_server="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" "SHOW server_version")"
source_postgis="$(psql_scalar "$SOURCE_DB_CONTAINER" "$DB_USER" "$SOURCE_DB_NAME" "SELECT postgis_lib_version()")"
[[ "$source_server" == 15.* ]] || { echo "error: expected PostgreSQL 15 source, got '$source_server'" >&2; exit 1; }

tmp_env="$(mktemp)"
chmod 600 "$tmp_env"
target_started=0
cleanup() {
    if [[ "$target_started" == "1" ]]; then
        docker rm --force --volumes "$TARGET_DB_CONTAINER" >/dev/null 2>&1 || true
    fi
    rm -f "$tmp_env"
}
trap cleanup EXIT

# Use a private env file so the disposable test password is not present in
# the docker CLI's argument list. No host port is published and no named
# volume is created.
cat > "$tmp_env" <<EOF
POSTGRES_USER=$DB_USER
POSTGRES_PASSWORD=$TARGET_DB_PASSWORD
POSTGRES_DB=postgres
POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256
EOF

echo "==> starting disposable target: $TARGET_IMAGE"
docker run --detach --platform linux/amd64 --name "$TARGET_DB_CONTAINER" \
    --env-file "$tmp_env" \
    --volume "$REPO_ROOT/deploy/postgres-init/99-harden-ktm-bus.sql:/docker-entrypoint-initdb.d/99-harden-ktm-bus.sql:ro" \
    "$TARGET_IMAGE" >/dev/null
target_started=1

# Wait for all image init scripts, including PostGIS 3.7 and role hardening,
# rather than merely waiting for the temporary initdb server to accept TCP.
target_ready=""
for _ in $(seq 1 90); do
    target_ready="$(db_exec "$TARGET_DB_CONTAINER" psql --username "$DB_MAINTENANCE_USER" \
        --dbname postgres --tuples-only --no-align -c \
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
target_postgis="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_MAINTENANCE_USER" postgres "SELECT postgis_lib_version()")"
[[ "$target_server" == 17.* ]] || { echo "error: expected PostgreSQL 17 target, got '$target_server'" >&2; exit 1; }
[[ "$target_postgis" == 3.7.0 ]] || { echo "error: expected PostGIS 3.7.0 target, got '$target_postgis'" >&2; exit 1; }

# The official image may initialize PostGIS in its maintenance database.
# Create the application's destination empty from template0 so the dump
# recreates only the application's extension/schema/data on the target.
db_exec "$TARGET_DB_CONTAINER" createdb --username "$DB_MAINTENANCE_USER" \
    --owner "$DB_USER" --template template0 "$TARGET_DB_NAME"

echo "==> restoring source PostgreSQL $source_server / PostGIS $source_postgis archive into PostgreSQL $target_server / PostGIS $target_postgis"
DB_CONTAINER="$TARGET_DB_CONTAINER" DB_NAME="$TARGET_DB_NAME" \
    DB_USER="$DB_USER" DB_MAINTENANCE_USER="$DB_MAINTENANCE_USER" \
    FILE="$FILE" "$REPO_ROOT/scripts/restore.sh"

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

# Compare exact sample geography serialization and rounded geography distance.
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

# Check the new extension version, the spatial index, trigger definition,
# and the actual trigger-generated geography using the restricted app role.
postgis_version="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT extversion || '|' || postgis_lib_version() FROM pg_extension WHERE extname='postgis'")"
[[ "$postgis_version" == "3.7.0|3.7.0" ]] || {
    echo "error: target database PostGIS extension/library mismatch: $postgis_version" >&2
    exit 1
}
index_count="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND tablename='stops' AND indexname='idx_stops_geom' AND indexdef ILIKE '%USING gist%'")"
trigger_count="$(psql_scalar "$TARGET_DB_CONTAINER" "$DB_USER" "$TARGET_DB_NAME" \
    "SELECT count(*) FROM information_schema.triggers WHERE trigger_schema='public' AND trigger_name='trg_stops_set_geom'")"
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
echo "    source: PostgreSQL $source_server / PostGIS $source_postgis"
echo "    target: PostgreSQL $target_server / PostGIS $target_postgis"
printf '    imported rows: %s\n' "$source_counts"
echo "    sample geography, ST_Distance, GiST index, trigger, and restricted DB role verified"
