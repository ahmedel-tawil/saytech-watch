#!/usr/bin/env bash
# saytech-watch: print the previous completed SCHEDULED runs of watch.yml, newest first, on one line as
# "conclusion:start-epoch" words (e.g. "failure:1765270800 success:1765269900"). watch.sh reads this as PREV_RUNS.
#
# Pages back until a successful run (the start of the current streak) or MAX_PAGES pages, so a long outage keeps
# its real start time. On an API error: prints "history unreadable (HTTP <code>)" (the status code only, never
# the response) to stderr and exits 3.
#
# The first word is "this:<start-epoch>": when THIS run started, by the API, so watch.sh compares start times with
# start times (its own clock runs some seconds later). If that one call fails, the word is left out and said so.
#
# Environment: GITHUB_REPOSITORY (owner/repo), GITHUB_RUN_ID (this run, left out), GH_TOKEN (for gh).
#   --- for local tests only: PER_PAGE (default 100), MAX_PAGES (default 10: 1000 runs, ~10 days at 4 an hour)
set -uo pipefail

PER_PAGE=${PER_PAGE:-100}
MAX_PAGES=${MAX_PAGES:-10}
RUN_ID=${GITHUB_RUN_ID:-0}
[[ "$RUN_ID" =~ ^[0-9]+$ ]] || RUN_ID=0

runs=()
found=false
for page in $(seq 1 "$MAX_PAGES"); do
  errfile=$(mktemp)
  out=$(gh api "repos/${GITHUB_REPOSITORY}/actions/workflows/watch.yml/runs?event=schedule&status=completed&per_page=${PER_PAGE}&page=${page}" \
        --jq ".workflow_runs[] | select(.id != ${RUN_ID}) | \"\(.conclusion):\(.run_started_at | fromdateiso8601)\"" \
        2>"$errfile")
  rc=$?
  code=$(grep -oE 'HTTP [0-9]{3}' "$errfile" | head -n 1 | cut -d' ' -f2)
  rm -f "$errfile"
  if [ "$rc" -ne 0 ]; then
    echo "history unreadable (HTTP ${code:-unknown})" >&2
    exit 3
  fi
  n=0
  for run in $out; do
    n=$((n + 1))
    if [ "$found" = false ]; then
      runs+=("$run")
      [[ "$run" == success:* ]] && found=true   # the success ends the streak: nothing older is needed
    fi
  done
  # a short page is the end of the history
  if [ "$found" = true ] || [ "$n" -lt "$PER_PAGE" ]; then
    break
  fi
done

started=""
if [ "$RUN_ID" != 0 ]; then
  errfile=$(mktemp)
  started=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${RUN_ID}" --jq '.run_started_at | fromdateiso8601' 2>"$errfile")
  if [[ ! "$started" =~ ^[0-9]+$ ]]; then
    code=$(grep -oE 'HTTP [0-9]{3}' "$errfile" | head -n 1 | cut -d' ' -f2)
    echo "this run's start unreadable (HTTP ${code:-unknown}): using the clock" >&2
    started=""
  fi
  rm -f "$errfile"
fi
echo "previous runs read: ${#runs[@]}" >&2
echo "${started:+this:$started }${runs[*]:-}"
