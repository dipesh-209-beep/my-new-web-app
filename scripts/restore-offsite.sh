#!/usr/bin/env bash
#
# Restore a remote encrypted database archive through the repository's guarded
# restore utility. The downloaded plaintext dump is kept only in a private
# temporary directory and is removed on success or failure.
#
#   make restore-offsite REMOTE_FILE=offsite:bucket/path/database-....dump.age
#
# Requires rclone, age, RCLONE_CONFIG and AGE_IDENTITY. Run this on the recovery
# host that has the database container. Keep the age identity separate from
# the backup host and remote storage.
set -euo pipefail
umask 077

die() {
    echo "error: $*" >&2
    exit 1
}

REMOTE_FILE="${1:-${REMOTE_FILE:-}}"
AGE_IDENTITY="${AGE_IDENTITY:-}"
RCLONE_CONFIG="${RCLONE_CONFIG:-${HOME:-}/.config/rclone/rclone.conf}"
BACKUP_DIR="${BACKUP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/backups}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

[[ -n "$REMOTE_FILE" ]] || die "supply REMOTE_FILE=<remote:path/database.dump.age>"
[[ "$REMOTE_FILE" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*:.+\.dump\.age$ ]] || die "REMOTE_FILE must be an rclone remote:path ending in .dump.age"
if [[ "$REMOTE_FILE" =~ [[:space:]] || "$REMOTE_FILE" == *$'\n'* || "$REMOTE_FILE" == *$'\r'* ]]; then
    die "REMOTE_FILE must not contain whitespace or control characters"
fi
remote_path="${REMOTE_FILE#*:}"
[[ "$remote_path" != /* && "$remote_path" != *"//"* ]] || die "REMOTE_FILE must use a relative remote path"
IFS='/' read -r -a remote_parts <<< "$remote_path"
for part in "${remote_parts[@]}"; do
    [[ "$part" != "." && "$part" != ".." ]] || die "REMOTE_FILE must not contain '.' or '..' path components"
done
remote_dir="${REMOTE_FILE%/*}"
[[ "$remote_dir" != "$REMOTE_FILE" ]] || die "REMOTE_FILE must include a remote directory"

[[ -n "$AGE_IDENTITY" ]] || die "AGE_IDENTITY must point to the private age identity used for this archive"
[[ -f "$AGE_IDENTITY" && -r "$AGE_IDENTITY" && ! -L "$AGE_IDENTITY" ]] || die "AGE_IDENTITY must be a readable, regular, non-symlink file"
identity_mode="$(stat -c '%a' -- "$AGE_IDENTITY")"
if (( (8#$identity_mode & 077) != 0 )); then
    die "age identity must not be accessible by group or other users (chmod 600)"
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

mkdir -p "$BACKUP_DIR"
[[ ! -L "$BACKUP_DIR" ]] || die "BACKUP_DIR must not be a symlink"
BACKUP_DIR="$(realpath -e -- "$BACKUP_DIR")"
tmp_dir="$(mktemp -d "$BACKUP_DIR/.offsite-restore.XXXXXXXX")"
encrypted="$tmp_dir/${REMOTE_FILE##*/}"
dump="$tmp_dir/${REMOTE_FILE##*/}"
dump="${dump%.age}"
cleanup() {
    rm -rf -- "$tmp_dir"
}
trap cleanup EXIT

echo "==> downloading encrypted backup from remote storage"
rclone copyto "$REMOTE_FILE" "$encrypted"
[[ -s "$encrypted" ]] || die "remote download produced no encrypted archive"

echo "==> verifying downloaded ciphertext against the remote object"
rclone check --download --one-way "$tmp_dir" "$remote_dir"

echo "==> decrypting archive with the supplied private age identity"
age --decrypt --identity "$AGE_IDENTITY" --output "$dump" "$encrypted"
[[ -s "$dump" ]] || die "decryption produced no database archive"
chmod 600 "$dump"

echo "==> handing decrypted archive to the guarded database restore"
bash "$REPO_ROOT/scripts/restore.sh" "FILE=$dump"

echo "==> off-host database restore completed; temporary plaintext and ciphertext removed"
