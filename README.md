# Kathmandu Bus Route Finder

A web-based public transport navigation system for the Kathmandu Valley. Riders enter an origin and destination stop and get a direct or multi-transfer bus route — with road-following geometry, walking connections, and historical traffic-congestion overlays — rendered on an interactive map.

BE Minor Project — Department of Electronics & Computer Engineering, IOE Pulchowk Campus.

**Team:** Dinesh Bhatta (080BCT025) · Dipesh S Saud (080BCT026) · Janak S Pujara (080BCT035)

## Overview

Kathmandu's public bus network has no unified digital route-finding tool — riders rely on word of mouth or informal route lists. This project builds a searchable, map-based route finder: pick an origin and destination stop (by name, or by detecting your current location), and the app returns the best route — direct where possible, with a single walking transfer otherwise — drawn on a Leaflet map with real road/footpath geometry from OSRM.

## Features

- Bus stop search with autocomplete
- Direct route search between two stops
- Single and Multi-transfer route search (walking connection between nearby stops) when no direct route exists
- Origin/destination swap
- Current-location detection, with nearby-stop selection based on it
- Walking path from the user's location (or a chosen point) to the nearest stop
- Interactive Leaflet map: colored polylines per route leg (dashed for walking transfers), distinct origin/destination/transfer markers, and a legend
- Road-following route geometry via OSRM (falls back to straight-line segments if OSRM is unavailable)
- Historical traffic-congestion overlay — a toggleable panel showing free-flow/moderate/heavy congestion by day-of-week and time-of-day bucket, colored on the map
- Congestion-aware routing (`avoid_congestion`) and up to 2 route alternatives (`include_alternatives`) on `/route-finder`, alongside the primary result
- Distance-banded fare lookup (`GET /fare`), returned automatically alongside every `/route-finder` result
- FastAPI backend with NetworkX-based graph routing
- PostgreSQL + PostGIS spatial data layer
- Admin data-entry API and browser UI for stops, routes, route-stop ordering, and route status, gated by either a shared admin API key or a per-admin JWT login

There is no real-time GPS bus tracking or live schedules in the running app — see [Known Limitations](#known-limitations).

## System Architecture

```mermaid
flowchart LR
    U[User] --> FE[Next.js / React frontend]
    FE --> BE[FastAPI backend]
    BE --> DB[(PostgreSQL + PostGIS)]
    BE --> NX[NetworkX routing graph]
    BE --> OSRM[OSRM driving + foot instances]
```

The frontend calls the FastAPI backend over REST. The backend builds an in-memory NetworkX graph from the `stops`/`routes`/`route_stops` tables to find direct or multi-transfer paths (with optional `via` waypoints and a `max_transfers` cap), then optionally enriches each ride leg with road-following geometry from OSRM before returning the result. Ride legs are recorded in the background afterwards to build up the historical congestion dataset. The graph is cached in memory per worker process and rebuilt lazily: a `graph_meta` table holds a version counter that every admin write bumps, and every request cheaply checks it against what the current process last built from -- so cache invalidation works correctly even across multiple worker processes/replicas, not just the one that happened to handle a given admin write.

## Tech Stack

| Layer      | Tech                                  |
|------------|----------------------------------------|
| Frontend   | Next.js 16, React 18, TypeScript, Tailwind CSS, Leaflet.js / react-leaflet |
| Backend    | Python 3.11, FastAPI 0.111, NetworkX 3.3, SQLAlchemy 2.0, Pydantic 2.7, PyJWT + passlib (admin auth) |
| Database   | PostgreSQL 15 + PostGIS 3.4 (via the `postgis/postgis:15-3.4` image — matches `docker-compose.yml` and CI) |
| Routing    | OSRM (separate driving and foot instances, road/walking-network geometry) |
| Migrations | Alembic |

## Project Structure

```
backend/     FastAPI app, SQLAlchemy models, NetworkX routing, Alembic migrations, tests
frontend/    Next.js + TypeScript + Leaflet UI
data/        Raw exports, cleaning/validation scripts, processed CSVs, schema.sql, import_data.py
docs/        Project proposal, Gantt chart, defense materials, architecture diagrams
```

See `backend/README.md` and `frontend/README.md` for the folder-level breakdown of each.

## Prerequisites

- Python 3.11
- Node.js (for Next.js 16 / npm)
- Docker (Postgres/PostGIS, and optionally OSRM)

## Local Development Setup

Fastest path (repo root, uses the `Makefile`):

```bash
git clone https://github.com/080bct026dipesh-beep/my-new-web-app.git
cd my-new-web-app
make setup       # data clean+validate, db up, migrate, CSV import, OSRM prep+up
make seed-admin  # interactive -- create the first admin login
make up          # build + start the backend (db + osrm + backend)

cd frontend && npm install && npm run dev   # separate terminal
```

> **Secrets are generated, not copied.** `make env` creates `.env` and
> `backend/.env` from their `.example` templates with real random
> `POSTGRES_PASSWORD`, `REDIS_PASSWORD`, `ADMIN_API_KEY` and
> `JWT_SECRET_KEY`, at mode `600`. Never copy an example file into place
> and never commit the real ones — a production process refuses to start on
> a placeholder secret, and `make backend-env-check` fails on one. Edit
> `.env` to set `PUBLIC_HOST` and `PUBLIC_CORS_ORIGINS` before deploying;
> everything else has a working development default.

> **Dev reload vs. stable image:** the backend Docker image itself runs a
> *stable* uvicorn (no `--reload`). Local dev hot-reloads through
> `docker-compose.override.yml`, which `docker compose` / `make up` pick up
> automatically — so the API restarts on file edits under `backend/` in dev,
> but a deployment that runs the image directly, or excludes the override
> (`docker compose -f docker-compose.yml up -d`), gets a normal,
> non-restarting process. `make up` always rebuilds the backend image so its
> baked pip deps stay current (the bind-mounted app code runs in dev).

Or step by step, without `make`:

```bash
# 1. Clone
git clone https://github.com/080bct026dipesh-beep/my-new-web-app.git
cd my-new-web-app

# 2. Start Postgres + PostGIS
docker compose up -d db

# 3. Secrets (generates both .env files; do not `cp .env.example .env`)
make env

# 4. Backend
cd backend
python -m venv venv && source venv/bin/activate   # Windows: venv\Scripts\activate
pip install -r requirements.txt -r requirements-dev.txt   # -dev to run pytest locally
alembic upgrade head          # applies the full migration chain (see below)
cd .. && python data/scripts/import_data.py && cd backend  # loads the cleaned CSVs
python3 -m scripts.seed_admin # creates the first admin account
uvicorn app.main:app --reload

# 5. Frontend (separate terminal)
cd frontend
npm install
npm run dev
```

Backend runs at `http://localhost:8000` (interactive docs at `/docs`). Frontend runs at `http://localhost:3000`.

OSRM (road-following geometry) is optional for local dev — see [OSRM](#osrm) below. Full step-by-step commands, including the admin API and OSRM setup, are in `backend/README.md`.

### Running backend on host vs. inside Docker

- **On host** (`uvicorn` run directly, as above): `DATABASE_URL` should point at `localhost` — this is the default in `.env.example`.
- **Inside Docker** (`make up`, or `docker compose up -d backend`): the `backend` service in `docker-compose.yml` already sets `DATABASE_URL` to use the Compose service name `db` as the host, since containers can't reach each other via `localhost`. `make up` rebuilds the backend image before starting (so baked pip deps stay current), and dev hot-reloads via `docker-compose.override.yml` — the image itself defaults to a stable uvicorn (see the note above).

## Database Setup

PostgreSQL/PostGIS creates the empty database (via the `db` service in `docker-compose.yml`); Alembic then manages the schema inside it. These are separate steps:

```bash
docker compose up -d db      # PostgreSQL creates the ktm_bus_route_finder database
cd backend && alembic upgrade head   # Alembic creates/updates the tables inside it
```

Use `alembic upgrade head` on a **new/empty** database. Don't blindly re-run it against a database that already has a migration history you're not sure about — check `alembic current` first, since re-applying isn't idempotent for a database whose state has diverged.

The migration chain currently creates (in order): the initial `stops`, `routes`, `route_stops` schema → replaced by the full schema (`operators`, `stops`, `routes`, `route_stops`, `route_operators`, `route_return_leg_priority`, `fare_rules`) → `admin_users` → `segment_congestion_stats` → drops `route_return_leg_priority` → `graph_meta` (single-row version counter for cross-process routing-graph cache invalidation) → `free_flow_duration_s` on congestion stats → `osrm_distance_km` on routes → `admin_users.created_at` type fix → admin role CHECK → id sequences + backfill → public user accounts (`users`, `route_suggestions`, `suggestion_votes`) → congestion backfill + segment index → `service_credentials` + `admin_audit_log` (head). The authoritative order is `alembic history` / the files in `backend/migrations/versions/`; there is exactly one linear chain, and before adding a new migration `alembic heads` must show the single head noted in AGENTS.md.

```bash
cd backend
alembic upgrade head                          # apply all migrations
alembic revision -m "add fare column"          # create a new migration
alembic downgrade -1                           # roll back one step
```

## OSRM

The backend talks to two independent OSRM instances over HTTP:

- **Driving profile** (`OSRM_BASE_URL`, default `http://localhost:5000`) — road-following geometry for ride legs on `/route-finder`.
- **Foot profile** (`OSRM_FOOT_BASE_URL`, default `http://localhost:5001`) — pedestrian geometry for `/walking-route` ("walk to nearest stop").

Both are optional. If a leg's OSRM call fails or the service is unreachable, `/route-finder` still returns a correct route with `road_geometry: null` for that leg (the frontend falls back to a straight line), and `/walking-route` returns HTTP 502.

Each needs a one-time `.osrm` data extract built from a Nepal OSM export
first (driving and foot use separate extracts, since one `osrm-routed`
process only serves the profile it was extracted with): `make osrm`
(repo root) does this idempotently for both profiles. The verified Nepal PBF
stays in `backend/`; generated extracts and source fingerprints live in
`backend/osrm-data/`. The preprocessor receives only the PBF file, while
router containers mount only the data directory, never the backend source
or `backend/.env`. See
`backend/scripts/prepare_osrm_data.sh` and `backend/README.md` for the
manual `osrm-extract` / `osrm-partition` / `osrm-customize` equivalent if
you're not using `make`. Then `make osrm-up`, or
`docker compose up -d osrm osrm-foot` directly.

## Running the Application

```bash
# Backend
cd backend
uvicorn app.main:app --reload   # host dev; inside Docker use `make up` instead

# Frontend
cd frontend
npm run dev
```

## API

Interactive OpenAPI/Swagger docs are available at `http://localhost:8000/docs` once the backend is running. Key endpoints (see `backend/app/api/`):

| Method | Path | Purpose | Auth |
|---|---|---|---|
| GET | `/health` | Liveness check | — |
| GET | `/stops` | List stops | — |
| GET | `/stops/nearby` | Nearest stops to a lat/lng | — |
| GET | `/routes` | List routes | — |
| GET | `/routes/{route_id}` | Route detail | — |
| GET | `/routes/{route_id}/stops` | Ordered stops on a route | — |
| GET | `/route-finder` | Find a route between an origin and destination `stop_id` (direct, else multi-transfer up to `max_transfers`, with optional `via` waypoints; `avoid_congestion`/`include_alternatives` query params) | — |
| GET | `/walking-route` | Foot-profile route between two coordinates (e.g. to the nearest stop) | — |
| GET | `/fare` | Distance-banded fare lookup | — |
| GET | `/congestion` | Historical congestion by day-of-week / hour-bucket (defaults to now, Nepal time) | — |
| GET | `/congestion/buckets` | The fixed set of valid hour buckets | — |
| POST | `/stops` | Create a stop | `require_admin` |
| POST | `/routes` | Create a route | `require_admin` |
| POST | `/routes/{route_id}/stops` | Append a stop to a route | `require_admin` |
| DELETE | `/routes/{route_id}/stops/{sequence_no}` | Remove a stop and resequence | `require_admin` |
| PATCH | `/routes/{route_id}/stops/order` | Reorder a route's stops (permutation of current `sequence_no` values) | `require_admin` |
| PATCH | `/routes/{route_id}/status` | Update a route's status | `require_admin` |
| POST | `/graph/reload` | Force-rebuild the cached routing graph | `require_admin` |
| POST | `/admin/login` | Log in an `AdminUser`, returns a JWT | — |

`require_admin` accepts a bearer JWT from `POST /admin/login`, a scoped service credential (`Authorization: SvcKey <key_id>.<secret>`), or — only when `ALLOW_LEGACY_SHARED_ADMIN_KEY=true` (refused in production) — the legacy shared `X-Admin-Api-Key` header. Each guard also checks a specific permission. See [Admin/Data Management](#admindata-management) below.

## Routing Algorithm

For a given origin/destination `stop_id` pair, `backend/app/routing/pathfinder.py`:

1. **Direct route search** — scans every active route for one that contains both stops (checking all occurrences, so loop routes work correctly), and, if the route is marked bidirectional, both directions of travel. If more than one direct route qualifies, the shortest by distance wins. A direct route always wins over a multi-route path.
2. **Transfer search (fallback)** — if no direct route exists, falls back to a NetworkX Dijkstra shortest-path search over a graph where each ride node is `(stop_id, route_id, sequence_no)` (so repeated stops on loop routes stay distinct), with `board`/`alight`/`ride` edges per route and `walk` edges between different physical stops within `INTERCHANGE_DISTANCE` (200 m) of each other. Boarding a route costs a fixed `TRANSFER_PENALTY` (3000, in the same distance units as edge weights) so Dijkstra prefers fewer transfers over marginal distance savings.
3. **Geometry** — each ride leg's stop sequence is sent to OSRM as waypoints (thinned to a minimum 80 m spacing to avoid OSRM zig-zagging between nearly-adjacent stops) to get road-following polylines; walking transfer legs are rendered as straight lines by the frontend.
4. **Congestion recording** — after the response is sent, each ride leg with real OSRM geometry is recorded as a sample into `segment_congestion_stats`, bucketed by day-of-week and 3-hour time bucket (Nepal time), feeding the `/congestion` endpoint.

The routing graph is cached per worker process and rebuilt automatically whenever a `graph_meta.version` bump (from any admin write that changes graph shape, or a manual `/graph/reload` call) is newer than what that process last built from -- see [System Architecture](#system-architecture) above.

## Data Pipeline

```
data/raw/  →  scripts/clean_data.py  →  data/processed/*_clean.csv  →  schema.sql + scripts/import_data.py  →  PostgreSQL/PostGIS  →  routing graph
```

`scripts/clean_data.py` removes orphaned `route_stops`, re-sequences stop order per route, recomputes each route's `start_stop_id`/`end_stop_id`/`total_stops`, resolves or nulls `operator_id`, flags distance outliers, and checks for orphan `route_operators`/`operators` pairs — writing validated CSVs plus a `processed/report.md` describing exactly what changed. `scripts/validate_clean.py` re-runs the same integrity checks against the CSVs with no database required. `schema.sql` then builds the schema (via Alembic) and `scripts/import_data.py` loads the CSVs via `COPY` in dependency order, ending with a built-in referential-integrity sanity check. `make data` / `make import` (repo root) run the two scripts for you. See `data/README.md` and `data/scripts/README.md` for full detail and current dataset row counts.

After `make import` — and again after any route-stop change or stop-coordinate correction — populate each active route's real road distance by calling OSRM over its full stop sequence:

```bash
make osrm-route-distances          # needs `make osrm-up`; only fills nulls
make osrm-route-distances FORCE=1  # recompute every active route
```

This writes `routes.osrm_distance_km` and, after each successfully committed batch of changes, invalidates the route-list/route-detail response caches (`GET /routes`, `GET /routes/{route_id}`). With Redis configured (the production default) that clears the shared cache, so a running backend stops serving the old distance immediately; with process-local caching only, it clears the script's own cache and another API process may keep serving stale entries until its route-cache TTL expires. It is a **whole-route** figure — one OSRM request per route — so it can differ from the `/route-finder` per-leg total, which makes one OSRM request per ride leg with its own constraints and transfer/walk handling; it is not the graph/haversine fallback basis either. A route whose OSRM call fails or returns an unusable distance is reported and skipped, never written. See `backend/scripts/compute_osrm_route_distances.py` for the full behavior.

## Testing

Backend tests use **pytest**:

```bash
make test          # the supported path; see below
```

`make test-backend` deliberately runs against a **disposable** database
(`ktm_bus_sectest`), not the `ktm_bus_route_finder` that `make up` loads
with the real dataset. The integration tests create and drop rows, so
pointing them at the dev database means a failed or interrupted run leaves
the dataset mutated with no record of what changed. The target refuses to
run against the dataset database even if you ask it to; override with
`TEST_DATABASE_URL` only if you mean it. It also uses
`backend/venv/bin/python`, not the system `python3`, which has none of the
dependencies installed.

To set that database up once:

```bash
docker compose up -d db
docker exec ktm_bus_db psql -U ktm_bus -d postgres \
  -c "CREATE DATABASE ktm_bus_sectest"
cd backend && DATABASE_URL="postgresql://ktm_bus:$POSTGRES_PASSWORD@localhost:5432/ktm_bus_sectest" \
  alembic upgrade head
```

The suite also needs its **own** Redis, separate from the development one:
an autouse fixture deletes every `respcache:*` key, and the app's response
cache and rate limiter read `REDIS_URL`, so a test run must never reach the
stack's Redis on port 6379. `make test-redis-up` starts a disposable Redis
on a loopback-only port (6380) with no persistence; `make test-redis-down`
removes it:

```bash
make test-redis-up
export TEST_REDIS_URL='redis://:test-redis-pass@localhost:6380/0'
make test-backend
make test-redis-down
```

`make test-backend` refuses to run unless `TEST_REDIS_URL` is set, and
`scripts/check_test_redis.py` rejects anything that resolves to the
development endpoint (`localhost`/`127.0.0.1`/`::1`/`redis` on port 6379,
even on a different database index). The target exports the validated URL to
pytest as `REDIS_URL`, so the app, the response cache and the rate limiter all
use the isolated instance. CI supplies its own disposable `REDIS_URL` service.

To run pytest directly instead, `cd backend && ./venv/bin/python -m pytest -v`
works with no environment overrides: `backend/.env` already points at
`localhost` with a password that `make env` keeps in sync with the root
`.env`. With no `TEST_REDIS_URL` or `REDIS_URL` set, the Redis-specific tests
skip cleanly rather than falling back to the development Redis.

- `tests/test_routing.py`, `tests/test_pathfinder_alternatives.py`, `tests/test_stop_positioning_adversarial.py` — unit tests for graph construction, the pathfinder (bidirectional/one-directional edges, transfer edges, direct-vs-transfer preference, graph caching, route alternatives), and the stop-placement heuristics (closed-loop / ring-road routes, snap-radius-constrained failures, monotonic-cursor regressions), no database required.
- `tests/test_congestion_weight_fn.py`, `tests/test_duration_weight_fn.py`, `tests/test_congestion_zones.py` — unit tests for the congestion-aware and estimated-duration edge-weighting functions used by `avoid_congestion` and the `fastest_estimated` alternative.
- `tests/test_stops.py`, `tests/test_stops_api.py`, `tests/test_route_finder_api.py`, `tests/test_route_geometry_api.py`, `tests/test_admin_route_status.py` — integration tests against a live database; they skip cleanly if Postgres isn't reachable (`docker compose up -d db` + `alembic upgrade head` first).
- `tests/test_admin_auth_api.py`, `tests/test_fare_api.py`, `tests/test_admin_crud_api.py` — self-contained coverage for `POST /admin/login` (including the 10/minute rate limit and timing-safe error parity), `GET /fare` band matching, and the admin data-entry endpoints (`POST /stops`, `POST /routes`, `POST /routes/{id}/stops`, `DELETE /routes/{id}/stops/{seq}`, `PATCH /routes/{id}/stops/order`), each creating and tearing down its own fixtures rather than depending on the shipped dataset.
- CI (`.github/workflows/ci.yml`) runs the full suite against a real `postgis/postgis:15-3.4` container on every PR.

Frontend tests use **Vitest + React Testing Library**:

```bash
cd frontend
npm test          # single run, used in CI
npm run test:watch
```

Covers `lib/` (pure helpers plus the `fetch` wrapper in `lib/api.ts`, with `fetch` mocked) and `hooks/` (via `renderHook`, with `lib/api` mocked) — see `frontend/README.md` for the full breakdown. CI's `frontend-checks` job runs `npm test` between lint and build.

The data pipeline also has its own CI job, `data-pipeline-tests`: it runs `data/scripts/test_clean_data.py`, then re-runs `clean_data.py --fail-on-verify-error` and `validate_clean.py` against the committed raw data on every PR, so a regression in the cleaning/validation logic can't slip in unnoticed.

## Environment Variables

### `backend/.env` — host runs (`uvicorn`, `pytest`)

Created by `make env` from `backend/.env.example`. Compose ignores the
host-specific values here and supplies container addresses instead.

| Variable | Required | Purpose |
|---|---|---|
| `DATABASE_URL` | Yes | Postgres connection string. The password must equal the root `.env`'s `POSTGRES_PASSWORD`; `make env` keeps them in sync and `make backend-env-check` reports drift. |
| `CORS_ORIGINS` | No (defaults to the local Next.js dev origin) | Comma-separated allowed frontend origins. Production requires `https://`. |
| `JWT_SECRET_KEY` | Yes (no default) | Signs `AdminUser` login JWTs. Anyone holding it can mint a token for any admin account. |
| `ADMIN_API_KEY` | Yes (no default) | Legacy shared key. Only consulted when `ALLOW_LEGACY_SHARED_ADMIN_KEY=true`, which production refuses. Must still be a real value so the check cannot be bypassed by flipping the flag later. |
| `REDIS_URL` | No | Shared response cache and rate-limit store. Unset means an in-process cache and a per-worker rate limiter — fine on a laptop, refused in production. |
| `RATE_LIMIT_REDIS_URL` | No | Put rate-limit counters on a different Redis database than the cache, so cache eviction cannot reset login limits. |
| `OSRM_BASE_URL` | No (defaults to `http://localhost:5000`) | Driving-profile OSRM instance |
| `OSRM_FOOT_BASE_URL` | No (in code, falls back to `OSRM_BASE_URL` if unset) | Foot-profile OSRM instance |

### `.env` — deployment

Created by `make env` from `.env.example`. Read by Compose, not by the app.

| Variable | Required | Purpose |
|---|---|---|
| `POSTGRES_PASSWORD` | Yes | Database password. Compose refuses to start without it. |
| `REDIS_PASSWORD` | Yes | Redis `--requirepass` password. |
| `PUBLIC_HOST` | For production | The hostname served, passed to the backend as `TRUSTED_HOSTS`. |
| `PUBLIC_CORS_ORIGINS` | For production | The exact `https://` frontend origin. |
| `ENVIRONMENT` | No (defaults to `development`) | `development`, `production` or `test` only. The prod overlay sets `production` itself. |
| `TRUST_PROXY_HEADERS` | No (defaults to `false`) | Only `true` when the sole path to the backend is through nginx. |
| `HTTP_PORT` | No (defaults to `80`) | Host port for the nginx ingress. |
| `TEST_REDIS_URL` | For `make test-backend` | Dedicated test Redis for the backend suite. Read by the Makefile, not Compose; the target refuses to run without it and rejects the development endpoint. |

Both files are gitignored, must stay mode `600`, and are never committed.

## Authentication and Authorization

Three credential types, in descending order of preference:

1. **Admin JWT** — `POST /admin/login` with a person's `AdminUser` account
   (seeded via `python3 -m scripts.seed_admin`) returns
   `Authorization: Bearer <token>`. Attributable to one person, and the
   only credential the browser `/admin` UI uses. The token is **stateless
   and cannot be revoked before it expires** (default 60 minutes,
   `ACCESS_TOKEN_EXPIRE_MINUTES`); logging out only deletes it client-side,
   and `JWT_ALGORITHM` is restricted to the HS256/384/512 allowlist (a
   production process refuses to start on anything else, including `none`).
   A stolen token therefore stays valid until expiry — an accepted risk,
   mitigated by the short expiry and the per-request live role/row reload.
   The frontend holds it in `localStorage` (see `PRIVACY.md`), so any script
   running on the page can read it. Use a service credential where
   individual revocation matters.
2. **Service credential** — `POST /admin/service-credentials` mints a scoped
   key, returned once. Send it as
   `Authorization: SvcKey <key_id>.<secret>`. The secret is stored only as a
   SHA-256 hash, is scoped to a subset of permissions, can carry an expiry,
   records `last_used_at`, and is individually revocable. Use this for ETL
   and other unattended callers.
3. **Legacy shared key** — `X-Admin-Api-Key`. Off unless
   `ALLOW_LEGACY_SHARED_ADMIN_KEY=true`, and **refused at startup in
   production**. It grants the full permission set to anyone holding it,
   cannot be scoped, expires nothing, rotates only with a coordinated
   restart, and appears in audit records only as "a holder of the shared
   key". It exists for existing local scripts; do not build on it.

Permissions are `stops:write`, `routes:write`, `route_stops:write`,
`suggestions:review`, plus admin-only `routes:status` and `graph:reload`.
A service credential may not create, list or revoke other credentials —
that is admin-only, so a leaked scoped key cannot escalate itself.

### Auditing

Successful data mutations write an `admin_audit_log` row in the same
transaction as the change, so an audit record cannot claim something that
was rolled back. Authentication failures and authorization denials are
recorded too, on a best-effort separate connection so that auditing a
rejected request cannot itself fail the request.

This is application-level append-only: it records who did what through the
API, and it is not tamper-proof against someone with direct database
access. Two known gaps:

- Automatic application of a public vote to a suggestion is a `SystemActor`
  mutation and is deliberately **not** written to `admin_audit_log`; only
  the manual review decision is. If you need per-vote attribution, that
  requires a separate vote-event table.
- `last_used_at` on a service credential is best-effort: the update runs in
  its own transaction and a failure is logged rather than raised, so a
  throttled or full database cannot turn a successful request into an error.

## Admin/Data Management

The data-entry endpoints (`POST /stops`, `POST /routes`,
`POST /routes/{id}/stops`, `DELETE /routes/{id}/stops/{seq}`,
`PATCH /routes/{id}/stops/order`, `PATCH /routes/{id}/status`,
`POST /graph/reload`) are behind `require_admin`; the credential types are
described above.

Admin login is rate-limited twice — by nginx and by the application — because
each covers the other's gap. They are not the same limit: through nginx the
tighter bucket binds (3 attempts immediately, then one per 6 seconds), while
direct backend access gets the application's 10 requests/minute. See
`backend/README.md` for the details before changing either.

New `stop_id`/`route_id` values are server-generated, not caller-supplied.
See `backend/README.md` for details.

The frontend exposes a browser-based data-entry UI at `/admin` (reached by navigating there directly; it is deliberately not linked from the public nav bar, which is customer-facing): sign in with the per-admin JWT, then create stops/routes and manage each route's stop sequence (add, in-place reorder, remove) and status from the map app itself. The `DELETE`/`PATCH` methods are why the backend CORS allow-list includes both of those verbs.

## Deployment

The Compose files are layered. Plain Docker Compose loads the development
override automatically. Production and ACME bootstrap commands use explicit
file lists and therefore never load docker-compose.override.yml. The public
proxy uses the same versioned Nginx 1.31.11 Alpine image in production and CI;
the Alpine variant retains the BusyBox `wget` used by its HTTP healthcheck.

| File | Role |
|---|---|
| docker-compose.yml | Hardened base: only the proxy publishes a host port; database, Redis, backend and OSRM are private. |
| docker-compose.override.yml | Development only: loopback ports, backend bind mount and hot reload. |
| docker-compose.acme.yml | Temporary HTTP-only proxy for Let's Encrypt HTTP-01 issuance and renewal. |
| docker-compose.prod.yml | Production TLS proxy and production backend settings. |

### First production installation

Before issuing a certificate, create public DNS A/AAAA records for the API
hostname pointing to the server and allow inbound TCP ports 80 and 443 through
the host firewall and any cloud/network firewall. HTTP-01 validation must be
able to reach port 80 from the public internet; local DNS resolution alone
does not prove that external path works.

    make env
    $EDITOR .env            # set PUBLIC_HOST and PUBLIC_CORS_ORIGINS
    make certs DOMAIN=api.your-real-domain.com EMAIL=admin@your-real-domain.com
    make osrm               # downloads/verifies the Nepal PBF and builds driving + foot MLD data
    make prod-bootstrap     # preflight, backup, migration, guarded import and production startup
    make seed-admin-prod    # create the first production admin login

Before starting the ACME proxy, `make certs` validates the public hostname
and HTTPS CORS origins, confirms DNS resolution, and refuses to overwrite any
existing Certbot lineage or replace a running non-ACME proxy. A failed HTTP-01
request can be retried while the ACME proxy remains running. The target uses
the pinned Certbot v5.12.1 image, serves challenges from
deploy/certbot-webroot/, stores its account, renewal configuration and
certificate lineage under deploy/certbot/, and persists Certbot's working
state/lock directory at deploy/certbot-lib/ (mounted at /var/lib/letsencrypt)
and logs at deploy/certbot-log/ (mounted at /var/log/letsencrypt). It creates
deploy/certbot/live/current as a symlink to the issued certificate lineage;
production Nginx reads live/current/fullchain.pem and live/current/privkey.pem.
Certbot updates the lineage symlinks when renewing. Private keys, renewal
configuration and ACME challenge files are excluded from Git.

prod-bootstrap is a one-time first-install operation. It does not truncate
tables and fails closed if any of the six import target tables already
contain data. It expects the committed data/processed CSVs, which are
validated in CI. It starts the production services after a successful import.
Do not run it as part of an ordinary application update. Run seed-admin-prod
once afterwards to create the first production admin account; this target
uses the production Compose files and never loads the development override.

The production Postgres service also mounts
`deploy/postgres-init/99-harden-ktm-bus.sql` into the official image's
first-initialization directory. On a fresh database volume, this runs after
the PostGIS image initialization, creates a separate `ktm_bus_maintenance`
superuser with no password, and removes all cluster-level privileges from
the `ktm_bus` application login. The maintenance role is used only through
`docker exec` over PostgreSQL's local Unix socket. Host connections require
SCRAM authentication, the role has no password, and the database publishes
no host port. The API receives only the `ktm_bus` credentials and has no
`SUPERUSER`, `CREATEDB`, `CREATEROLE`, replication or row-security-bypass
privileges.

For an existing database volume, `prod-migrate` stops the API and proxy,
inspects the role state, provisions or resets the local-only maintenance
role when the application login is still a superuser, demotes the application
login, and verifies both role attributes and host-auth rules before taking a
backup or applying migrations. An unexpected state fails closed. Backup
backup and restore use the maintenance role so PostGIS extension-owned
schemas are included and can be recreated. Restore runs in one transaction:
ordinary application objects are transferred to `ktm_bus`, while extension
members retain their extension ownership (PostgreSQL does not permit a blanket
ownership reassignment of those objects). CI tests fresh-volume initialization,
restricted-role migrations/import, full backup restore, application-object
ownership transfer, and rejection of maintenance-role TCP authentication.

### Subsequent production releases

    make prod-check
    make up-prod

The preflight is read-only with respect to environment files, certificates,
database contents and running services. Run `make env` explicitly first on a
new host; `make backend-env-check` only inspects the existing secrets and
does not create or rewrite either .env file. The check may build a local
backend Docker image, but it does not start the production stack.

up-prod depends on prod-migrate. The preflight checks the resolved production
Compose model, confirms only the proxy publishes ports 80/443, validates the
certificate hostname and requires at least 30 days of remaining validity,
tests the actual production Nginx TLS configuration with the installed
certificate/private-key pair, validates the Geofabrik PBF checksum and the
OSRM files' source-snapshot fingerprints, checks all required MLD artefacts,
tests the shipped Nginx configurations, builds the backend image, and
executes the same validate_production_settings() function the application
calls at startup. It runs that validator inside the image, so a host-side
backend/venv is not required. Local DNS resolution is checked, but it does
not prove public routing or inbound reachability.

Before the next release on a host with existing OSRM files in `backend/`, run
`make osrm` once to generate the new isolated `backend/osrm-data/` directory
before `make prod-check`. The updated router containers no longer read extracts
from the backend source root.

Before schema changes, the release waits for Postgres/Redis, records
whether both the proxy and API were running, stops the public proxy and API
workers, takes a local backup, validates its archive and restores it into a
temporary database, then applies Alembic migrations. If backup verification
fails, the unchanged API/proxy stack is restarted only when both services
were running before the maintenance window; a first-time install stays
stopped. If a migration itself fails, the old services remain stopped so an
operator can inspect the migration state rather than risk starting old code
against a partially upgraded schema. **Expect API downtime during migrations
and until the new release starts successfully.** The backup scratch restore needs
additional free database storage roughly comparable to another database
copy. It is a same-host restore test, not disaster recovery; copy backups
off-host and periodically test a full application restore in an isolated
environment.

The preflight cannot prove that public DNS, router/NAT forwarding or cloud
firewall rules are correct. Verify external reachability after deployment
from a network outside the server's LAN.

### TLS renewal

Certbot's renewal configuration records the webroot path used for issuance.
Run make renew-certs twice daily using cron or systemd on the production
host. The target renews certificates that are due and reloads production
Nginx. Example cron entry (replace the path):

    17 3,15 * * * cd /path/to/my-new-web-app && make renew-certs

### Database backup and restore

make backup creates a timestamped custom-format archive, validates the
archive table-of-contents, and restores it with `pg_restore --exit-on-error`
into a uniquely named temporary database before publishing the dump or
pruning older backups. The script uses a restrictive umask and preserves the
previous good backups if verification fails. The scratch restore requires
extra free space in the Postgres data volume. `make restore-backup FILE=...`
refuses to overwrite a non-empty database unless `FORCE_REPLACE=1` is
explicitly set, and takes a safety backup first. Before changing the target,
it validates the archive TOC and performs a full restore in a separate
temporary database. The final target restore runs in one transaction, so a
restore error rolls back instead of leaving a partial replacement. The
verification database still requires additional free database storage.

#### Optional encrypted off-host copy

After `make backup` succeeds, use the exact path it prints:

```sh
BACKUP_FILE="$(ls -1t backups/ktm_bus_route_finder-*.dump | head -n1)"
make backup-offsite FILE="$BACKUP_FILE"
```

This requires `age` and `rclone` on the operator host. Configure
`BACKUP_REMOTE` as an existing rclone `remote:path`, set
`BACKUP_AGE_RECIPIENT` to the public age recipient, and set `RCLONE_CONFIG`
to a config file outside the repository with mode `0600` or stricter. These
optional variables are documented in `.env.example`. Do not put the private
age identity on the production host; preserve it separately and test that it
can decrypt a downloaded archive.

The helper encrypts the verified dump before upload, uses rclone's immutable
upload mode, then downloads the object and checks it against the local
ciphertext. It retains the local dump and never deletes remote objects.
Configure provider-side versioning, retention/object-lock and a non-delete
backup credential separately. This upload check is **not** a disaster-recovery
test: before sign-off, download and decrypt from a different machine and run
the normal guarded restore into an isolated database.

### Frontend

There is no frontend service in Compose: the Next.js UI is built and served
separately (on this host or a static host). Its origin must be included in
PUBLIC_CORS_ORIGINS. The API base is inlined into the browser bundle at build
time, so set it before building:

    cd frontend
    NEXT_PUBLIC_API_BASE_URL=https://api.your-real-domain.com npm run build:production

Replace the sample hostname and email above with a domain you control and
that resolves publicly before running either command. Reserved example/test
domains and IP-literal API URLs are rejected by the production checks.
    npm run start

The production build check rejects an unset API base, plain HTTP, IP-literal
or local/reserved hostnames, embedded credentials, and query/fragment
components. It allows a path prefix so a reverse proxy can expose the API
under a subpath. This prevents an HTTPS page from calling a non-public or
mixed-content endpoint. Plain `npm run build` remains available for
non-production compile checks.

## Known Limitations

- **Production database cutover is not approved yet.** Compose still uses the legacy `postgis/postgis:15-3.4` source image (CI reports PostgreSQL 15.8 / PostGIS 3.4.3). The tested PostgreSQL 17.12 / PostGIS 3.7.0 target proves logical-restore compatibility only; PostGIS 3.7.1 has since been released, while the published pinned 17-3.7 image still contains 3.7.0. Do not switch the image or reuse the existing `pgdata` volume. A production change requires an accepted, digest-pinned patched image, a new volume, full `pg_dump`/`pg_restore`, actual extension inventory, and a rehearsed rollback. See [the production database migration gate](docs/production-db-migration-gate.md) for evidence and exact acceptance checks.
- Encrypted off-host backup upload is available as a manual `make backup-offsite FILE=...` operation, but it is not scheduled. Provider-side retention/versioning/object-lock policy is not provisioned by this repository, and a separate-machine download/decrypt/full-restore rehearsal remains outstanding. The local scratch restore only tests archive readability and restore mechanics on the database host.
- Actual public DNS propagation, router/NAT forwarding, firewall ingress, live ACME issuance/renewal and the separately hosted frontend origin are not verified until an operator tests them from outside the production network.
- No real-time bus location/GPS tracking or live schedules — routing is based on the static stop/route dataset, and the congestion overlay is historical (day-of-week/time-bucket averages), not live traffic.
- Route geometry depends on OSRM being reachable; without it, legs fall back to straight-line segments.
- Dataset coverage and field verification vary by record — see `data/README.md` / `data/processed/README.md` for current caveats (e.g. fare figures are a desk estimate, not yet field-verified).
- The application audit log is not tamper-proof against direct database access; see [Auditing](#auditing) for the specific gaps.
- Automatic application of a public vote to a suggestion is not recorded in `admin_audit_log`.
- Rate limiting is per-IP. A shared NAT or egress IP throttles everyone behind it, and a determined attacker can spread requests across source addresses. Treat it as friction, not an access control.
- Accessibility has not been audited against WCAG, and the Leaflet map is not keyboard-operable end to end. Treat both as known gaps; see `frontend/README.md`.

## Future Improvements

Potential future work:

- Real-time bus location tracking
- Live traffic-aware routing (beyond the current historical congestion overlay)
- ETA estimation
- Expanded dataset coverage
- Route reliability metrics

Note: PWA support (installable manifest + app icons, offline-capable app shell,
stale-while-revalidate caching for `/stops` `/routes` `/congestion`) and
mobile responsiveness are already implemented, not future work — see
`frontend/public/sw.js` and `frontend/app/manifest.ts`.

## Team

Dinesh Bhatta (080BCT025) · Dipesh S Saud (080BCT026) · Janak S Pujara (080BCT035) — BE Minor Project, Department of Electronics & Computer Engineering, IOE Pulchowk Campus.

Task ownership and day-to-day workflow are documented in `CONTRIBUTING.md`. Team tasks are tracked in Jira (Scrum board, 3 sprints, 7 epics); see `docs/` for the project proposal and Gantt schedule.

## License

**Code** — MIT. See [`LICENSE`](LICENSE).

**Data** — *not* MIT. The stop, route and operator data is derived from
[OpenStreetMap](https://www.openstreetmap.org/copyright) and is therefore
licensed **ODbL 1.0**, which carries attribution and share-alike obligations
for derived databases. Some fare figures are desk estimates by this project
rather than field-verified data.

These are separate terms and the root `LICENSE` covers only the first. See
[`data/LICENSING.md`](data/LICENSING.md) for the full breakdown, the
unverified items, and what hosting a public instance obliges you to do.

Map data © OpenStreetMap contributors.
