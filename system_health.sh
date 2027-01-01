#!/usr/bin/env bash
#
# Linux System Health Monitoring Script
# Checks CPU, memory, disk usage, process count, and required processes.
# Alerts are printed to the console and appended to a log file.

set -Eeuo pipefail
umask 077

# ------------------------- CONFIGURATION -------------------------

CPU_THRESHOLD=80             # Alert when CPU usage is greater than this %
MEMORY_THRESHOLD=80           # Alert when memory usage is greater than this %
DISK_THRESHOLD=80             # Alert when any monitored filesystem is greater than this %
PROCESS_COUNT_THRESHOLD=300  # Alert when total process count is greater than this

# Filesystem mount points to monitor. "/" is the root filesystem.
MOUNT_POINTS=("/")

# Optional: list important process names that must be running.
# Example: REQUIRED_PROCESSES=("sshd" "cron")
# Leave empty if no specific process is required.
REQUIRED_PROCESSES=()

LOG_DIR="${HOME}/system-health-logs"
LOG_FILE="${LOG_DIR}/system-health.log"

# ----------------------------------------------------------------

mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log() {
    local level="$1"
    shift
    printf '[%s] [%s] %s\n' "$(timestamp)" "$level" "$*" | tee -a "$LOG_FILE"
}

alert() {
    log "ALERT" "$*"
}

info() {
    log "INFO" "$*"
}

# Validate thresholds so configuration errors are caught early.
for threshold in "$CPU_THRESHOLD" "$MEMORY_THRESHOLD" "$DISK_THRESHOLD"; do
    if ! [[ "$threshold" =~ ^[0-9]+$ ]] || (( threshold < 1 || threshold > 100 )); then
        printf 'ERROR: CPU, memory, and disk thresholds must be integers from 1 to 100.\n' >&2
        exit 2
    fi
done

if ! [[ "$PROCESS_COUNT_THRESHOLD" =~ ^[0-9]+$ ]] || (( PROCESS_COUNT_THRESHOLD < 1 )); then
    printf 'ERROR: PROCESS_COUNT_THRESHOLD must be a positive integer.\n' >&2
    exit 2
fi

for command_name in awk df ps sleep; do
    command -v "$command_name" >/dev/null 2>&1 || {
        printf 'ERROR: Required command not found: %s\n' "$command_name" >&2
        exit 2
    }
done

ALERT_COUNT=0

# Calculate CPU utilization by sampling /proc/stat twice.
# The first line contains cumulative CPU time counters.
read_cpu_counters() {
    awk '/^cpu / {
        total = 0
        for (i = 2; i <= NF; i++) total += $i
        idle = $5 + $6
        print total, idle
        exit
    }' /proc/stat
}

cpu_before="$(read_cpu_counters)"
if [[ -z "$cpu_before" ]]; then
    log "ERROR" "Unable to read CPU counters from /proc/stat."
    exit 2
fi

sleep 1

cpu_after="$(read_cpu_counters)"
if [[ -z "$cpu_after" ]]; then
    log "ERROR" "Unable to read CPU counters from /proc/stat."
    exit 2
fi

read -r total_before idle_before <<< "$cpu_before"
read -r total_after idle_after <<< "$cpu_after"

total_delta=$((total_after - total_before))
idle_delta=$((idle_after - idle_before))

if (( total_delta <= 0 || idle_delta < 0 )); then
    log "ERROR" "Invalid CPU counter sample; cannot calculate CPU usage."
    exit 2
fi

cpu_usage="$(awk -v total="$total_delta" -v idle="$idle_delta" \
    'BEGIN { printf "%.1f", (1 - idle / total) * 100 }')"

info "CPU usage: ${cpu_usage}% (threshold: ${CPU_THRESHOLD}%)"

if awk -v usage="$cpu_usage" -v threshold="$CPU_THRESHOLD" \
    'BEGIN { exit !(usage > threshold) }'; then
    alert "CPU usage is above threshold: ${cpu_usage}% > ${CPU_THRESHOLD}%"
    ((ALERT_COUNT += 1))
fi

# Calculate memory usage using MemTotal and MemAvailable.
# MemAvailable is a better estimate of memory available to applications
# than MemFree because it includes reclaimable cache/buffers.
memory_values="$(awk '
    /^MemTotal:/ { total = $2 }
    /^MemAvailable:/ { available = $2 }
    END {
        if (total > 0) {
            used = total - available
            printf "%.1f %d %d", (used / total) * 100, used, total
        }
    }
' /proc/meminfo)"

if [[ -z "$memory_values" ]]; then
    log "ERROR" "Unable to calculate memory usage from /proc/meminfo."
    exit 2
fi

read -r memory_usage memory_used_kb memory_total_kb <<< "$memory_values"

info "Memory usage: ${memory_usage}% (threshold: ${MEMORY_THRESHOLD}%)"

if awk -v usage="$memory_usage" -v threshold="$MEMORY_THRESHOLD" \
    'BEGIN { exit !(usage > threshold) }'; then
    alert "Memory usage is above threshold: ${memory_usage}% > ${MEMORY_THRESHOLD}%"
    ((ALERT_COUNT += 1))
fi

# Check disk usage for each configured mount point.
for mount_point in "${MOUNT_POINTS[@]}"; do
    if [[ ! -d "$mount_point" ]]; then
        alert "Configured mount point does not exist: $mount_point"
        ((ALERT_COUNT += 1))
        continue
    fi

    disk_usage="$(df -P "$mount_point" | awk 'NR == 2 { gsub(/%/, "", $5); print $5 }')"

    if ! [[ "$disk_usage" =~ ^[0-9]+$ ]]; then
        alert "Unable to determine disk usage for mount point: $mount_point"
        ((ALERT_COUNT += 1))
        continue
    fi

    info "Disk usage for ${mount_point}: ${disk_usage}% (threshold: ${DISK_THRESHOLD}%)"

    if (( disk_usage > DISK_THRESHOLD )); then
        alert "Disk usage is above threshold on ${mount_point}: ${disk_usage}% > ${DISK_THRESHOLD}%"
        ((ALERT_COUNT += 1))
    fi
done

# Count processes visible to the current user. Use ps rather than parsing
# process names from command output, which can contain spaces.
process_count="$(ps -e --no-headers | wc -l | tr -d '[:space:]')"

if ! [[ "$process_count" =~ ^[0-9]+$ ]]; then
    log "ERROR" "Unable to determine running process count."
    exit 2
fi

info "Running process count: ${process_count} (threshold: ${PROCESS_COUNT_THRESHOLD})"

if (( process_count > PROCESS_COUNT_THRESHOLD )); then
    alert "Running process count is above threshold: ${process_count} > ${PROCESS_COUNT_THRESHOLD}"
    ((ALERT_COUNT += 1))
fi

# Check explicitly configured critical processes.
for process_name in "${REQUIRED_PROCESSES[@]}"; do
    if pgrep -x "$process_name" >/dev/null 2>&1; then
        info "Required process is running: ${process_name}"
    else
        alert "Required process is NOT running: ${process_name}"
        ((ALERT_COUNT += 1))
    fi
done

# Final summary and exit status.
if (( ALERT_COUNT > 0 )); then
    log "SUMMARY" "Monitoring completed with ${ALERT_COUNT} alert(s). Review the log: ${LOG_FILE}"
    exit 1
else
    log "SUMMARY" "System health checks passed. No thresholds exceeded."
    exit 0
fi

