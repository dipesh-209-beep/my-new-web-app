#!/usr/bin/env bash
# Prepare Nepal driving and foot OSRM MLD datasets for docker-compose.yml.
# The extraction image is pinned to the same digest as the runtime services.
# Geofabrik publishes an MD5 sidecar over HTTPS; preserve it beside the PBF
# so later runs verify this exact snapshot, not a changing "latest" checksum.
#
# Usage:
#   backend/scripts/prepare_osrm_data.sh
#   backend/scripts/prepare_osrm_data.sh --force  # refresh PBF and both profiles

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BACKEND_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$BACKEND_DIR"

FORCE=0
if [[ $# -gt 0 && "$1" == "--force" ]]; then
  FORCE=1
elif [[ $# -gt 0 ]]; then
  echo "usage: $0 [--force]" >&2
  exit 2
fi

PBF="nepal-latest.osm.pbf"
PBF_MD5="$PBF.md5"
PBF_URL="https://download.geofabrik.de/asia/nepal-latest.osm.pbf"
CAR_OSRM="nepal-latest.osrm"
FOOT_OSRM="nepal-latest-foot.osrm"
# Keep this identical to the OSRM image digest in docker-compose.yml.
OSRM_IMAGE="osrm/osrm-backend@sha256:af5d4a83fb90086a43b1ae2ca22872e6768766ad5fcbb07a29ff90ec644ee409"

run_osrm() {
  docker run --rm -t -v "$BACKEND_DIR:/data" "$OSRM_IMAGE" "$@"
}

download_pbf() {
  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' RETURN
  echo "-- downloading Nepal OSM extract and checksum over HTTPS"
  wget --https-only -O "$tmpdir/$PBF" "$PBF_URL"
  wget --https-only -O "$tmpdir/$PBF_MD5" "$PBF_URL.md5"
  (cd "$tmpdir" && md5sum --check "$PBF_MD5")
  mv "$tmpdir/$PBF" "$PBF"
  mv "$tmpdir/$PBF_MD5" "$PBF_MD5"
  trap - RETURN
  rmdir "$tmpdir"
}

mld_complete() {
  local base="$1"
  local suffix
  for suffix in "" ".properties" ".partition" ".cells" ".mldgr"; do
    [[ -s "$base$suffix" ]] || return 1
  done
}

prepare_profile() {
  local output="$1"
  local output_base="$2"
  local profile="$3"
  local label="$4"

  if [[ "$FORCE" -eq 0 ]] && mld_complete "$output"; then
    echo "-- $label MLD data is complete, skipping"
    return
  fi

  echo "-- rebuilding $label profile (incomplete outputs or --force)"
  rm -f "$output" "$output".*
  if [[ "$label" == "driving" ]]; then
    run_osrm osrm-extract -p "$profile" "/data/$PBF"
  else
    run_osrm osrm-extract -p "$profile" "/data/$PBF" --output "/data/$output_base"
  fi
  run_osrm osrm-partition "/data/$output"
  run_osrm osrm-customize "/data/$output"

  if ! mld_complete "$output"; then
    echo "error: $label MLD preprocessing did not produce all required files for $output" >&2
    exit 1
  fi
}

echo "== OSRM Nepal data preparation (backend/) =="

if [[ "$FORCE" -eq 1 || ! -s "$PBF" ]]; then
  download_pbf
elif [[ -s "$PBF_MD5" ]]; then
  echo "-- verifying the saved checksum for $PBF"
  md5sum --check "$PBF_MD5"
else
  echo "error: $PBF exists but its original checksum file is missing." >&2
  echo "       Run this script with --force to download and verify a fresh extract." >&2
  exit 1
fi

prepare_profile "$CAR_OSRM" "nepal-latest" /opt/car.lua "driving"
prepare_profile "$FOOT_OSRM" "nepal-latest-foot" /opt/foot.lua "foot"

echo "== done =="
echo "car:  $BACKEND_DIR/$CAR_OSRM"
echo "foot: $BACKEND_DIR/$FOOT_OSRM"
echo "Next: make up-prod (production) or docker compose up -d osrm osrm-foot (development)"
