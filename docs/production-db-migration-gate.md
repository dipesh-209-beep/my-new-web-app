# PostgreSQL / PostGIS Production Migration Gate

**Decision as of 2026-12-28: NO-GO for database image cutover.**

The repository now has a successful disposable logical-restore rehearsal from PostgreSQL 15.8 / PostGIS 3.4.3 to PostgreSQL 17.12 / PostGIS 3.7.0. That proves the tested restore path and application schema can cross that version boundary. It does **not** approve the current target image for production: PostGIS 3.7.1 has been released, but the official pinned PostgreSQL 17 image still contains PostGIS 3.7.0.

Do not change the production image or reuse the existing PostgreSQL volume until every gate below is satisfied.

## 1. Evidence and version decision

### Current source image

The base Compose file currently names `postgis/postgis:15-3.4` and mounts the persistent volume at `/var/lib/postgresql/data`.

The CI source image was inspected at runtime and reports PostgreSQL **15.8** / PostGIS **3.4.3**. The official Docker Hub image-layer record identifies PostgreSQL `15.8-1.pgdg110+1` and PostGIS `3.4.3+dfsg-2.pgdg110+1`; the `15-3.4` tag was last pushed about two years ago.

This is behind current supported patch levels. PostgreSQL 15 remains supported, but its current minor is **15.20** (support through 2027-11-11). PostGIS published patch releases on 2026-12-23, including **3.4.7** for the 3.4 series.

### Candidate target tested by CI

The disposable rehearsal pins:

- Image: `postgis/postgis:17-3.7@sha256:188e1d7cc374050c24805fa1e92b97f542dab6ddd402bbfd7eee5e4e6a6afa08`
- Observed PostgreSQL: **17.12**
- Observed PostGIS: **3.7.0**
- Base OS: Debian Trixie

PostgreSQL 17 is a supported major release through 2029-11-08, and 17.12 is its current minor as of this decision. It is a conservative candidate because the repository has already exercised it, without taking on PostgreSQL 18's changed default data-volume path.

However, PostGIS **3.7.1** was released on 2026-12-22. It fixes geography `ST_Intersects`, `ST_DWithin` and `ST_Distance` edge cases near the poles, and geography predicates / GiST, SP-GiST and BRIN index scans that could miss matches at ±180° and the poles. Its release notes call for reindexing affected geography indexes, and for recasting existing stored non-point geometries with meridian/polar vertices before reindexing.

The official `postgis/postgis:17-3.7` tag currently resolves to the digest above and its published image layers still contain PostGIS **3.7.0**, not 3.7.1. Therefore the successful CI rehearsal is **migration-mechanics evidence only**. It is not production image approval.

Primary references:
- [PostgreSQL versioning policy](https://www.postgresql.org/support/versioning/)
- [PostgreSQL 17.12 and 15.20 release announcement](https://www.postgresql.org/about/news/postgresql-187-1712-1616-1520-1425-and-19-rc-2-released-3442/)
- [PostGIS 3.7.1 release notes](https://www.postgis.net/docs/release_notes.html)
- [PostGIS patch releases, including 3.4.7 and 3.7.1](https://postgis.net/2026/12/PostGIS-Patch-Releases/)
- [Official PostGIS Docker image documentation](https://github.com/postgis/docker-postgis)
- [Pinned PostgreSQL 17 / PostGIS 3.7.0 image layers](https://hub.docker.com/layers/postgis/postgis/17-3.7/images/sha256-188e1d7cc374050c24805fa1e92b97f542dab6ddd402bbfd7eee5e4e6a6afa08)
- [Current PostgreSQL 15 / PostGIS 3.4 image layers](https://hub.docker.com/layers/postgis/postgis/15-3.4/images/sha256-3f4a5d48e0be9580ed70ed618cd039ce57bbb2dd113053d3836e28513f1f87cd)

## 2. Production target acceptance criteria

The database image remains unchanged until a candidate meets all of these conditions:

1. PostgreSQL is a supported major/minor release, and PostGIS is the latest available patch release in the selected supported series. For the currently rehearsed PostgreSQL 17 path, require an official, digest-pinned image whose observed `postgis_lib_version()` is at least **3.7.1**. A mutable tag alone is not a production pin.
2. Record the exact manifest digest, architecture, PostgreSQL version, PostGIS extension version, PostGIS library version, and OS/base-image identity. Confirm extension and library versions agree inside the restored application database.
3. The exact candidate digest passes the full disposable migration rehearsal in `scripts/test_postgis_upgrade_rehearsal.sh`. Do not substitute a nearby image, tag, or locally cached image and treat that as equivalent evidence.
4. If a custom image is considered before the official image is rebuilt, first prove that the required PostGIS 3.7.1 package is available for the target Debian Trixie / PGDG repository, pin the package and base-image inputs, build reproducibly, scan it, and run the same rehearsal. Do not mix packages from a different Debian suite or use a `*-master` development image.
5. The resulting database volume path and PostgreSQL entrypoint behavior are checked against the exact image. PostgreSQL 18+ changes the official image's default volume path to `/var/lib/postgresql`; do not carry over the current `/var/lib/postgresql/data` mount without explicitly handling that difference.

## 3. Required extension inventory

PostGIS 3.7 no longer provides `postgis_tiger_geocoder` or `address_standardizer`. Before approving a real database migration, inspect the actual source database, not just CI:

```sql
SELECT extname, extversion
FROM pg_extension
ORDER BY extname;
```

The CI rehearsal removes those optional extensions only from a disposable source clone, using `DROP EXTENSION ... RESTRICT`. This is intentional: `RESTRICT` aborts if another object depends on an extension. Never replace it with `CASCADE` to force a migration through. Inventory any application or user objects depending on those extensions and resolve them explicitly before proceeding.

## 4. Migration method: new volume and logical restore only

The source image predates the current Debian Trixie image family. The official PostGIS Docker project warns that a base-OS / glibc transition can corrupt text indexes and recommends a full `pg_dump` / `pg_restore` into a new database. A PostgreSQL major-version transition also requires a deliberate migration, not mounting an old data directory into a different major-version image.

Required approach:

1. Capture and verify a complete custom-format dump using the local-only `ktm_bus_maintenance` role. Keep a separate off-host copy before the maintenance window.
2. Provision a **new, empty, separately named Docker volume** for the exact accepted target digest. Never mount the old `pgdata` volume into the new image, and never let two PostgreSQL containers write the same volume.
3. Run the repository's production role initialization and confirm `ktm_bus` is a non-superuser while the passwordless maintenance role is only reachable through the database container's local socket.
4. Restore the dump transactionally using the tested restore path. Ordinary application-owned schemas, tables, views, sequences, types and routines must belong to `ktm_bus`; extension members must retain their extension ownership. Do not use blanket `REASSIGN OWNED` across PostGIS extension objects.
5. Confirm the Alembic revision, six imported application-table row counts, key geography values and representative `ST_Distance` results. Verify the GiST index and the stop-coordinate trigger, and perform a real insert/update probe under the application role. The full logical restore recreates indexes on the target, so the restored geography indexes are built using the target PostGIS version. Confirm index validity and run representative spatial queries after restore.
6. Audit every geography index, not just `public.idx_stops_geom`. If any index is retained across an in-place PostGIS upgrade, follow the release notes and `REINDEX` affected geography indexes. For stored non-point geography values with vertices at ±180° or the poles, apply the release-note recast step before reindexing. The current `stops.geom` column is point geography, but other stored geography columns must be inventoried rather than assumed absent.
7. Run application/API smoke tests and verify routing against the restored database before any traffic switch.
8. Keep the old volume untouched through the observation/rollback window. A rollback means starting the old image against the old volume; it does not mean attaching the old image to the migrated volume or vice versa.

The CI rehearsal already checks the logical restore from PostgreSQL 15.8 / PostGIS 3.4.3 into PostgreSQL 17.12 / PostGIS 3.7.0. Once the accepted image provides PostGIS 3.7.1 or later, update the pinned target and exact version assertion in that rehearsal, rerun all checks, and verify that the restored geography index is built under the accepted target version. For an in-place PostGIS upgrade rather than a logical restore, follow the release-specific reindex/recast instructions; that is not the migration method approved here.

## 5. What CI does and does not prove

**Proven in CI:** fresh-volume role initialization; restricted application-role behavior; verified backup archive; scratch restore; transactional restore and application-object ownership; maintenance TCP denial; logical restore across the tested PostgreSQL/PostGIS versions; row-count, geography, distance, index and trigger checks.

**Not proven:** the production database's real extension inventory, the contents and consistency of the real `pgdata` volume, available disk space for a second volume and dump, off-host backup recovery, production write quiescence, or an actual cutover/rollback. Those require a separately authorized production maintenance exercise.

**Current decision: keep `docker-compose.yml` on its existing source image for now; do not declare the database ready for production cutover.** Revisit this gate after an exact PostGIS 3.7.1-or-later PostgreSQL 17 image has been published or a reproducible custom image has been independently validated.
