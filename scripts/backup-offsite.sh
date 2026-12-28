#!/usr/bin/env bash
#
# Encrypt and upload a previously verified local database dump.
#
#   make backup
#   make backup-offsite FILE=backups/ktm_bus_route_finder-....dump
#
# Requires age and rclone on the host. BACKUP_REMOTE must name a configured
# rclone remote:path; BACKUP_AGE_RECIPIENT is a public age recipient. Keep the
# rclone config outside the repository with mode 0600 or stricter. The private
# age identity must be recoverable independently of this host.
#
# This script never deletes remote objects. Configure object versioning and
# retention/immutability at the storage provider; test recovery from another
# machine before relying on this copy for disaster recovery.
set -euo pipefail
umask 077

die() {
    echo "error: $*" >&2
    exit 1
}

FILE="${1:-${FILE:-}}"
BACKUP_REMOTE="${BACKUP_REMOTE:-}"
BACKUP_AGE_RECIPIENT="${BACKUP_AGE_RECIPIENT:-}"
RCLONE_CONFIG="${RCLONE_CONFIG:-${HOME:-}/.config/rclone/rclone.conf}"

[[ -n "$FILE" ]] || die "supply FILE=<verified .dump> (run 'make backup' first)"
[[ ! -L "$FILE" ]] || die "refusing a symlink as the local backup file"
[[ -f "$FILE" && -r "$FILE" && -s "$FILE" ]] || die "FILE must be a readable, non-empty regular file"
case "$FILE" in
    *.dump) ;;
    *) die "FILE must be a verified custom-format .dump archive" ;;
esac

FILE="$(realpath -e -- "$FILE")"
file_mode="$(stat -c '%a' -- "$FILE")"
if (( (8#$file_mode & 077) != 0 )); then
    die "local backup must not be accessible by group or other users (chmod 600)"
fi

[[ -n "$BACKUP_REMOTE" ]] || die "BACKUP_REMOTE must be a configured rclone remote:path"
[[ "$BACKUP_REMOTE" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*:.+ ]] || die "BACKUP_REMOTE must use the rclone remote:path form (not a local path)"
if [[ "$BACKUP_REMOTE" =~ [[:space:]] || "$BACKUP_REMOTE" == *$'\n'* || "$BACKUP_REMOTE" == *$'\r'* ]]; then
    die "BACKUP_REMOTE must not contain whitespace or control characters"
fi
BACKUP_REMOTE="${BACKUP_REMOTE%/}"
remote_path="${BACKUP_REMOTE#*:}"
[[ -n "$remote_path" && "$remote_path" != /* && "$remote_path" != *'//' * ]] || die "BACKUP_REMOTE must use a relative remote path"
IFS='/' read -r -a remote_parts <<< "$remote_path"
for part in "${remote_parts[@]}"; do
    [[ "$part" != "." && "$part" != ".." ]] || die "BACKUP_REMOTE must not contain '.' or '..' path components"
done

[[ -n "$BACKUP_AGE_RECIPIENT" ]] || die "BACKUP_AGE_RECIPIENT must contain the public age recipient"
if [[ "$BACKUP_AGE_RECIPIENT" =~ [[:space:]] || "$BACKUP_AGE_RECIPIENT" == *$'\n'* || "$BACKUP_AGE_RECIPIENT" == *$'\r'* ]]; then
    die "BACKUP_AGE_RECIPIENT must be one recipient without whitespace"
fi

command -v age >/dev/null 2>&1 || die "'age' is required on PATH"
command -v rclone >/dev/null 2>&1 || die "'rclone' is required on PATH"
command -v realpath >/dev/null 2>&1 || die "'realpath' is required"
command -v stat >/dev/null 2>&1 || die "'stat' is required"
command -v mktemp >/dev/null 2>&1 || die "'mktemp' is required"

[[ -f "$RCLONE_CONFIG" && -r "$RCLONE_CONFIG" && ! -L "$RCLONE_CONFIG" ]] || die "RCLONE_CONFIG must name a readable, regular, non-symlink config file"
config_mode="$(stat -c '%a' -- "$RCLONE_CONFIG")"
if (( (8#$config_mode & 077) != 0 )); then
    die "rclone config must not be accessible by group or other users (chmod 600)"
fi
export RCLONE_CONFIG

source_dir="$(dirname "$FILE")"
base_name="$(basename "$FILE")"
tmp_dir="$(mktemp -d "$source_dir/.offsite-backup.XXXXXXXX")"
encrypted="$tmp_dir/$base_name.age"
destination="$BACKUP_REMOTE/$base_name.age"
cleanup() {
    rm -rf -- "$tmp_dir"
}
trap cleanup EXIT

echo "==> encrypting verified archive with age"
age --encrypt --recipient "$BACKUP_AGE_RECIPIENT" --output "$encrypted" "$FILE"
[[ -s "$encrypted" ]] || die "age produced no encrypted output"
chmod 600 "$encrypted"

echo "==> uploading immutable off-host copy"
rclone copyto --immutable --retries 5 --low-level-retries 10 "$encrypted" "$destination"

echo "==> downloading and verifying the remote copy"
rclone check --download --one-way "$encrypted" "$destination"

echo "==> off-host backup encrypted and verified: $destination"
echo "Local source retained: $FILE"
echo "No remote objects were deleted; enforce retention and object protection at the storage provider."
