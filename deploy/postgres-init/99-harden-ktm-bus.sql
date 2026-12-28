-- The PostGIS image has already initialized PostGIS in POSTGRES_DB before
-- this late-sorting init file runs. The application role owns this database
-- and its schema objects, but the API does not need PostgreSQL superuser power.
-- CREATEDB remains only because verified backup/restore uses temporary
-- databases. Existing volumes are hardened by the prod-migrate target too.
ALTER ROLE ktm_bus WITH
    LOGIN
    NOSUPERUSER
    CREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS;
