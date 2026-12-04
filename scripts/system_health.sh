#!/usr/bin/env bash
#
# system_health.sh - collect basic Linux host health and flag problems.
#
# Collects CPU, memory, disk (all real filesystems), load average and the top
# 5 processes by memory. Appends a timestamped entry to a log file (rotated by
# size), prints [WARNING]/[CRITICAL] lines, and exits with a Nagios-style code
# so cron, systemd or a monitoring agent can act on it.
#
# Exit codes: 0 = healthy, 1 = warning, 2 = critical, 3 = usage/runtime error.

set -euo pipefail

readonly VERSION="1.0.0"
readonly EXIT_OK=0 EXIT_WARN=1 EXIT_CRIT=2 EXIT_ERR=3

# ---- defaults (override with flags or environment) ----
CPU_WARN="${HEALTH_CPU_WARN:-90}"
MEM_WARN="${HEALTH_MEM_WARN:-85}"
DISK_WARN="${HEALTH_DISK_WARN:-80}"
CRIT="${HEALTH_CRIT:-95}"
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES="${HEALTH_MAX_LOG_BYTES:-1048576}"   # 1 MiB
KEEP_LOGS="${HEALTH_KEEP_LOGS:-5}"
SAMPLE_SECONDS="${HEALTH_SAMPLE_SECONDS:-1}"
JSON=false
QUIET=false
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}"              # Slack or Discord incoming webhook

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Collect host health metrics, append them to a log file and report problems.

Options:
  --cpu PCT          CPU usage warning threshold      (default: ${CPU_WARN})
  --mem PCT          Memory usage warning threshold   (default: ${MEM_WARN})
  --disk PCT         Disk usage warning threshold     (default: ${DISK_WARN})
  --crit PCT         Any metric at/above this is CRITICAL (default: ${CRIT})
  --json             Write the entry as JSON (stdout and log file)
  --log-file PATH    Log file to append to            (default: ${LOG_FILE})
  --max-size BYTES   Rotate the log when larger than this (default: ${MAX_LOG_BYTES})
  --keep N           Number of rotated logs to keep    (default: ${KEEP_LOGS})
  -q, --quiet        Do not print the report, only warnings
  -h, --help         Show this help
  -V, --version      Show version

Environment:
  HEALTH_WEBHOOK_URL   If set, WARNING/CRITICAL results are posted to this
                       Slack/Discord incoming webhook.
  HEALTH_*             Every option above has a HEALTH_<NAME> variable.

Exit codes: 0 healthy, 1 warning, 2 critical, 3 error.

Example (cron, every 5 minutes):
  */5 * * * * /usr/local/bin/system_health.sh --quiet --log-file /var/log/system_health/health_log.txt
USAGE
}

die() { echo "[ERROR] $*" >&2; exit "$EXIT_ERR"; }

is_pct() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 0 && $1 <= 100 )); }
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --cpu)      [[ $# -ge 2 ]] || die "--cpu needs a value";      CPU_WARN="$2"; shift 2 ;;
      --mem)      [[ $# -ge 2 ]] || die "--mem needs a value";      MEM_WARN="$2"; shift 2 ;;
      --disk)     [[ $# -ge 2 ]] || die "--disk needs a value";     DISK_WARN="$2"; shift 2 ;;
      --crit)     [[ $# -ge 2 ]] || die "--crit needs a value";     CRIT="$2"; shift 2 ;;
      --log-file) [[ $# -ge 2 ]] || die "--log-file needs a value"; LOG_FILE="$2"; shift 2 ;;
      --max-size) [[ $# -ge 2 ]] || die "--max-size needs a value"; MAX_LOG_BYTES="$2"; shift 2 ;;
      --keep)     [[ $# -ge 2 ]] || die "--keep needs a value";     KEEP_LOGS="$2"; shift 2 ;;
      --json)     JSON=true; shift ;;
      -q|--quiet) QUIET=true; shift ;;
      -h|--help)  usage; exit "$EXIT_OK" ;;
      -V|--version) echo "$VERSION"; exit "$EXIT_OK" ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
  done
  local v
  for v in "$CPU_WARN" "$MEM_WARN" "$DISK_WARN" "$CRIT"; do
    is_pct "$v" || die "thresholds must be integers 0-100 (got '$v')"
  done
  is_int "$MAX_LOG_BYTES" || die "--max-size must be a number of bytes"
  if ! is_int "$KEEP_LOGS" || (( KEEP_LOGS < 1 )); then die "--keep must be >= 1"; fi
}

require_linux() {
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] \
    || die "this script needs Linux /proc (stat, meminfo, loadavg)"
  local cmd
  for cmd in awk df ps date; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
  done
}

# ---- collectors ----

# CPU busy % over SAMPLE_SECONDS, from the aggregate "cpu" line of /proc/stat.
cpu_usage() {
  local a b
  a=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
  sleep "$SAMPLE_SECONDS"
  b=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
  awk -v a="$a" -v b="$b" 'BEGIN{
    split(a, x, " "); split(b, y, " ");
    total = y[1] - x[1]; idle = y[2] - x[2];
    if (total <= 0) { print "0.0"; exit }
    printf "%.1f", (total - idle) * 100 / total }'
}

# Memory used % = (MemTotal - MemAvailable) / MemTotal. Also prints MiB used/total.
mem_usage() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2}
       END{ if (t == 0) { print "0.0 0 0"; exit }
            printf "%.1f %d %d\n", (t - a) * 100 / t, (t - a) / 1024, t / 1024 }' /proc/meminfo
}

load_avg() { awk '{print $1, $2, $3}' /proc/loadavg; }

cpu_count() { getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' /proc/cpuinfo; }

# "mountpoint used_pct size_kb fs_type" for real filesystems only.
disk_usage() {
  df -P -T -k 2>/dev/null \
    | awk 'NR > 1 && $2 !~ /^(tmpfs|devtmpfs|overlay|squashfs|proc|sysfs|cgroup2?|nsfs|efivarfs|autofs|fuse\..*)$/ {
             gsub("%", "", $6); print $7, $6, $3, $2 }' \
    | sort -u -k1,1
}

# "pid mem_pct rss_mib command" for the top 5 processes by memory.
top_processes() {
  ps -eo pid=,pmem=,rss=,comm= --sort=-pmem 2>/dev/null \
    | head -n 5 \
    | awk '{printf "%s %s %.1f %s\n", $1, $2, $3 / 1024, $4}'
}

# ---- helpers ----

json_escape() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
  printf '%s' "$s"
}

# Float compare: ge 81.5 80 -> true
ge() { awk -v a="$1" -v b="$2" 'BEGIN{ exit !(a >= b) }'; }

STATUS=$EXIT_OK
MESSAGES=()

check() {  # check <name> <value> <warn>
  local name=$1 value=$2 warn=$3
  if ge "$value" "$CRIT"; then
    MESSAGES+=("[CRITICAL] ${name} usage ${value}% >= critical threshold ${CRIT}%")
    STATUS=$EXIT_CRIT
  elif ge "$value" "$warn"; then
    MESSAGES+=("[WARNING] ${name} usage ${value}% >= threshold ${warn}%")
    (( STATUS < EXIT_WARN )) && STATUS=$EXIT_WARN
  fi
  return 0
}

rotate_log() {
  [[ -f "$LOG_FILE" ]] || return 0
  local size
  size=$(wc -c < "$LOG_FILE")
  (( size > MAX_LOG_BYTES )) || return 0
  local i
  rm -f "${LOG_FILE}.${KEEP_LOGS}"
  for (( i = KEEP_LOGS - 1; i >= 1; i-- )); do
    [[ -f "${LOG_FILE}.${i}" ]] && mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$(( i + 1 ))"
  done
  mv -f "$LOG_FILE" "${LOG_FILE}.1"
}

send_webhook() {
  [[ -n "$WEBHOOK_URL" && $STATUS -ne $EXIT_OK ]] || return 0
  command -v curl >/dev/null 2>&1 || { echo "[ERROR] curl not found, webhook skipped" >&2; return 0; }
  local text
  text="$(hostname): system_health $(status_name "$STATUS")"$'\n'"$(printf '%s\n' "${MESSAGES[@]}")"
  text=$(json_escape "$text")
  # "text" is read by Slack, "content" by Discord.
  curl -fsS -m 10 -X POST -H 'Content-Type: application/json' \
    -d "{\"text\":\"${text}\",\"content\":\"${text}\"}" "$WEBHOOK_URL" >/dev/null \
    || echo "[ERROR] webhook delivery failed" >&2
}

status_name() {
  case "$1" in 0) echo OK ;; 1) echo WARNING ;; 2) echo CRITICAL ;; *) echo UNKNOWN ;; esac
}

# ---- main ----

main() {
  parse_args "$@"
  require_linux

  local ts host cpu mem mem_used_mib mem_total_mib load1 load5 load15 ncpu
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  host=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)
  cpu=$(cpu_usage)
  read -r mem mem_used_mib mem_total_mib < <(mem_usage)
  read -r load1 load5 load15 < <(load_avg)
  ncpu=$(cpu_count)

  local -a disks procs
  mapfile -t disks < <(disk_usage)
  mapfile -t procs < <(top_processes)

  check "CPU" "$cpu" "$CPU_WARN"
  check "Memory" "$mem" "$MEM_WARN"
  local line mount pct size fstype
  for line in "${disks[@]}"; do
    read -r mount pct size fstype <<< "$line"
    check "Disk ${mount}" "$pct" "$DISK_WARN"
  done

  local entry
  if $JSON; then
    local disks_json="" procs_json="" msgs_json="" sep="" pid pmem rss cmd m
    for line in "${disks[@]}"; do
      read -r mount pct size fstype <<< "$line"
      disks_json+="${sep}{\"mount\":\"$(json_escape "$mount")\",\"fstype\":\"${fstype}\",\"used_pct\":${pct},\"size_kb\":${size}}"; sep=","
    done
    sep=""
    for line in "${procs[@]}"; do
      read -r pid pmem rss cmd <<< "$line"
      procs_json+="${sep}{\"pid\":${pid},\"mem_pct\":${pmem},\"rss_mib\":${rss},\"command\":\"$(json_escape "$cmd")\"}"; sep=","
    done
    sep=""
    for m in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do
      msgs_json+="${sep}\"$(json_escape "$m")\""; sep=","
    done
    entry="{\"timestamp\":\"${ts}\",\"host\":\"$(json_escape "$host")\",\"status\":\"$(status_name "$STATUS")\",\"exit_code\":${STATUS},"
    entry+="\"cpu\":{\"used_pct\":${cpu},\"cores\":${ncpu}},"
    entry+="\"memory\":{\"used_pct\":${mem},\"used_mib\":${mem_used_mib},\"total_mib\":${mem_total_mib}},"
    entry+="\"load\":{\"1m\":${load1},\"5m\":${load5},\"15m\":${load15}},"
    entry+="\"disks\":[${disks_json}],\"top_processes\":[${procs_json}],"
    entry+="\"thresholds\":{\"cpu\":${CPU_WARN},\"mem\":${MEM_WARN},\"disk\":${DISK_WARN},\"crit\":${CRIT}},"
    entry+="\"messages\":[${msgs_json}]}"
  else
    entry=$(
      echo "===== ${ts} ${host} status=$(status_name "$STATUS") ====="
      printf 'CPU:    %s%% (%s cores)\n' "$cpu" "$ncpu"
      printf 'Memory: %s%% (%s / %s MiB)\n' "$mem" "$mem_used_mib" "$mem_total_mib"
      printf 'Load:   %s %s %s (1m 5m 15m)\n' "$load1" "$load5" "$load15"
      echo "Disks:"
      for line in "${disks[@]}"; do
        read -r mount pct size fstype <<< "$line"
        printf '  %-30s %3s%% %s\n' "$mount" "$pct" "$fstype"
      done
      echo "Top 5 processes by memory (pid mem% rss_mib command):"
      for line in "${procs[@]}"; do printf '  %s\n' "$line"; done
      for line in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do echo "$line"; done
    )
  fi

  local log_dir
  log_dir=$(dirname "$LOG_FILE")
  mkdir -p "$log_dir" || die "cannot create log directory $log_dir"
  # Serialise concurrent runs (cron overlap) on the log file when flock exists.
  if command -v flock >/dev/null 2>&1; then
    exec 9>>"${LOG_FILE}.lock"
    flock -w 10 9 || die "could not lock ${LOG_FILE}.lock"
  fi
  rotate_log
  printf '%s\n' "$entry" >> "$LOG_FILE" || die "cannot write to $LOG_FILE"

  if ! $QUIET; then
    printf '%s\n' "$entry"
  elif (( ${#MESSAGES[@]} > 0 )); then
    printf '%s\n' "${MESSAGES[@]}"
  fi
  send_webhook
  return "$STATUS"
}

main "$@"
