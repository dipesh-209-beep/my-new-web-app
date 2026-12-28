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
OSRM_DATA_DIR="$BACKEND_DIR/osrm-data"
mkdir -p "$OSRM_DATA_DIR"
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

BUILD_DIR=""
run_osrm() {
  docker run --rm -t \
    -v "$BACKEND_DIR/$PBF:/tmp/$PBF:ro" \
    -v "$BUILD_DIR:/data" \
    "$OSRM_IMAGE" "$@"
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
  local staged_output="$BUILD_DIR/$output"
  local source_marker="$OSRM_DATA_DIR/$output.source-md5"

  if [[ "$FORCE" -eq 0 ]] && mld_complete "$OSRM_DATA_DIR/$output" &&
      [[ -s "$source_marker" ]] && [[ "$(cat "$source_marker")" == "$PBF_DIGEST" ]]; then
    echo "-- $label MLD data matches this PBF snapshot, skipping"
    return
  fi

  echo "-- building $label profile in a temporary directory"
  run_osrm osrm-extract -p "$profile" "/tmp/$PBF" --output "/data/$output_base"
  run_osrm osrm-partition "/data/$output"
  run_osrm osrm-customize "/data/$output"

  if ! mld_complete "$staged_output"; then
    echo "error: $label MLD preprocessing did not produce all required files for $staged_output" >&2
    exit 1
  fi
  REBUILT_BASES+=("$output")
}

echo "== OSRM Nepal data preparation (backend/) =="

if [[ "$FORCE" -eq 1 || ! -s "$PBF" ]]; then
  download_pbf
  # A downloaded extract may differ from existing MLD files; force both profiles.
  FORCE=1
elif [[ -s "$PBF_MD5" ]]; then
  echo "-- verifying the saved checksum for $PBF"
  md5sum --check "$PBF_MD5"
else
  echo "error: $PBF exists but its original checksum file is missing." >&2
  echo "       Run this script with --force to download and verify a fresh extract." >&2
  exit 1
fi

# Fingerprint the PBF used to build these outputs. This makes retrying safe if
# a previous build downloaded a new extract but failed before publishing both profiles.
PBF_DIGEST="$(md5sum "$PBF" | awk '{print $1}')"

# Build in a same-filesystem staging directory; do not remove the working data
# until both profiles have been fully generated and checked.
BUILD_DIR="$(mktemp -d "$OSRM_DATA_DIR/.osrm-build.XXXXXX")"
REBUILT_BASES=()
KEEP_BUILD_DIR=0
cleanup_build() {
  if [[ "$KEEP_BUILD_DIR" -eq 1 ]]; then
    echo "WARNING: preserving OSRM rollback files at $BUILD_DIR" >&2
  else
    rm -rf "$BUILD_DIR"
  fi
}
trap cleanup_build EXIT

prepare_profile "$CAR_OSRM" "nepal-latest" /opt/car.lua "driving"
prepare_profile "$FOOT_OSRM" "nepal-latest-foot" /opt/foot.lua "foot"

if [[ "${#REBUILT_BASES[@]}" -gt 0 ]]; then
  BACKUP_DIR="$BUILD_DIR/previous"
  mkdir -p "$BACKUP_DIR"
  backup_ok=1
  for base in "${REBUILT_BASES[@]}"; do
    for existing in "$OSRM_DATA_DIR/$base" "$OSRM_DATA_DIR/$base".*; do
      [[ -e "$existing" ]] || continue
      if ! mv "$existing" "$BACKUP_DIR/"; then backup_ok=0; break; fi
    done
    [[ "$backup_ok" -eq 1 ]] || break
  done
  if [[ "$backup_ok" -ne 1 ]]; then
    restore_ok=1
    for previous in "$BACKUP_DIR"/*; do
      [[ -e "$previous" ]] || continue
      mv "$previous" "$OSRM_DATA_DIR/" || restore_ok=0
    done
    if [[ "$restore_ok" -ne 1 ]]; then
      KEEP_BUILD_DIR=1
      echo "CRITICAL: previous OSRM files remain in $BACKUP_DIR; restore them manually." >&2
    fi
    echo "error: could not stage previous OSRM files; no new data was published" >&2
    exit 1
  fi

  install_ok=1
  for base in "${REBUILT_BASES[@]}"; do
    for generated in "$BUILD_DIR/$base" "$BUILD_DIR/$base".*; do
      [[ -e "$generated" ]] || continue
      if ! mv "$generated" "$OSRM_DATA_DIR/"; then install_ok=0; break; fi
    done
    [[ "$install_ok" -eq 1 ]] || break
    if ! printf '%s\n' "$PBF_DIGEST" > "$OSRM_DATA_DIR/$base.source-md5.tmp"; then
      install_ok=0
      break
    fi
    if ! mv "$OSRM_DATA_DIR/$base.source-md5.tmp" "$OSRM_DATA_DIR/$base.source-md5"; then
      install_ok=0
      break
    fi
  done
  for base in "${REBUILT_BASES[@]}"; do
    mld_complete "$OSRM_DATA_DIR/$base" || install_ok=0
    [[ "$(cat "$OSRM_DATA_DIR/$base.source-md5" 2>/dev/null || true)" == "$PBF_DIGEST" ]] || install_ok=0
  done

  if [[ "$install_ok" -ne 1 ]]; then
    echo "error: publishing new OSRM data failed; restoring the previous files" >&2
    for base in "${REBUILT_BASES[@]}"; do
      rm -f "$OSRM_DATA_DIR/$base" "$OSRM_DATA_DIR/$base".*
    done
    restore_ok=1
    for previous in "$BACKUP_DIR"/*; do
      [[ -e "$previous" ]] || continue
      mv "$previous" "$OSRM_DATA_DIR/" || restore_ok=0
    done
    if [[ "$restore_ok" -ne 1 ]]; then
      KEEP_BUILD_DIR=1
      echo "CRITICAL: rollback incomplete; previous files are preserved at $BACKUP_DIR." >&2
    fi
    exit 1
  fi

  # Existing routers may have old files memory-mapped. Recreate router services
  # only if this Compose project already has either service running.
  REPO_ROOT="$(cd "$BACKEND_DIR/.." && pwd)"
  COMPOSE=(docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml")
  if [[ -n "$("${COMPOSE[@]}" ps -q osrm 2>/dev/null)" || -n "$("${COMPOSE[@]}" ps -q osrm-foot 2>/dev/null)" ]]; then
    if ! "${COMPOSE[@]}" up -d --force-recreate --wait osrm osrm-foot; then
      echo "error: OSRM containers failed to load the new data; restoring the previous data files" >&2
      rollback_ok=1
      for base in "${REBUILT_BASES[@]}"; do
        rm -f "$OSRM_DATA_DIR/$base" "$OSRM_DATA_DIR/$base".*
      done
      for previous in "$BACKUP_DIR"/*; do
        [[ -e "$previous" ]] || continue
        mv "$previous" "$OSRM_DATA_DIR/" || rollback_ok=0
      done
      if [[ "$rollback_ok" -ne 1 ]]; then
        KEEP_BUILD_DIR=1
        echo "CRITICAL: OSRM data rollback was incomplete. Inspect $BACKUP_DIR before proceeding." >&2
      else
        echo "==> previous OSRM data files restored; attempting to restart the previous routers"
        if ! "${COMPOSE[@]}" up -d --force-recreate --wait osrm osrm-foot; then
          KEEP_BUILD_DIR=1
          echo "CRITICAL: previous OSRM files were restored but the router restart also failed." >&2
        fi
      fi
      exit 1
    fi
  fi
fi

echo "== done =="
echo "car:  $OSRM_DATA_DIR/$CAR_OSRM"
echo "foot: $OSRM_DATA_DIR/$FOOT_OSRM"
echo "Both profiles are fingerprinted against the verified source PBF."
echo "Next: make up-prod (production) or docker compose up -d osrm osrm-foot (development)"
