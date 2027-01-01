#!/usr/bin/env bash
#
# Automated Remote Directory Backup
# Copies one local directory to a remote Linux server using rsync over SSH.
#
# Configure the variables below before running this script.

set -Eeuo pipefail
umask 077

# ------------------------- CONFIGURATION -------------------------

SOURCE_DIR="/var/www/application"

REMOTE_USER="backupuser"
REMOTE_HOST="192.168.1.100"
REMOTE_DIR="/backups/application"

SSH_KEY="${HOME}/.ssh/backup_key"
LOG_DIR="${HOME}/backup-logs"

# ----------------------------------------------------------------

TIMESTAMP="$(date -u '+%Y%m%d_%H%M%S')"
BACKUP_NAME="backup_${TIMESTAMP}"
LOG_FILE="${LOG_DIR}/backup.log"
REPORT_FILE="${LOG_DIR}/${BACKUP_NAME}_report.txt"
LOCK_FILE="${LOG_DIR}/backup.lock"

log() {
    local message="$1"
    printf '[%s UTC] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')" "$message" \
        | tee -a "$LOG_FILE"
}

write_report() {
    local status="$1"
    local details="$2"

    {
        printf 'Backup status: %s\n' "$status"
        printf 'Backup name: %s\n' "$BACKUP_NAME"
        printf 'Execution time (UTC): %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')"
        printf 'Source directory: %s\n' "$SOURCE_DIR"
        printf 'Remote destination: %s@%s:%s/%s/\n' \
            "$REMOTE_USER" "$REMOTE_HOST" "$REMOTE_DIR" "$BACKUP_NAME"
        printf 'Details: %s\n' "$details"
    } | tee "$REPORT_FILE"
}

fail() {
    local reason="$1"
    log "ERROR: $reason"
    write_report "FAILED" "$reason"
    exit 1
}

# Check required local commands.
for command_name in rsync ssh flock; do
    command -v "$command_name" >/dev/null 2>&1 \
        || { printf 'ERROR: Required command not found: %s\n' "$command_name" >&2; exit 1; }
done

# Create the local directory used for logs and reports.
mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"

# Prevent two scheduled/manual runs from executing at the same time.
exec 9>"$LOCK_FILE"
flock -n 9 || {
    log "ERROR: Another backup process is already running."
    exit 1
}

log "Starting backup: $BACKUP_NAME"

# Validate configuration and local source.
[[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]] \
    || fail "Source directory does not exist or is not a directory: $SOURCE_DIR"

[[ -n "$REMOTE_USER" && -n "$REMOTE_HOST" && -n "$REMOTE_DIR" ]] \
    || fail "Remote username, host, and destination directory must be configured."

[[ -r "$SSH_KEY" && -f "$SSH_KEY" ]] \
    || fail "SSH private key is missing or not readable: $SSH_KEY"

# SSH host-key checking is intentionally strict. The remote host must already
# be trusted in ~/.ssh/known_hosts; do not disable this check in production.
SSH_OPTIONS=(
    -i "$SSH_KEY"
    -o BatchMode=yes
    -o ConnectTimeout=10
    -o StrictHostKeyChecking=yes
)

log "Checking SSH connectivity to ${REMOTE_USER}@${REMOTE_HOST}..."

if ! ssh "${SSH_OPTIONS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" true \
    >>"$LOG_FILE" 2>&1; then
    fail "Cannot connect to the remote server. Check network, SSH access, key, and known_hosts."
fi

# Create a unique destination for this run. The remote directory is quoted
# before it is passed to the remote shell.
REMOTE_BACKUP_DIR="${REMOTE_DIR%/}/${BACKUP_NAME}"
printf -v REMOTE_BACKUP_DIR_QUOTED '%q' "$REMOTE_BACKUP_DIR"

log "Creating remote backup directory: ${REMOTE_BACKUP_DIR}"

if ! ssh "${SSH_OPTIONS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" \
    "mkdir -p -- ${REMOTE_BACKUP_DIR_QUOTED}" >>"$LOG_FILE" 2>&1; then
    fail "Could not create the remote backup directory."
fi

# Build a safely shell-escaped SSH command for rsync.
printf -v RSYNC_SSH 'ssh'
for option in "${SSH_OPTIONS[@]}"; do
    printf -v RSYNC_SSH '%s %q' "$RSYNC_SSH" "$option"
done

log "Transferring files with rsync..."

if rsync --archive --compress --partial --human-readable --stats \
    --timeout=60 \
    -e "$RSYNC_SSH" \
    "${SOURCE_DIR%/}/" \
    "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_BACKUP_DIR}/" \
    >>"$LOG_FILE" 2>&1; then

    log "SUCCESS: Backup completed."
    write_report "SUCCESS" "rsync completed successfully. Review the log for transfer statistics."
    log "Backup destination: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_BACKUP_DIR}/"
    log "Report saved to: ${REPORT_FILE}"
else
    fail "rsync reported an error. The remote folder may contain a partial backup; review the log before retrying."
fi

exit 0

