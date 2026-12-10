#!/usr/bin/env bash
# saytech-watch: check SayTech's public health endpoints from outside, alert on Telegram.
#
# This repo is PUBLIC and so are its run logs: print nothing but public URLs and curl's one-line errors.
# Never `set -x` here (it would print the Telegram URL, which holds the bot token).
#
# Environment (all optional; the workflow sets only the first group):
#   EVENT               schedule | workflow_dispatch                      (default: workflow_dispatch)
#   PREV_RUNS           the previous completed SCHEDULED runs, newest first, as "conclusion:start-epoch" words
#                       (history.sh prints this; it pages back to the last success), after a first word
#                       "this:start-epoch": when this run started
#   HISTORY             "unreadable" when history.sh failed: a failure is then reported as new (fail loud)
#   DRY_RUN             "true": never send, print the message instead
#   WATCH_STATUS        "on": also check STATUS_URL (switched on once status.saytech.ae is deployed)
#   EXTRA_URL           one more https URL for this run only (e.g. a deliberately bad one, to test alerting)
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   repo secrets; if either is empty, nothing is sent (a warning instead)
#   RUN_URL             link to this run, put in the message
#   --- for local tests only (the workflow never sets these):
#   API_URL, STATUS_URL, TELEGRAM_API, REMIND_MINUTES, NOW
set -uo pipefail

API_URL=${API_URL:-https://api.saytech.ae/api/health/}
STATUS_URL=${STATUS_URL:-https://status.saytech.ae/healthz}
TELEGRAM_API=${TELEGRAM_API:-https://api.telegram.org}
EVENT=${EVENT:-workflow_dispatch}
DRY_RUN=${DRY_RUN:-false}
REMIND_MINUTES=${REMIND_MINUTES:-60}  # while down, one reminder each time another hour of downtime has passed
NOW=${NOW:-$(date +%s)}
UA="saytech-watch (+https://github.com/ahmedel-tawil/saytech-watch)"

targets=("$API_URL")
if [ "${WATCH_STATUS:-}" = "on" ]; then
  targets+=("$STATUS_URL")
fi
if [ -n "${EXTRA_URL:-}" ]; then
  if [[ ! "$EXTRA_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/%?=\&+-]*)?$ ]]; then
    echo "::error::EXTRA_URL must be a plain https URL"
    exit 2
  fi
  targets+=("$EXTRA_URL")
fi

# --- check every target ---------------------------------------------------------------------------------------
failed=()
report=""
for url in "${targets[@]}"; do
  errfile=$(mktemp)
  out=$(curl -fsS -m 20 --retry 3 --retry-delay 5 -A "$UA" -o /dev/null -w '%{http_code} in %{time_total}s' \
        "$url" 2>"$errfile")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "ok    $url  HTTP $out"
  else
    reason=$(head -n 1 "$errfile" | cut -c1-200)
    [ -n "$reason" ] || reason="curl exit $rc"
    echo "FAIL  $url  $reason"
    failed+=("$url")
    report+="• ${url} — ${reason}"$'\n'
  fi
  rm -f "$errfile"
done

# --- how long has it been down? -------------------------------------------------------------------------------
# By TIME, not by a count of runs: GitHub delays and skips scheduled runs, and a count breaks once the outage is
# longer than the history read. The streak is the failed runs since the last success; it started when the oldest
# of them started. cancelled / timed_out / skipped runs say nothing about the targets: they neither count nor
# break the streak. No success in view (a very long outage): "at least" since the oldest failed run seen.
streak_start=""   # start of the oldest failed run of the current streak
last_failed=""    # start of the newest previous failed run
seen_success=false
for run in ${PREV_RUNS:-}; do
  conclusion=${run%%:*}
  started=${run#*:}
  [[ "$started" =~ ^[0-9]+$ ]] || continue
  case "$conclusion" in
    this) NOW=$started ;;   # the API's start time of this run, like the ones it is compared with: not the clock
    failure)
      streak_start=$started
      [ -n "$last_failed" ] || last_failed=$started
      ;;
    success) seen_success=true; break ;;
    *) continue ;;
  esac
done

# "1 h 15 min", "45 min"
fmt_minutes() {
  local m=$(($1 / 60))
  if [ "$m" -ge 60 ]; then echo "$((m / 60)) h $((m % 60)) min"; else echo "${m} min"; fi
}
down_for=""
# Reminders: one each time another REMIND_MINUTES has passed between the previous failed run's start and this one's.
# The hours are counted from the start of the outage. With no success in view that start is only the oldest run
# read, which moves forward with every run: count clock hours instead.
count_from=$streak_start
[ "$seen_success" = true ] || count_from=0
period=$((REMIND_MINUTES * 60))
if [ -n "$streak_start" ]; then
  down_for="~$(fmt_minutes $((NOW - streak_start)))"
  [ "$seen_success" = true ] || down_for="at least $(fmt_minutes $((NOW - streak_start)))"
fi

send() {
  local text=$1
  if [ "$DRY_RUN" = "true" ]; then
    echo "[dry run] would send to Telegram:"
    printf '%s\n' "$text" | sed 's/^/    /'
    return 0
  fi
  if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
    echo "::warning::TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID not set: alert not sent"
    printf '%s\n' "$text" | sed 's/^/    /'
    return 0
  fi
  # The URL (with the token) goes to curl on stdin as a config line: never in argv, never in the log.
  # curl's own error text is dropped too.
  if printf 'url = "%s/bot%s/sendMessage"\n' "$TELEGRAM_API" "$TELEGRAM_BOT_TOKEN" \
     | curl -fsS -m 20 --retry 3 -o /dev/null -K - \
         --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
         --data-urlencode "text=${text}" \
         --data "disable_web_page_preview=true" 2>/dev/null; then
    echo "alert sent to Telegram"
  else
    echo "::warning::Telegram delivery failed (alert not sent)"
  fi
}

link=""
[ -n "${RUN_URL:-}" ] && link=$'\n'"Run: ${RUN_URL}"

# --- decide ------------------------------------------------------------------------------------------------------
if [ "${#failed[@]}" -gt 0 ]; then
  if [ "$EVENT" != "schedule" ]; then
    send "🔴 saytech-watch (manual run): ${#failed[@]} check(s) failing"$'\n'"${report}${link}"
  elif [ -z "$streak_start" ]; then
    note=""
    [ "${HISTORY:-}" = "unreadable" ] && note="(The run history could not be read: this may not be new.)"$'\n'
    send "🔴 saytech-watch: DOWN from outside"$'\n'"${report}${note}Reminders every ${REMIND_MINUTES} min while it stays down.${link}"
  elif [ $(((NOW - count_from) / period)) -gt $(((last_failed - count_from) / period)) ]; then
    send "🔴 saytech-watch: STILL DOWN (${down_for})"$'\n'"${report}${link}"
  else
    echo "still failing (down for ${down_for}): no message this time, reminders every ${REMIND_MINUTES} min"
  fi
  exit 1   # a red run: the failure state the next run reads, and GitHub's own failed-run email
fi

if [ "$EVENT" = "schedule" ] && [ -n "$streak_start" ]; then
  send "✅ saytech-watch: RECOVERED (down for ${down_for})"$'\n'"All ${#targets[@]} check(s) pass.${link}"
fi
echo "all ${#targets[@]} check(s) ok"
exit 0
