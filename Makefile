# Kathmandu Bus Route Finder -- setup and operations.
#
# Wires together the existing pieces documented across data/scripts/README.md
# and backend/README.md into one command per stage (and one `make setup` for
# all of them, in order). Targets are safe to re-run individually.
#
# First-time setup:  make setup
# Day-to-day:         make up        (build + start the dev stack)
#                     make down      (stop everything)
#                     make test      (backend suite against the running db)
# Production:         make prod-check   (preflight, changes nothing)
#                     make up-prod      (base + prod, no dev overlay)
#                     make backup       (verified, restorable dump)
#
# Which compose files are in play:
#   make up / down      docker compose            -> base + override (dev)
#   make up-prod        docker compose -f base -f prod
# The dev override is auto-loaded by plain `docker compose`, and explicit
# -f flags suppress it, so `up-prod` gets the hardened base with no dev
# ports, no bind mount, and no --reload even though the override file is
# sitting right there.

SHELL := /bin/bash
COMPOSE := docker compose
# Production: explicit -f list, so docker-compose.override.yml is ignored.
PROD_COMPOSE := docker compose -f docker-compose.yml -f docker-compose.prod.yml
ACME_COMPOSE := docker compose -f docker-compose.yml -f docker-compose.acme.yml
# Test-only Redis (dedicated server, loopback port 6380). Explicit -f list,
# so neither the dev override nor the base stack is pulled in.
COMPOSE_TEST := docker compose -f docker-compose.test.yml
DATA_SCRIPTS := data/scripts
PROCESSED_DIR := data/processed
SCRIPTS := scripts

# Root .env holds POSTGRES_PASSWORD / REDIS_PASSWORD, which docker-compose
# interpolates and which the backup scripts read. Sourced (not passed by
# make) so a value containing '#' or spaces survives.
ifneq (,$(wildcard .env))
include .env
export
endif

.PHONY: setup data validate env backend-env db-up backend-env-check migrate import \
        seed-admin osrm osrm-up osrm-route-distances backend-build up down logs psql \
        test test-backend test-frontend lint frontend-install \
        test-redis-up test-redis-down test-redis-guard \
        nginx-check prod-check prod-migrate prod-bootstrap up-prod down-prod backup restore-backup \
        certs renew-certs

## ---------------------------------------------------------------------------
## First-time setup
## ---------------------------------------------------------------------------

## Full first-time bootstrap, in dependency order. `env` comes first because
## docker-compose.yml refuses to start without POSTGRES_PASSWORD and
## REDIS_PASSWORD -- generating them has to happen before the db does, not
## after.
setup: env data validate db-up migrate import osrm osrm-up
	@echo ""
	@echo "Core stack is up. Run 'make seed-admin' to create the first admin login,"
	@echo "then 'make up' to build + start the backend."
	@echo ""
	@echo "Admin credentials: mint a scoped one via the API (POST /admin/login,"
	@echo "then POST /admin/service-credentials). The X-Admin-Api-Key shared"
	@echo "secret is disabled by default and stays disabled in production."

## Create backend/.env and the root .env from their .example templates, with
## real generated secrets. Never overwrites an existing file, and warns if an
## existing one still holds a placeholder.
env backend-env:
	python3 $(SCRIPTS)/gen_backend_env.py

## Fail if either .env is missing a usable secret. Separate from `env` so it
## can be a CI step and a pre-deploy check.
backend-env-check:
	@python3 $(SCRIPTS)/gen_backend_env.py >/dev/null
	@python3 $(SCRIPTS)/check_env.py

## Clean + validate the raw CSVs into data/processed/.
data:
	pip install -q -r $(DATA_SCRIPTS)/requirements.txt
	python $(DATA_SCRIPTS)/clean_data.py --raw-dir data/raw --out-dir $(PROCESSED_DIR)

## Validate the cleaned CSVs (integrity/consistency checks run in CI too).
validate:
	python $(DATA_SCRIPTS)/validate_clean.py --dir $(PROCESSED_DIR)

## Start Postgres/PostGIS only (needed before migrate/import).
## --wait keeps the healthcheck gate honest: migrate/import/seed-admin run
## `compose run --no-deps`, which drops compose's own readiness wiring
## entirely, so a bare `up -d db` racing a fresh pgdata volume regularly
## failed with "the database system is starting up".
db-up:
	$(COMPOSE) up -d --wait db

## Apply Alembic migrations inside the backend image -- no host venv needed.
migrate: db-up
	$(COMPOSE) run --rm --no-deps backend alembic upgrade head

## Load data/processed/*_clean.csv into the DB (no path-editing required).
import: migrate env
	pip install -q -r $(DATA_SCRIPTS)/requirements.txt
	python $(DATA_SCRIPTS)/import_data.py --processed-dir $(PROCESSED_DIR)

## Create the first admin account (interactive).
seed-admin: db-up
	$(COMPOSE) run --rm --no-deps backend python3 -m scripts.seed_admin

## One-time, idempotent OSRM data prep (car + foot profiles).
## Optional: /route-finder works without it, just with road_geometry: null.
osrm:
	backend/scripts/prepare_osrm_data.sh

## Bring up the OSRM routers once their .osrm files exist.
osrm-up: osrm
	$(COMPOSE) up -d osrm osrm-foot

## Populate routes.osrm_distance_km (whole-route road distance) by calling
## OSRM over each active route's full stop sequence. Safe to re-run; only
## fills routes that are still null. Needs the OSRM routers up
## (`make osrm-up`) and the backend image built (`make up` once, or
## `make backend-build`). Pass FORCE=1 to recompute every active route
## (e.g. after a stop-coordinate correction). Invalidates the routes /
## route_detail caches only when a stored value actually changes.
osrm-route-distances: db-up
	$(COMPOSE) run --rm --no-deps backend python3 -m scripts.compute_osrm_route_distances $(if $(FORCE),--force,)

## ---------------------------------------------------------------------------
## Development
## ---------------------------------------------------------------------------

## Build the backend Docker image (installs baked-in pip deps).
backend-build:
	$(COMPOSE) build backend

## Start the full dev stack. Builds the backend image first so local pip deps
## are actually baked in (the bind-mounted app code is what runs, but
## requirements come from the image). Picks up the dev overlay.
up: env osrm backend-build
	$(COMPOSE) up -d

down:
	$(COMPOSE) down

logs:
	$(COMPOSE) logs -f

ps:
	$(COMPOSE) ps

## psql against the dev database, without needing psql installed locally.
psql:
	$(COMPOSE) exec db psql -U ktm_bus -d ktm_bus_route_finder

## ---------------------------------------------------------------------------
## Tests
## ---------------------------------------------------------------------------

## Full backend suite.
##
## Runs against ktm_bus_sectest, NOT the ktm_bus_route_finder that `make up`
## loads with the real dataset. The integration tests create and drop rows --
## stops, routes, service credentials, audit entries -- and pointing them at
## the dev database means a failed or interrupted run leaves that data
## mutated, with no record of what changed. A dedicated database is the
## difference between a test run and an incident. Override with
## TEST_DATABASE_URL if you need a different one; set it to the dev database
## only deliberately.
##
## It also needs the dev stack up (`make up`) for the Postgres port, and the
## disposable database to exist and be migrated:
##   docker exec -it ktm_bus_db psql -U ktm_bus -d postgres \
##     -c "CREATE DATABASE ktm_bus_sectest"
##   cd backend && DATABASE_URL=.../ktm_bus_sectest alembic upgrade head
##
## Redis is NOT taken from the dev stack. The suite runs an autouse fixture
## that invalidates every `respcache:*` key, and the app's response cache and
## rate limiter both read REDIS_URL -- so pointing the tests at the
## development Redis (docker-compose.yml's `redis`, host port 6379) would let
## a test run wipe the running stack's cache. TEST_REDIS_URL must therefore
## name a dedicated test server, and the guard below refuses to run without
## one (no silent fallback). Start the disposable Redis this repo ships:
##   make test-redis-up
##   export TEST_REDIS_URL='redis://:test-redis-pass@localhost:6380/0'
## scripts/check_test_redis.py rejects anything resolving to the development
## endpoint (localhost/127.0.0.1/::1/redis on 6379), even on a different
## database index. The validated endpoint is exported to pytest as REDIS_URL
## so the app, cache and rate limiter all use it. No credential is printed.
##
## The guard runs with --ping: it dials the validated endpoint (bounded
## timeout, never the development Redis) and aborts BEFORE pytest if the server
## does not answer. Without that, a configured-but-down test Redis would let
## every Redis-backed test skip, turning a broken environment into a green run.
##
## The interpreter is backend/venv/bin/python, not `python3`. The system
## interpreter has no fastapi/networkx/alembic, so `python3 -m pytest` fails
## at collection with an ImportError that looks like a broken repo rather
## than a missing venv. The guard below says which it is.
test: test-backend

test-backend:
	@test -f .env || { echo "missing .env -- run 'make env'" >&2; exit 1; }
	@set -a; . ./.env; set +a; \
	 py=backend/venv/bin/python; \
	 if [ ! -x "$$py" ]; then \
	   echo "missing $$py -- create it and 'pip install -r requirements.txt -r requirements-dev.txt'" >&2; \
	   exit 1; \
	 fi; \
	 db="$${TEST_DATABASE_URL:-postgresql://ktm_bus:$$POSTGRES_PASSWORD@localhost:5432/ktm_bus_sectest}"; \
	 case "$$db" in *ktm_bus_route_finder) \
	   echo "refusing to run the suite against the dev dataset database ($$db)." >&2; \
	   echo "set TEST_DATABASE_URL to a disposable database, e.g. ktm_bus_sectest." >&2; \
	   exit 1 ;; \
	 esac; \
	 if [ -z "$$TEST_REDIS_URL" ]; then \
	   echo "TEST_REDIS_URL is not set; refusing to run the suite against the" >&2; \
	   echo "development Redis. Start the dedicated test Redis and retry:" >&2; \
	   echo "  make test-redis-up" >&2; \
	   echo "  export TEST_REDIS_URL='redis://:test-redis-pass@localhost:6380/0'" >&2; \
	   exit 1; \
	 fi; \
	 "$$py" scripts/check_test_redis.py --ping || exit 1; \
	 echo "backend tests -> $$db (test Redis from TEST_REDIS_URL)"; \
	 cd backend && \
	 DATABASE_URL="$$db" \
	 REDIS_URL="$$TEST_REDIS_URL" \
	 "$$OLDPWD/$$py" -m pytest -v

## Start the dedicated, disposable Redis the backend suite runs against. It is
## a separate server from the development Redis (loopback port 6380, not 6379),
## has no persistence, and is removed by `make test-redis-down`. It is never
## started by `make up` / `make up-prod`.
test-redis-up:
	$(COMPOSE_TEST) up -d redis-test

## Stop and remove the disposable test Redis (and its container).
test-redis-down:
	$(COMPOSE_TEST) down

## Run just the TEST_REDIS_URL guard's own unit tests. Pure Python: needs no
## Redis, no Postgres, and no .env.
test-redis-guard:
	@backend/venv/bin/python -m pytest -v scripts/test_check_test_redis.py

## Frontend lint + tests + production build. No .env needed (Next.js reads
## NEXT_PUBLIC_* at build time, not from this stack).
test-frontend:
	cd frontend && npm run lint && npm test && npm run build

frontend-install:
	cd frontend && npm ci

## ---------------------------------------------------------------------------
## Production
## ---------------------------------------------------------------------------

## Validate all shipped nginx configurations with temporary test certificates.
## The temporary certificate tree mirrors Certbot's real live/current layout.
nginx-check:
	@set -euo pipefail; \
	tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	mkdir -p "$$tmp/letsencrypt/live/current" "$$tmp/webroot"; \
	openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
	    -keyout "$$tmp/letsencrypt/live/current/privkey.pem" \
	    -out "$$tmp/letsencrypt/live/current/fullchain.pem" >/dev/null 2>&1; \
	for conf in deploy/nginx.conf deploy/nginx.acme.conf deploy/nginx.https.conf; do \
	  printf '%-28s ' "$$conf"; \
	  docker run --rm --add-host backend:127.0.0.1 \
	    -v "$$PWD/$$conf:/etc/nginx/nginx.conf:ro" \
	    -v "$$PWD/deploy/proxy_params.conf:/etc/nginx/proxy_params.conf:ro" \
	    -v "$$tmp/letsencrypt:/etc/letsencrypt:ro" \
	    -v "$$tmp/webroot:/var/www/certbot:ro" \
	    nginx:1.27-alpine nginx -t 2>&1 | grep -q "test is successful" \
	    && echo ok || { echo FAILED; exit 1; }; \
	done

## Production preflight. Read-only: it does not start or modify production services.
## It checks resolved Compose ports, host/origin inputs, TLS identity, OSRM assets,
## nginx syntax, and the app's own production validator.
prod-check: backend-env-check
	@echo "==> production Compose model"
	@$(PROD_COMPOSE) config --quiet
	@$(PROD_COMPOSE) config --format json | python3 -c 'import json,sys; s=json.load(sys.stdin)["services"]; p=sorted(int(x["published"]) for x in s["proxy"].get("ports", [])); bad={n:v.get("ports") for n,v in s.items() if n != "proxy" and v.get("ports")}; assert p == [80,443], f"expected only public ports 80 and 443 on proxy, got {p}"; assert not bad, f"non-proxy services publish ports: {bad}"; print("    only proxy publishes ports 80/443")'
	@$(ACME_COMPOSE) config --quiet && echo "    ACME bootstrap Compose model ok"
	@echo "==> public hostname and CORS origins"
	@set -euo pipefail; set -a; . ./.env; set +a; \
	python3 - "$$PUBLIC_HOST" "$$PUBLIC_CORS_ORIGINS" <<'PY'
import ipaddress, re, sys
from urllib.parse import urlsplit
host, raw_origins = sys.argv[1], sys.argv[2]
if not host or host.startswith(("change_me", "example.")) or host in {"localhost", "127.0.0.1"}:
    raise SystemExit("PUBLIC_HOST must be the real public DNS hostname")
try:
    host.encode("idna")
except UnicodeError as exc:
    raise SystemExit(f"PUBLIC_HOST is not a valid IDN hostname: {exc}")
if len(host) > 253 or any(not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label) for label in host.split(".")):
    raise SystemExit("PUBLIC_HOST must be a hostname only, without scheme, port, path or wildcard")
try:
    ipaddress.ip_address(host)
except ValueError:
    pass
else:
    raise SystemExit("PUBLIC_HOST must be a DNS hostname for this HTTP-01 certificate workflow")
origins = [item.strip() for item in raw_origins.split(",") if item.strip()]
if not origins:
    raise SystemExit("PUBLIC_CORS_ORIGINS must contain at least one exact HTTPS origin")
for origin in origins:
    parsed = urlsplit(origin)
    if parsed.scheme != "https" or not parsed.hostname or parsed.path or parsed.query or parsed.fragment or parsed.username or parsed.password:
        raise SystemExit(f"Invalid production CORS origin {origin!r}; use an exact https://origin with no path")
    if parsed.hostname.lower() in {"localhost", "127.0.0.1", "example.com", "example.org", "example.net"}:
        raise SystemExit(f"Production CORS origin is a placeholder or loopback address: {origin!r}")
    try:
        addr = ipaddress.ip_address(parsed.hostname)
    except ValueError:
        addr = None
    if addr and (addr.is_private or addr.is_loopback or addr.is_link_local or addr.is_unspecified):
        raise SystemExit(f"Production CORS origin must not use a private or loopback IP: {origin!r}")
print(f"    hostname and {len(origins)} HTTPS origin(s) look structurally valid")
PY
	@echo "==> certificate files and hostname"
	@test -s deploy/certbot/live/current/fullchain.pem || { echo "missing Certbot live/current/fullchain.pem; run make certs DOMAIN=... EMAIL=..." >&2; exit 1; }
	@test -s deploy/certbot/live/current/privkey.pem || { echo "missing Certbot live/current/privkey.pem; run make certs DOMAIN=... EMAIL=..." >&2; exit 1; }
	@set -a; . ./.env; set +a; \
	openssl x509 -in deploy/certbot/live/current/fullchain.pem -noout -checkhost "$$PUBLIC_HOST" && \
	openssl x509 -in deploy/certbot/live/current/fullchain.pem -noout -checkend 86400
	@echo "==> OSRM MLD data for driving and foot routers"
	@for base in backend/nepal-latest.osrm backend/nepal-latest-foot.osrm; do \
	  for suffix in "" ".properties" ".partition" ".cells" ".mldgr"; do \
	    test -s "$$base$$suffix" || { echo "missing OSRM artefact: $$base$$suffix; run make osrm" >&2; exit 1; }; \
	  done; \
	done
	@echo "    driving and foot MLD artefacts present"
	@echo "==> nginx syntax"
	@$(MAKE) --no-print-directory nginx-check
	@echo "==> build backend and run the app production validator in its image"
	@$(PROD_COMPOSE) build backend
	@$(PROD_COMPOSE) run --rm --no-deps backend python -c 'from app.core.config import get_settings, validate_production_settings; validate_production_settings(get_settings()); print("production settings accepted")'
	@echo
	@echo "prod-check passed. This is a configuration preflight, not a public reachability test."

## Apply database migrations for a production release. A verified local backup
## is taken immediately before schema changes; retain a separate off-host copy.
prod-migrate: prod-check
	$(PROD_COMPOSE) up -d --wait db redis
	$(MAKE) backup
	$(PROD_COMPOSE) run --rm --no-deps backend alembic upgrade head

## First install only: import the committed processed dataset into an empty DB.
## This never truncates; the importer refuses if any target table has rows.
prod-bootstrap: prod-migrate
	$(PROD_COMPOSE) run --rm --no-deps \
	  -v "$(PWD)/data/scripts:/bootstrap/scripts:ro" \
	  -v "$(PWD)/data/processed:/bootstrap/processed:ro" \
	  backend python /bootstrap/scripts/import_data.py \
	    --processed-dir /bootstrap/processed --only-if-empty

## Production release. The development override is excluded by the explicit
## Compose file list. First-time data import remains a separate operation.
up-prod: prod-migrate
	$(PROD_COMPOSE) up -d --build

down-prod:
	$(PROD_COMPOSE) down

## Obtain a Let's Encrypt certificate with an HTTP-only bootstrap proxy.
## Public DNS must point to this host and inbound TCP/80 must reach it.
##   make certs DOMAIN=api.example.com EMAIL=admin@example.com
certs: backend-env-check
	@set -euo pipefail; \
	domain='$(DOMAIN)'; email='$(EMAIL)'; \
	[ -n "$$domain" ] || { echo "usage: make certs DOMAIN=<PUBLIC_HOST> EMAIL=<address>" >&2; exit 2; }; \
	[ -n "$$email" ] || { echo "EMAIL is required for certificate expiry notices" >&2; exit 2; }; \
	set -a; . ./.env; set +a; \
	[ "$$domain" = "$$PUBLIC_HOST" ] || { echo "DOMAIN ($$domain) must equal PUBLIC_HOST ($$PUBLIC_HOST) in .env" >&2; exit 1; }; \
	getent ahosts "$$domain" >/dev/null || { echo "DNS lookup failed for $$domain; configure its public A/AAAA records first" >&2; exit 1; }; \
	mkdir -p deploy/certbot deploy/certbot-webroot; \
	echo "Starting HTTP-only ACME proxy. Ensure public inbound TCP/80 reaches this host."; \
	$(ACME_COMPOSE) up -d --no-deps proxy; \
	docker run --rm \
	  -v "$(PWD)/deploy/certbot:/etc/letsencrypt" \
	  -v "$(PWD)/deploy/certbot-webroot:/var/www/certbot" \
	  certbot/certbot certonly --webroot -w /var/www/certbot \
	    --cert-name "$$domain" -d "$$domain" --email "$$email" \
	    --agree-tos --no-eff-email --non-interactive; \
	test -s "deploy/certbot/live/$$domain/fullchain.pem"; \
	test -s "deploy/certbot/live/$$domain/privkey.pem"; \
	if [ -e deploy/certbot/live/current ] && [ ! -L deploy/certbot/live/current ]; then \
	  echo "deploy/certbot/live/current exists and is not a symlink; refusing to replace it" >&2; exit 1; \
	fi; \
	ln -sfn "$$domain" deploy/certbot/live/current; \
	echo "Certificate issued. Run make prod-check and make up-prod to activate HTTPS."

## Schedule this target twice daily with cron or systemd on the production host.
## Certbot reuses the saved webroot path and Nginx is reloaded after renewal.
renew-certs:
	docker run --rm \
	  -v "$(PWD)/deploy/certbot:/etc/letsencrypt" \
	  -v "$(PWD)/deploy/certbot-webroot:/var/www/certbot" \
	  certbot/certbot renew --quiet
	$(PROD_COMPOSE) exec -T proxy nginx -s reload

## ---------------------------------------------------------------------------
## Backup / restore
## ---------------------------------------------------------------------------

## Verified, restorable, timestamped dump into backups/ (gitignored).
## Copies off this machine -- a backup on the same disk as the database is
## not a backup.
backup:
	$(SCRIPTS)/backup.sh

## Restore a dump. Refuses to overwrite a non-empty database unless
## FORCE_REPLACE=1, and takes a safety backup first when it does.
##   make restore-backup FILE=backups/ktm_bus_route_finder-....dump
##   DB_NAME=ktm_bus_scratch make restore-backup FILE=... --dry-run
restore-backup:
	@test -n "$(FILE)" || { echo "usage: make restore-backup FILE=<path>" >&2; exit 2; }
	$(SCRIPTS)/restore.sh FILE="$(FILE)" $(if $(DB_NAME),DB_NAME=$(DB_NAME),) $(ARGS)
