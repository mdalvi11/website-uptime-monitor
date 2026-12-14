
#!/bin/bash

LOG_FILE="logs/uptime.log"
DATE_FILTER=""
WEEK_FILTER=false
SAVE=false

while getopts "d:wsf:" opt; do
    case "$opt" in
        d) DATE_FILTER="$OPTARG" ;;
        w) WEEK_FILTER=true ;;
        s) SAVE=true ;;
        f) LOG_FILE="$OPTARG" ;;
        *)
            echo "Usage: $0 [-d YYYY-MM-DD] [-w] [-s] [-f FILE]"
            exit 1
            ;;
    esac
done

if [[ ! -f "$LOG_FILE" ]]; then
    echo "Error: Log file '$LOG_FILE' not found."
    exit 1
fi

CUTOFF=""
if [[ "$WEEK_FILTER" == true ]]; then
    CUTOFF=$(date -v-7d "+%Y-%m-%d")
fi


REPORT=$(awk -F' \\| ' \
    -v filter="$DATE_FILTER" \
    -v week="$WEEK_FILTER" \
    -v cutoff="$CUTOFF" '
{
    date = substr($1, 1, 10)

    if (filter != "" && date != filter)
        next

    if (week == "true" && date < cutoff)
        next

    url = $2
    status = $3
    response = $4

    if (status == "NETWORK_DOWN")
        next

    if (url == "" || status == "")
        next

    total[url]++

    if (status == "UP" || status == "SLOW")
        uptime[url]++

    if (status == "DOWN" && previous[url] != "DOWN")
        events[url]++

    previous[url] = status

    if (response != "timeout" && response != "") {
        t = response
        sub(/ms$/, "", t)

        if (t ~ /^[0-9]+$/) {
            sum[url] += t
            count[url]++

            if (!(url in fastest) || t < fastest[url])
                fastest[url] = t

            if (!(url in slowest) || t > slowest[url])
                slowest[url] = t

            if (!has_global || t > global_slowest) {
                global_slowest = t
                global_site = url
                has_global = 1
            }
        }
    }
}

END {
    if (length(total) == 0) {
        print "NO_DATA"
        exit
    }

    printf "%-35s %8s %10s %10s %10s %10s %10s\n",
        "Website", "Checks", "Uptime", "Avg(ms)", "Fast(ms)", "Slow(ms)", "Events"

    for (url in total) {
        percentage = uptime[url] / total[url] * 100
        average = count[url] ? sum[url] / count[url] : 0

        printf "%-35s %8d %9.2f%% %10.2f %10s %10s %10d\n",
            url, total[url], percentage, average,
            (url in fastest ? fastest[url] : "N/A"),
            (url in slowest ? slowest[url] : "N/A"),
            events[url]

        if (!has_unreliable || percentage < lowest) {
            lowest = percentage
            unreliable = url
            has_unreliable = 1
        }
    }

    print ""
    print "Most unreliable site: " unreliable

    if (has_global)
        print "Slowest single response: " global_site " (" global_slowest "ms)"
    else
        print "Slowest single response: N/A"
}
' "$LOG_FILE")

if [[ "$REPORT" == "NO_DATA" || -z "$REPORT" ]]; then
    echo "Error: No log data found for the selected date."
    exit 1
fi

if [[ "$SAVE" == true ]]; then
    mkdir -p reports || exit 1
    OUTPUT_FILE="reports/report_$(date +%F).txt"
    printf '%s\n' "$REPORT" > "$OUTPUT_FILE" || exit 1
fi

echo "$REPORT"

if [[ "$SAVE" == true ]]; then
    echo ""
    echo "Report saved to $OUTPUT_FILE"
fi
