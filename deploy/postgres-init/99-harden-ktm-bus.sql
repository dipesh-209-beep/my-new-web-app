-- The PostGIS image runs its own ordered init scripts before this 99_ file.
-- Keep a separate, passwordless superuser for operator-only tasks executed
-- with docker exec over PostgreSQL's local Unix socket. docker-compose.yml
-- explicitly requires SCRAM for host connections, the DB service publishes
-- no host port, and the API never receives this role's credentials.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ktm_bus_maintenance') THEN
        ALTER ROLE ktm_bus_maintenance WITH LOGIN SUPERUSER PASSWORD NULL;
    ELSE
        CREATE ROLE ktm_bus_maintenance WITH LOGIN SUPERUSER PASSWORD NULL;
    END IF;
END
$$;

-- The API/migration/import role owns the application database and schema
-- objects, but must not administer the cluster or create other databases.
ALTER ROLE ktm_bus WITH
    LOGIN
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS;
