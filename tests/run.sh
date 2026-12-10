#!/usr/bin/env bash
# shellcheck disable=SC2046  # $(rep N failure) is split into words on purpose
# Local tests for watch.sh, history.sh and keepalive.sh against a fake server and a fake `gh`: no real endpoint,
# no real GitHub API call, no real Telegram message.
#   tests/run.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
tmp=$(mktemp -d)
port=$((20000 + RANDOM % 20000))
export FAKE_LOG="$tmp/telegram.log" FAKE_TG_FAIL="$tmp/tg-fail" FAKE_GH_LOG="$tmp/gh.log" FAKE_RUNS="$tmp/runs"
mkdir "$tmp/bin"
printf '#!/bin/sh\nexec python3 "%s/tests/fake_gh.py" "$@"\n' "$PWD" > "$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
GHPATH="$tmp/bin:$PATH"
python3 tests/fake_server.py "$port" & server=$!
trap 'kill $server 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$port/ok" && break; sleep 0.1; done

BASE="http://127.0.0.1:$port"
TOKEN="123456:TEST-ONLY-fake-bot-token-0000000000"
pass=0; fail=0

# run <name> <expected exit> <expected number of Telegram messages> [ENV=VALUE ...]
run() {
  local name=$1 want_rc=$2 want_msgs=$3; shift 3
  : > "$FAKE_LOG"
  out=$(env -i PATH="$PATH" HOME="$HOME" API_URL="$BASE/ok" STATUS_URL="$BASE/ok" TELEGRAM_API="$BASE" \
        TELEGRAM_BOT_TOKEN="$TOKEN" TELEGRAM_CHAT_ID="-100999" EVENT=schedule RUN_URL="https://example.test/run/1" \
        "$@" ./watch.sh 2>&1)
  rc=$?
  msgs=$(grep -c '^---$' "$FAKE_LOG")
  if [ "$rc" = "$want_rc" ] && [ "$msgs" = "$want_msgs" ]; then
    pass=$((pass + 1)); printf 'PASS  %-58s exit=%s messages=%s\n' "$name" "$rc" "$msgs"
  else
    fail=$((fail + 1)); printf 'FAIL  %-58s exit=%s (want %s) messages=%s (want %s)\n%s\n' \
      "$name" "$rc" "$want_rc" "$msgs" "$want_msgs" "$out"
  fi
}
expect() {  # expect <name> <grep pattern> <file or "out">
  local src=$3; local text; if [ "$src" = out ]; then text=$out; else text=$(cat "$src"); fi
  if grep -q -- "$2" <<<"$text"; then pass=$((pass + 1)); printf 'PASS  %s\n' "$1"
  else fail=$((fail + 1)); printf 'FAIL  %s (no "%s")\n%s\n' "$1" "$2" "$text"; fi
}
reject() {
  local src=$3; local text; if [ "$src" = out ]; then text=$out; else text=$(cat "$src"); fi
  if grep -q -- "$2" <<<"$text"; then fail=$((fail + 1)); printf 'FAIL  %s (found "%s")\n' "$1" "$2"
  else pass=$((pass + 1)); printf 'PASS  %s\n' "$1"; fi
}

run "all up: silent"                                          0 0
T=1765000000   # "now" for the streak tests
# runs_before <now> <conclusion...>: PREV_RUNS words, newest first, one scheduled run every 15 min before <now>
runs_before() {
  local t=$1 acc=(); shift
  for c in "$@"; do t=$((t - 900)); acc+=("$c:$t"); done
  echo "${acc[*]}"
}
rep() { local i; for i in $(seq 1 "$1"); do printf '%s ' "$2"; done; }   # rep 3 failure → "failure failure failure"

run "all up after a success: silent"                          0 0 NOW=$T PREV_RUNS="$(runs_before $T success failure)"
run "first failure: DOWN alert"                               1 1 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T success)"
expect "  DOWN text names the URL and the reason"             "DOWN from outside" "$FAKE_LOG"
expect "  ...with curl's reason"                              "returned error: 503" "$FAKE_LOG"
expect "  token reached the (fake) Telegram path"             "PATH=/bot$TOKEN/sendMessage" "$FAKE_LOG"
expect "  chat id sent"                                       "CHAT=-100999" "$FAKE_LOG"
reject "  token never in the log"                             "TEST-ONLY-fake-bot-token" out
run "first failure with no history: DOWN alert"               1 1 API_URL="$BASE/bad"
run "history unreadable: DOWN, saying it may not be new"      1 1 API_URL="$BASE/bad" HISTORY=unreadable
expect "  ...says the history could not be read"              "could not be read" "$FAKE_LOG"
run "2nd failing run: no message (no storm)"                  1 0 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T failure success)"
run "4th failing run (45 min): no message"                    1 0 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T $(rep 3 failure) success)"
run "5th failing run (1 h after the first): STILL DOWN"       1 1 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T $(rep 4 failure) success)"
expect "  reminder says ~1 h 0 min"                           "STILL DOWN (~1 h 0 min)" "$FAKE_LOG"
run "6th failing run: no message"                             1 0 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T $(rep 5 failure) success)"
run "full old window (24 failed runs): reminder, not DOWN"    1 1 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T $(rep 24 failure) success)"
expect "  reminder says ~6 h 0 min"                           "STILL DOWN (~6 h 0 min)" "$FAKE_LOG"
H=$((T - T % 3600 + 60))   # one minute past a clock hour
run "no success in view: reminder says at least"              1 1 API_URL="$BASE/bad" NOW=$H PREV_RUNS="$(runs_before $H $(rep 8 failure))"
expect "  ...at least 2 h 0 min"                              "STILL DOWN (at least 2 h 0 min)" "$FAKE_LOG"
run "cancelled runs neither count nor break the streak"      1 1 API_URL="$BASE/bad" NOW=$T PREV_RUNS="$(runs_before $T failure cancelled timed_out failure success)"
expect "  ...reminder at 1 h (time, not a count of runs)"     "STILL DOWN (~1 h 0 min)" "$FAKE_LOG"
run "gaps in the schedule: reminder when the hour passes"    1 1 API_URL="$BASE/bad" NOW=$T PREV_RUNS="failure:$((T - 2000)) failure:$((T - 4000)) success:$((T - 5000))"
run "this run's API start wins over the (later) clock"        1 0 API_URL="$BASE/missing" NOW=$((T + 30)) PREV_RUNS="this:$((T - 5)) $(runs_before $T $(rep 4 failure) success)"
run "  ...the run after it sends the reminder"                1 1 API_URL="$BASE/missing" NOW=$((T + 925)) PREV_RUNS="this:$((T + 895)) failure:$((T - 5)) $(runs_before $T $(rep 4 failure) success)"
run "runs 8 h apart: one reminder, not one per hour missed"   1 1 API_URL="$BASE/missing" NOW=$T PREV_RUNS="failure:$((T - 28800)) failure:$((T - 57600)) success:$((T - 86400))"
expect "  ...with the real length"                            "STILL DOWN (~16 h 0 min)" "$FAKE_LOG"
run "  ...and one RECOVERED"                                  0 1 NOW=$T PREV_RUNS="failure:$((T - 28800)) failure:$((T - 57600)) success:$((T - 86400))"
run "recovery after failures: RECOVERED"                      0 1 NOW=$T PREV_RUNS="$(runs_before $T failure failure success)"
expect "  recovery says ~30 min"                              "RECOVERED (down for ~30 min)" "$FAKE_LOG"
run "recovery with no success in view says at least"         0 1 NOW=$T PREV_RUNS="$(runs_before $T $(rep 30 failure))"
expect "  ...at least 7 h 30 min"                             "RECOVERED (down for at least 7 h 30 min)" "$FAKE_LOG"
run "status off by default: only the API is checked"          1 1 API_URL="$BASE/bad" STATUS_URL="$BASE/nonexistent"
reject "  status URL not checked"                             "/nonexistent" out
run "WATCH_STATUS=on: status is checked too"                  1 1 STATUS_URL="$BASE/bad" WATCH_STATUS=on
expect "  status URL in the alert"                            "$BASE/bad" "$FAKE_LOG"
run "manual run, dry run, bad extra URL: nothing sent"        1 0 EVENT=workflow_dispatch DRY_RUN=true EXTRA_URL="https://127.0.0.1:1/x"
expect "  dry run prints the would-be alert"                  "would send to Telegram" out
run "manual run, real send, failing: one message"             1 1 EVENT=workflow_dispatch API_URL="$BASE/bad"
run "manual run, all ok: silent"                              0 0 EVENT=workflow_dispatch
run "no secrets: warning, nothing sent, still red"            1 0 API_URL="$BASE/bad" TELEGRAM_BOT_TOKEN= TELEGRAM_CHAT_ID=
expect "  missing-secrets warning"                            "::warning::TELEGRAM_BOT_TOKEN" out
touch "$FAKE_TG_FAIL"
run "Telegram down: 4 attempts (3 retries), then a warning"   1 4 API_URL="$BASE/bad"
expect "  delivery-failed warning"                            "Telegram delivery failed" out
reject "  token not in the error output"                      "TEST-ONLY-fake-bot-token" out
rm -f "$FAKE_TG_FAIL"
run "EXTRA_URL must be https"                                 2 0 EXTRA_URL="http://example.test/"
# shellcheck disable=SC2016  # the literal \$(id) is the point: it must be refused, never expanded
run "EXTRA_URL with shell characters is refused"              2 0 EXTRA_URL='https://example.test/$(id)'
run "EXTRA_URL with a space is refused"                       2 0 EXTRA_URL='https://example.test/a b'

# --- history.sh (fake gh) ------------------------------------------------------------------------------------------
hist() {  # hist <ENV=VALUE ...>: runs history.sh; sets out (stdout), err (stderr), rc, calls (GETs made)
  : > "$FAKE_GH_LOG"
  out=$(env -i PATH="$GHPATH" HOME="$HOME" FAKE_GH_LOG="$FAKE_GH_LOG" FAKE_RUNS="$FAKE_RUNS" \
        GITHUB_REPOSITORY=owner/saytech-watch GITHUB_RUN_ID=999999 "$@" ./history.sh 2>"$tmp/err")
  rc=$?; err=$(cat "$tmp/err"); calls=$(grep -c '^GET .*/workflows/watch.yml/runs' "$FAKE_GH_LOG")
}
# check <name> <one command>. ONE condition per check: in `check "..." [ A ] && [ B ]` the shell ends the check at
# the first &&, so B is never counted. The guard at the end of this file refuses that form.
check() {
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf 'PASS  %s\n' "$name"
  else fail=$((fail + 1)); printf 'FAIL  %s\n  out=%s\n  err=%s\n  rc=%s calls=%s\n' "$name" "${out:0:200}" "$err" "$rc" "$calls"; fi
}
words() { wc -w <<<"$1" | tr -d ' '; }
has() { grep -qF -- "$2" <<<"$1"; }     # has <text> <fixed string>
lacks() { ! has "$1" "$2"; }

{ for i in $(seq 1 150); do echo "$((5000 - i)) failure $((T - 900 * i))"; done; echo "4000 success $((T - 900 * 151))"
  for i in $(seq 1 60); do echo "$((3000 - i)) failure $((T - 900 * (151 + i)))"; done; } > "$FAKE_RUNS"
hist PER_PAGE=100
check "history: pages back until a success: exit 0"          [ "$rc" = 0 ]
check "  ...2 pages"                                          [ "$calls" = 2 ]
check "  ...151 runs"                                         [ "$(words "$out")" = 151 ]
check "history: newest first, conclusion:epoch from the API" [ "${out%% *}" = "failure:$((T - 900))" ]
check "history: stops at the success"                        [ "${out##* }" = "success:$((T - 900 * 151))" ]
hist PER_PAGE=100 MAX_PAGES=1
check "history: no success in view: exit 0"                  [ "$rc" = 0 ]
check "  ...stops at MAX_PAGES"                               [ "$calls" = 1 ]
check "  ...100 runs"                                         [ "$(words "$out")" = 100 ]
printf '%s\n' "999999 failure $((T - 60))" "41 success $((T - 900))" > "$FAKE_RUNS"
hist
check "history: leaves this run out"                         [ "$out" = "success:$((T - 900))" ]
check "  ...a short page ends it"                             [ "$calls" = 1 ]
check "  ...its start unreadable: said, code only"            has "$err" "this run's start unreadable (HTTP 404): using the clock"
check "  ...no response text printed"                         lacks "$out$err" SECRET-RESPONSE
hist FAKE_STARTED=$((T - 61))
check "history: this run's own start comes first"            [ "$out" = "this:$((T - 61)) success:$((T - 900))" ]
check "  ...and is not counted as a previous run"             has "$err" "previous runs read: 1"
hist FAKE_GH_FAIL=403
check "history unreadable: exit 3"                           [ "$rc" = 3 ]
check "  ...the status code only"                             [ "$err" = "history unreadable (HTTP 403)" ]
check "  ...no runs printed"                                  [ -z "$out" ]
check "  ...no response text printed"                         lacks "$out$err" SECRET-RESPONSE

# --- over consecutive runs: history.sh → watch.sh, each run's outcome added to the history -------------------------
# one_run <id> <start epoch> <API URL> [ENV=VALUE for history.sh ...]: one scheduled run. As on GitHub, the script's
# clock is LAG seconds past the start time the API reports. The outcome is added to the history.
LAG=30
one_run() {
  local id=$1 t=$2 api=$3 prev rc c; shift 3
  : > "$FAKE_GH_LOG"
  prev=$(env -i PATH="$GHPATH" FAKE_GH_LOG="$FAKE_GH_LOG" FAKE_RUNS="$FAKE_RUNS" GITHUB_REPOSITORY=owner/saytech-watch \
         GITHUB_RUN_ID="$id" FAKE_STARTED="$t" "$@" ./history.sh 2>/dev/null)
  grep -c '^GET .*/workflows/watch.yml/runs' "$FAKE_GH_LOG" >> "$tmp/gets"
  env -i PATH="$PATH" API_URL="$api" TELEGRAM_API="$BASE" TELEGRAM_BOT_TOKEN="$TOKEN" TELEGRAM_CHAT_ID=-100999 \
      EVENT=schedule NOW=$((t + LAG)) PREV_RUNS="$prev" ./watch.sh >/dev/null 2>&1
  rc=$?
  if [ "$rc" = 1 ]; then c=failure; else c=success; fi
  add_run "$id $c $t"
}
add_run() { printf '%s\n' "$1" | cat - "$FAKE_RUNS" > "$tmp/r" && mv "$tmp/r" "$FAKE_RUNS"; }
# simulate <failing runs> <step before which a cancelled run is inserted, or 0> [seconds every run after the first
# failing one starts early]: one success, then <n> failing runs, then a passing one. The fake API serves 24 runs a
# page, like the old fixed window.
simulate() {
  local n=$1 cancel_at=$2 early=${3:-0} t=$T id=1000 step api
  : > "$FAKE_LOG"; : > "$tmp/gets"
  echo "$id success $t" > "$FAKE_RUNS"
  for step in $(seq 1 $((n + 1))); do
    if [ "$step" = "$cancel_at" ]; then t=$((t + 900)); id=$((id + 1)); add_run "$id cancelled $t"; fi
    t=$((t + 900)); id=$((id + 1))
    [ "$step" != 2 ] || t=$((t - early))
    api="$BASE/missing"; [ "$step" -le "$n" ] || api="$BASE/ok"   # a 404: failing, and curl doesn't retry it
    one_run "$id" "$t" "$api" PER_PAGE=24
  done
}
# endless <runs read>: 8 more failing runs (2 hours) when only that many runs can be read, all of them failed.
# The oldest one read moves forward with each run.
endless() {
  local i id=2000
  : > "$FAKE_LOG"; : > "$FAKE_RUNS"
  for i in $(seq 40 -1 1); do id=$((id + 1)); add_run "$id failure $((T - 900 * i))"; done
  for i in $(seq 0 7); do id=$((id + 1)); one_run "$id" $((T + 900 * i)) "$BASE/missing" PER_PAGE="$1" MAX_PAGES=1; done
}
count() { grep -c -- "$1" "$FAKE_LOG"; }
simulate 30 0
check "30 failing runs (past the old 24-run window): 1 DOWN"   [ "$(count 'DOWN from outside')" = 1 ]
check "  ...a reminder each hour: 7"                          [ "$(count 'STILL DOWN')" = 7 ]
check "  ...RECOVERED with the real length (~7 h 30 min)"     [ "$(count 'RECOVERED (down for ~7 h 30 min)')" = 1 ]
check "  ...history paged past 24 runs"                       [ "$(sort -n "$tmp/gets" | tail -n 1)" -ge 2 ]
check "  ...9 messages in all"                                [ "$(grep -c '^---$' "$FAKE_LOG")" = 9 ]
simulate 30 10
check "same with a cancelled run in it: 1 DOWN"               [ "$(count 'DOWN from outside')" = 1 ]
check "  ...7 hourly reminders"                               [ "$(count 'STILL DOWN')" = 7 ]
check "  ...RECOVERED ~7 h 45 min (the cancelled 15 min count)" [ "$(count 'RECOVERED (down for ~7 h 45 min)')" = 1 ]
simulate 3 0
check "3 failing runs: 1 DOWN"                               [ "$(count 'DOWN from outside')" = 1 ]
check "  ...no reminder"                                      [ "$(count 'STILL DOWN')" = 0 ]
check "  ...RECOVERED ~45 min"                                [ "$(count 'RECOVERED (down for ~45 min)')" = 1 ]
simulate 30 0 5
check "runs starting 5 s before each hour mark: 1 DOWN"      [ "$(count 'DOWN from outside')" = 1 ]
check "  ...7 reminders, none repeated"                       [ "$(count 'STILL DOWN')" = 7 ]
for n in 21 22 23 24; do
  endless "$n"
  check "no success in view, $n runs read: 2 reminders in 2 h" [ "$(count 'STILL DOWN (at least')" = 2 ]
  check "  ...and nothing else"                               [ "$(grep -c '^---$' "$FAKE_LOG")" = 2 ]
done

# --- keepalive.sh (fake gh) --------------------------------------------------------------------------------------
keep() {
  : > "$FAKE_GH_LOG"
  out=$(env -i PATH="$GHPATH" FAKE_GH_LOG="$FAKE_GH_LOG" GITHUB_REPOSITORY=owner/saytech-watch "$@" ./keepalive.sh 2>&1)
  rc=$?; err=""; calls=$(grep -c '^ENABLE ' "$FAKE_GH_LOG")
}
keep FAKE_STATE_watch_yml=active FAKE_STATE_keepalive_yml=disabled_inactivity
check "keepalive: active and disabled_inactivity: exit 0"    [ "$rc" = 0 ]
check "  ...both enabled"                                     [ "$calls" = 2 ]
keep FAKE_STATE_watch_yml=disabled_manually FAKE_STATE_keepalive_yml=active
check "keepalive: a manual pause: exit 0"                    [ "$rc" = 0 ]
check "  ...the paused workflow is NOT enabled"               lacks "$(cat "$FAKE_GH_LOG")" "ENABLE watch.yml"
check "  ...the other one is"                                 has "$(cat "$FAKE_GH_LOG")" "ENABLE keepalive.yml"
check "  ...and it says so"                                   has "$out" "skipped: watch.yml is disabled_manually"
keep FAKE_STATE_watch_yml=disabled_fork
check "keepalive: an unknown state is NOT enabled"           lacks "$(cat "$FAKE_GH_LOG")" "ENABLE watch.yml"
check "  ...only the other workflow is"                       [ "$calls" = 1 ]
check "  ...and it is named"                                  has "$out" "skipped: watch.yml (state: disabled_fork)"
keep DRY_RUN=true
check "keepalive: dry run enables nothing"                   [ "$calls" = 0 ]
check "  ...and says what it would do"                        has "$out" "would enable: watch.yml (was active)"
keep FAKE_GH_FAIL=404
check "keepalive: unreadable state: red"                     [ "$rc" = 1 ]
check "  ...nothing enabled"                                  [ "$calls" = 0 ]
check "  ...the status code is printed"                       has "$out" "state unreadable (HTTP 404)"
check "  ...no response text printed"                         lacks "$out" SECRET-RESPONSE

# --- these tests themselves -----------------------------------------------------------------------------------------
check "every check has ONE condition (nothing after it)"     [ -z "$(grep -nE '^ *check .*([&][&]|[|][|])' tests/run.sh)" ]

echo "----"; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
