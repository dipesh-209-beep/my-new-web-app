-- The image's own ordered PostGIS init scripts run first as the
-- bootstrap user (POSTGRES_USER=ktm_bus_maintenance). PostgreSQL 16+
-- deliberately forbids removing SUPERUSER from that bootstrap identity.
--
-- Keep that bootstrap identity as the passwordless, socket-only operator
-- account. Create a separate ordinary application/migration role and make
-- it own the application database. POSTGRES_PASSWORD is injected into this
-- init process by the official image; psql \getenv + :'app_password' quotes
-- it as a SQL literal without placing it in a command-line argument.
\getenv app_password POSTGRES_PASSWORD

CREATE ROLE ktm_bus
    WITH LOGIN
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS
    PASSWORD :'app_password';

-- Retain bootstrap superuser status; only remove its password. The Compose
-- network requires SCRAM for host connections and the DB port is not
-- published, so this role can be used only through docker exec/local socket.
ALTER ROLE ktm_bus_maintenance WITH LOGIN SUPERUSER PASSWORD NULL;

ALTER DATABASE ktm_bus_route_finder OWNER TO ktm_bus;
