# Congestion Reference Data: Current Status

**Status:** congestion-aware route ranking is temporarily disabled. The route
finder continues to provide standard route search.

## Why ranking is disabled

The repository audit identified three separate data limitations:

1. The current request path previously wrote OSRM route-duration estimates
   after user searches. Those values describe an OSRM routing-engine result,
   not a bus traversing the road at the selected day and time. The request
   time bucket was not evidence of an actual trip's travel time.
2. A previous demo seeder wrote synthetic durations derived from an
   assumed bus speed and an unverified severity score into the same aggregate
   table. The table does not preserve enough per-row provenance to distinguish
   those values from other upserts. `is_seeded` is only a seed-versus-upsert
   marker; it is not a source label.
3. The geographic severity table used by the former congestion-ranking
   mechanism has no recorded source, collection method, date, or license in
   this repository. Its radius and score-to-ratio conversions are heuristics,
   not empirically calibrated estimates of bus travel time.

For these reasons, the application must not use the current values to change
a passenger's recommended route.

## Current application behavior

- `GET /route-finder` performs standard route search. It does not write
  congestion samples.
- `GET /route-finder?avoid_congestion=true` returns HTTP 503 with a message
  that congestion-aware ranking is temporarily disabled.
- The frontend no longer exposes an "Avoid congested routes" control. It
  explains why congestion-aware ranking is unavailable.
- `GET /congestion` remains a read-only endpoint over existing aggregate
  rows. The UI may display these as derived reference estimates with the
  existing provenance disclaimer. They are not live traffic, measured bus
  travel times, or a verified current congestion feed.
- `backend/scripts/seed_demo_congestion.py` is a deprecated no-write stub.
  Running it exits with an explanatory message.
- `backend/scripts/seed_congestion_stats.py` can still seed OSRM baseline
  estimates. Such values are reference estimates, not measurements, and must
  not be used to enable route ranking without a validated evaluation.

## Existing data is preserved

This code change does not delete, rewrite, or backfill any rows in
`segment_congestion_stats`. Previously stored rows may include baseline
estimates and legacy upserts whose precise source cannot be recovered from
the current schema. The read-only endpoint and UI continue to label the data
as derived. Do not interpret a populated segment or a "free-flow" label as
evidence that the road is currently clear.

The map/reference overlay also has limitations: it uses the per-segment
aggregate endpoint, draws straight lines between stop locations rather than
road geometry, and does not show every input that the former route-ranking
code used. It should not be used as a navigation or safety signal.

## Conditions for re-enabling congestion-aware ranking

Do not remove the API guard or restore the frontend control until the
following claims have evidence:

1. **Source provenance:** every allowed input has a recorded source, owner,
   collection date/method, license/permission, and a reproducible derivation.
2. **Observation identity:** observations are associated with directed,
   adjacent route-stop segments, not merged multi-stop route legs.
3. **Trip-time validity:** timestamps come from actual segment traversal,
   not from the time a person asks the route finder for directions.
4. **Independent samples:** aggregates count distinct trips and preserve
   missing, stale, low-confidence, and insufficient-coverage states.
5. **Contamination controls:** synthetic demo values, OSRM references, and
   field observations use distinct storage/provenance paths. No legacy
   aggregate is silently relabelled as measured.
6. **Evaluation:** a documented holdout evaluation compares the congestion
   ranker against standard route search using independently observed bus
   travel times and reports coverage, errors, and route-choice effects.

Until those conditions are met, the expected behavior is the standard route
finder plus an explicitly caveated reference overlay.
