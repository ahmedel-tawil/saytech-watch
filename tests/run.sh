#!/usr/bin/env bash
# Local tests for watch.sh against a fake server: no real endpoint, no real Telegram message.
#   tests/run.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
tmp=$(mktemp -d)
port=$((20000 + RANDOM % 20000))
export FAKE_LOG="$tmp/telegram.log" FAKE_TG_FAIL="$tmp/tg-fail"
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
run "all up after a success: silent"                          0 0 PREV_CONCLUSIONS="success failure"
run "first failure: DOWN alert"                               1 1 API_URL="$BASE/bad" PREV_CONCLUSIONS="success"
expect "  DOWN text names the URL and the reason"             "DOWN from outside" "$FAKE_LOG"
expect "  ...with curl's reason"                              "returned error: 503" "$FAKE_LOG"
expect "  token reached the (fake) Telegram path"             "PATH=/bot$TOKEN/sendMessage" "$FAKE_LOG"
expect "  chat id sent"                                       "CHAT=-100999" "$FAKE_LOG"
reject "  token never in the log"                             "TEST-ONLY-fake-bot-token" out
run "first failure with no history: DOWN alert"               1 1 API_URL="$BASE/bad"
run "2nd failing run: no message (no storm)"                  1 0 API_URL="$BASE/bad" PREV_CONCLUSIONS="failure success"
run "4th failing run: no message"                             1 0 API_URL="$BASE/bad" PREV_CONCLUSIONS="failure failure failure success"
run "5th failing run (~1 h): STILL DOWN reminder"             1 1 API_URL="$BASE/bad" PREV_CONCLUSIONS="failure failure failure failure success"
expect "  reminder says ~75 min"                              "STILL DOWN (~75 min)" "$FAKE_LOG"
run "9th failing run: reminder again"                         1 1 API_URL="$BASE/bad" PREV_CONCLUSIONS="failure failure failure failure failure failure failure failure"
run "cancelled runs neither count nor break the streak"      1 1 API_URL="$BASE/bad" PREV_CONCLUSIONS="failure cancelled failure timed_out failure failure success"
run "recovery after failures: RECOVERED"                      0 1 PREV_CONCLUSIONS="failure failure success"
expect "  recovery says ~30 min"                              "RECOVERED (failing for ~30 min)" "$FAKE_LOG"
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

echo "----"; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
