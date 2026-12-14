#!/usr/bin/env bash
# Uptime report built from the uptime log.
# Usage: ./report.sh [-d YYYY-MM-DD] [-w] [-s] [-f FILE] [-h]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITOR_CONF="$SCRIPT_DIR/config/monitor.conf"

# Load LOG_DIR from the config (works from cron and from any folder)
[[ -f "$MONITOR_CONF" ]] && source "$MONITOR_CONF"
if [[ "${LOG_DIR:-./logs}" != /* ]]; then
  LOG_DIR="$SCRIPT_DIR/${LOG_DIR#./}"
fi

LOG_FILE="$LOG_DIR/uptime.log"
REPORT_DIR="$SCRIPT_DIR/reports"
DATE_FILTER=""
WEEK_FILTER=false
SAVE=false

usage() {
  echo "Usage: $0 [-d YYYY-MM-DD] [-w] [-s] [-f FILE] [-h]"
}

while getopts ":d:wsf:h" opt; do
  case "$opt" in
    d) DATE_FILTER="$OPTARG" ;;
    w) WEEK_FILTER=true ;;
    s) SAVE=true ;;
    f) LOG_FILE="$OPTARG" ;;
    h)
      if [[ -f "$SCRIPT_DIR/lib/help.sh" ]]; then
        source "$SCRIPT_DIR/lib/help.sh"
        show_help "report.sh"
      else
        usage
      fi
      exit 0
      ;;
    \?) echo "Error: Invalid option -$OPTARG" >&2; usage >&2; exit 1 ;;
    :)  echo "Error: Option -$OPTARG requires an argument." >&2; usage >&2; exit 1 ;;
  esac
done

if [[ -n "$DATE_FILTER" && ! "$DATE_FILTER" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  echo "Error: -d needs a date like 2026-03-31 (got: $DATE_FILTER)." >&2
  exit 1
fi

if [[ ! -f "$LOG_FILE" ]]; then
  echo "Error: Log file '$LOG_FILE' not found." >&2
  exit 1
fi

# Cutoff date for -w (GNU date first, BSD/macOS date as fallback)
CUTOFF=""
if [[ "$WEEK_FILTER" == true ]]; then
  CUTOFF=$(date -d '7 days ago' +%F 2>/dev/null || date -v-7d +%F 2>/dev/null)
  if [[ -z "$CUTOFF" ]]; then
    echo "Error: could not work out the date 7 days ago." >&2
    exit 1
  fi
fi

TITLE="UPTIME REPORT (all data)"
[[ -n "$DATE_FILTER" ]] && TITLE="UPTIME REPORT ($DATE_FILTER)"
[[ "$WEEK_FILTER" == true && -z "$DATE_FILTER" ]] && TITLE="UPTIME REPORT (last 7 days, since $CUTOFF)"

# Log format: timestamp | url | STATUS | code | time   ->   $1 | $2 | $3 | $4 | $5
REPORT=$(awk -F' \\| ' \
    -v filter="$DATE_FILTER" \
    -v week="$WEEK_FILTER" \
    -v cutoff="$CUTOFF" \
    -v title="$TITLE" '
{
    date = substr($1, 1, 10)
    url = $2
    status = $3
    time = $5

    if (url == "" || status == "") next
    if (url == "NETWORK_DOWN") next              # our own internet was off
    if (filter != "" && date != filter) next
    if (week == "true" && date < cutoff) next

    if (!(url in total)) order[++n] = url
    total[url]++

    if (status == "UP" || status == "SLOW") up[url]++

    # a downtime event starts when a DOWN follows something that is not DOWN
    if (status == "DOWN" && previous[url] != "DOWN") events[url]++
    previous[url] = status

    t = time
    sub(/ms$/, "", t)
    if (t ~ /^[0-9]+$/) {
        ms = t + 0                                # force a number, not text
        sum[url] += ms
        cnt[url]++
        if (!(url in fastest) || ms < fastest[url]) fastest[url] = ms
        if (!(url in slowest) || ms > slowest[url]) slowest[url] = ms
        if (!has_global || ms > global_ms) { global_ms = ms; global_site = url; has_global = 1 }
    }
}

END {
    if (n == 0) { print "NO_DATA"; exit }

    # sort the site names (simple insertion sort, works in every awk)
    for (i = 2; i <= n; i++) {
        v = order[i]; j = i - 1
        while (j >= 1 && order[j] > v) { order[j + 1] = order[j]; j-- }
        order[j + 1] = v
    }

    print "========== " title " =========="
    printf "%-35s %8s %9s %10s %10s %10s %7s\n", "Website", "Checks", "Uptime", "Avg(ms)", "Fast(ms)", "Slow(ms)", "Events"

    for (i = 1; i <= n; i++) {
        url = order[i]
        pct = up[url] / total[url] * 100
        avg = (url in cnt) ? sprintf("%.1f", sum[url] / cnt[url]) : "N/A"
        printf "%-35s %8d %8.2f%% %10s %10s %10s %7d\n", url, total[url], pct, avg, \
            ((url in fastest) ? fastest[url] : "N/A"), ((url in slowest) ? slowest[url] : "N/A"), events[url]
        if (!has_low || pct < lowest) { lowest = pct; unreliable = url; has_low = 1 }
    }

    print ""
    printf "Most unreliable site:    %s (%.2f%% uptime)\n", unreliable, lowest
    if (has_global)
        printf "Slowest single response: %s (%dms)\n", global_site, global_ms
    else
        print "Slowest single response: N/A"
}
' "$LOG_FILE")

if [[ -z "$REPORT" || "$REPORT" == "NO_DATA" ]]; then
  echo "Error: No log data found for the selected date or period." >&2
  exit 1
fi

echo "$REPORT"

if [[ "$SAVE" == true ]]; then
  mkdir -p "$REPORT_DIR" || exit 1
  OUTPUT_FILE="$REPORT_DIR/report_$(date +%F).txt"
  printf '%s\n' "$REPORT" > "$OUTPUT_FILE" || exit 1
  echo ""
  echo "Report saved to $OUTPUT_FILE"
fi
