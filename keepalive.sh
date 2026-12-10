#!/usr/bin/env bash
# saytech-watch keepalive: re-enable this repo's scheduled workflows so GitHub's 60-day rule never turns them off,
# WITHOUT undoing a deliberate pause. Each workflow's state is read first:
#   active, disabled_inactivity  → enable (the call that keeps it alive, or brings it back after the 60 days)
#   disabled_manually            → left alone: someone paused it on purpose (re-enable it by hand)
#   anything else                → left alone, and said so
# Errors print the HTTP status code only.
#
# Environment: GITHUB_REPOSITORY (owner/repo), GH_TOKEN (for gh); DRY_RUN=true prints what it would do.
set -uo pipefail
DRY_RUN=${DRY_RUN:-false}
rc=0

http_code() { grep -oE 'HTTP [0-9]{3}' "$1" | head -n 1 | cut -d' ' -f2; }

for wf in watch.yml keepalive.yml; do
  errfile=$(mktemp)
  if ! state=$(gh api "repos/${GITHUB_REPOSITORY}/actions/workflows/${wf}" --jq .state 2>"$errfile"); then
    echo "::warning::${wf}: state unreadable (HTTP $(http_code "$errfile")); not touched"
    rm -f "$errfile"; rc=1; continue
  fi
  case "$state" in
    active|disabled_inactivity)
      if [ "$DRY_RUN" = "true" ]; then
        echo "[dry run] would enable: ${wf} (was ${state})"
      elif gh api --method PUT "repos/${GITHUB_REPOSITORY}/actions/workflows/${wf}/enable" >/dev/null 2>"$errfile"; then
        echo "enabled: ${wf} (was ${state})"
      else
        echo "::warning::${wf}: enable failed (HTTP $(http_code "$errfile"))"; rc=1
      fi
      ;;
    disabled_manually)
      echo "skipped: ${wf} is disabled_manually (a deliberate pause: left alone)"
      ;;
    *)
      echo "skipped: ${wf} (state: ${state:-unknown})"
      ;;
  esac
  rm -f "$errfile"
done
exit "$rc"
