#!/usr/bin/env bash
# Alert sending for the Website Uptime Monitor.
#
#   send_alert TYPE URL MESSAGE
#     TYPE    DOWN (site went down) or UP (site recovered)
#     URL     the monitored site
#     MESSAGE text built by monitor.sh
#
# Channels (switched on in config/monitor.conf):
#   ENABLE_EMAIL=true     -> send_email    (uses the `mail` command)
#   ENABLE_TELEGRAM=true  -> send_telegram (uses curl and the Telegram Bot API)
#
# These functions never call `exit`. If sending fails, a line is written to
# $LOG_DIR/alert_errors.log and the function returns 1, so the monitor keeps running.
#
# Test mode:   ./lib/alert.sh [config-file]
#   Loads the config (default: config/monitor.conf) and sends one sample DOWN alert.

# monitor.sh already has its own SCRIPT_DIR (the project root), so this file must not
# overwrite it when it is sourced. It uses private names instead.
_ALERT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_ALERT_ROOT_DIR="$(dirname "$_ALERT_LIB_DIR")"

# Seconds before a hanging `mail` command is stopped (only if `timeout` exists).
_ALERT_MAIL_TIMEOUT=30

# monitor.sh loads lib/utils.sh before this file, so these helpers normally exist.
# The fallbacks below only matter when this file is run on its own (test mode).
declare -f timestamp >/dev/null 2>&1 || timestamp() { date '+%Y-%m-%d %H:%M:%S'; }
declare -f log_warn  >/dev/null 2>&1 || log_warn()  { echo "[WARN]  $*" >&2; }
declare -f log_error >/dev/null 2>&1 || log_error() { echo "[ERROR] $*" >&2; }

# --- Internal helpers ---------------------------------------------------------

# Remove carriage returns (config files edited on Windows have CRLF line endings).
_alert_clean() {
  local value="${1-}"
  printf '%s' "${value//$'\r'/}"
}

# True when the value is "true" (any letter case).
_alert_is_true() {
  local value
  value="$(_alert_clean "${1-}")"
  [[ "${value,,}" == "true" ]]
}

# Absolute log directory, using the same rule as load_config in monitor.sh.
_alert_log_dir() {
  local dir
  dir="$(_alert_clean "${LOG_DIR:-./logs}")"
  if [[ "$dir" != /* ]]; then
    dir="$_ALERT_ROOT_DIR/${dir#./}"
  fi
  printf '%s' "$dir"
}

# Write one line to $LOG_DIR/alert_errors.log and to stderr.
#   _alert_error CHANNEL CONTEXT REASON
_alert_error() {
  local channel="$1" context="$2" reason="$3"
  reason="${reason//$'\r'/ }"
  reason="${reason//$'\n'/ }"
  reason="${reason:0:300}"

  local dir
  dir="$(_alert_log_dir)"
  {
    mkdir -p "$dir" &&
      printf '%s | %s | %s | %s\n' "$(timestamp)" "$channel" "$context" "$reason" >> "$dir/alert_errors.log"
  } 2>/dev/null || true

  log_error "Alert ($channel) failed: $reason"
}

# --- Channels -----------------------------------------------------------------

# send_email SUBJECT BODY
send_email() {
  local subject="$1" body="$2"
  local to
  to="$(_alert_clean "${ALERT_EMAIL:-}")"

  if [[ -z "$to" ]]; then
    _alert_error "EMAIL" "$subject" "ALERT_EMAIL is empty in the config"
    return 1
  fi

  local address_regex='^[^[:space:]@-][^[:space:]@]*@[^[:space:]@]+$'
  if [[ ! "$to" =~ $address_regex ]]; then
    _alert_error "EMAIL" "$subject" "ALERT_EMAIL is not a valid address: $to"
    return 1
  fi

  if ! command -v mail >/dev/null 2>&1; then
    _alert_error "EMAIL" "$subject" "'mail' command not found (install mailutils, bsd-mailx or msmtp-mta)"
    return 1
  fi

  local -a runner=()
  if command -v timeout >/dev/null 2>&1; then
    runner=(timeout "$_ALERT_MAIL_TIMEOUT")
  fi

  local output rc
  output="$(printf '%s\n' "$body" | ${runner[@]+"${runner[@]}"} mail -s "$subject" "$to" 2>&1)"
  rc=$?

  if [[ $rc -ne 0 ]]; then
    _alert_error "EMAIL" "$subject" "mail exited with code $rc: $output"
    return 1
  fi

  echo "[ALERT SENT] email to $to"
  return 0
}

# send_telegram SUBJECT BODY
send_telegram() {
  local subject="$1" body="$2"
  local token chat_id
  token="$(_alert_clean "${TELEGRAM_BOT_TOKEN:-}")"
  chat_id="$(_alert_clean "${TELEGRAM_CHAT_ID:-}")"

  if [[ -z "$token" ]]; then
    _alert_error "TELEGRAM" "$subject" "TELEGRAM_BOT_TOKEN is empty in the config"
    return 1
  fi
  if [[ -z "$chat_id" ]]; then
    _alert_error "TELEGRAM" "$subject" "TELEGRAM_CHAT_ID is empty in the config"
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    _alert_error "TELEGRAM" "$subject" "'curl' command not found"
    return 1
  fi

  local max_time
  max_time="$(_alert_clean "${TIMEOUT:-10}")"
  [[ "$max_time" =~ ^[0-9]+$ ]] || max_time=10

  local response rc
  response="$(curl -sS --connect-timeout 5 --max-time "$max_time" \
    "https://api.telegram.org/bot${token}/sendMessage" \
    --data-urlencode "chat_id=${chat_id}" \
    --data-urlencode "text=${subject}"$'\n\n'"${body}" 2>&1)"
  rc=$?

  # Never write the bot token into a log file.
  response="${response//"$token"/<token>}"

  if [[ $rc -ne 0 ]]; then
    _alert_error "TELEGRAM" "$subject" "curl exited with code $rc: $response"
    return 1
  fi

  if [[ "$response" != *'"ok":true'* ]]; then
    local reason
    reason="$(printf '%s' "$response" | sed -n 's/.*"description":"\([^"]*\)".*/\1/p')"
    [[ -n "$reason" ]] || reason="$response"
    _alert_error "TELEGRAM" "$subject" "Telegram API refused the message: $reason"
    return 1
  fi

  echo "[ALERT SENT] telegram chat $chat_id"
  return 0
}

# --- Public function (called by monitor.sh) ---------------------------------

# send_alert TYPE URL MESSAGE
# Returns 0 if nothing failed, 1 if any enabled channel failed.
send_alert() {
  local type="${1:-}" url="${2:-}" msg="${3:-}"
  local subject

  case "$type" in
    DOWN) subject="[ALERT] $url is DOWN" ;;
    UP)   subject="[RECOVERED] $url is back UP" ;;
    *)
      _alert_error "ALERT" "type=$type url=$url" "Unknown alert type '$type' (use DOWN or UP)"
      return 1
      ;;
  esac

  if [[ -z "$url" ]]; then
    _alert_error "ALERT" "type=$type" "No URL given to send_alert"
    return 1
  fi

  local body
  body="URL:     $url"$'\n'"Time:    $(timestamp)"$'\n'"Message: $msg"

  echo "[ALERT - $type] $url: $msg"

  local failed=0 any_channel=false

  if _alert_is_true "${ENABLE_EMAIL:-false}"; then
    any_channel=true
    send_email "$subject" "$body" || failed=1
  fi

  if _alert_is_true "${ENABLE_TELEGRAM:-false}"; then
    any_channel=true
    send_telegram "$subject" "$body" || failed=1
  fi

  if [[ "$any_channel" == false ]]; then
    log_warn "No alert channel is enabled (ENABLE_EMAIL and ENABLE_TELEGRAM are not true). Nothing was sent."
  fi

  return "$failed"
}

# --- Test mode: ./lib/alert.sh [config-file] ----------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  SCRIPT_DIR="$_ALERT_ROOT_DIR"
  test_conf="${1:-$SCRIPT_DIR/config/monitor.conf}"

  if [[ ! -f "$test_conf" ]]; then
    echo "Error: Configuration file missing at: $test_conf" >&2
    exit 1
  fi

  # Strip carriage returns so a CRLF config file loads correctly.
  # shellcheck source=/dev/null
  source <(tr -d '\r' < "$test_conf")

  LOG_DIR="$(_alert_clean "${LOG_DIR:-./logs}")"
  if [[ "$LOG_DIR" != /* ]]; then
    LOG_DIR="$SCRIPT_DIR/${LOG_DIR#./}"
  fi

  echo "Alert test mode (config: $test_conf)"
  echo "ENABLE_EMAIL=$(_alert_clean "${ENABLE_EMAIL:-false}")  ENABLE_TELEGRAM=$(_alert_clean "${ENABLE_TELEGRAM:-false}")"

  send_alert "DOWN" "https://example.com" "Sample alert from lib/alert.sh test mode."
  test_rc=$?

  if [[ $test_rc -eq 0 ]]; then
    echo "Test finished without errors."
  else
    echo "Test finished with errors. See $LOG_DIR/alert_errors.log" >&2
  fi
  exit "$test_rc"
fi