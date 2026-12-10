# saytech-watch

A tiny **outside watcher** for SayTech's platform. A scheduled GitHub Actions workflow checks public health
endpoints from GitHub's runners, outside our own infrastructure, and sends a Telegram message when they fail. It
exists for the one case our own monitoring cannot report: our infrastructure being down as a whole.

It is deliberately small: one shell script ([`watch.sh`](watch.sh)), one watch workflow (plus a weekly keepalive),
no third-party actions.

## What it watches

| URL | When |
|---|---|
| `https://api.saytech.ae/api/health/` | always |
| `https://status.saytech.ae/healthz` | when the repository **variable** `WATCH_STATUS` is `on` |

Every check is `curl -fsS -m 20 --retry 3`: an HTTP error, a timeout or a TLS error counts as a failure, after 3
retries.

Schedule: four times an hour (`7,22,37,52 * * * *`), off the busy quarter hours. **GitHub does not promise this.** It
documents that scheduled runs can be delayed or dropped under load. In a sample of 30 other public repositories with a
15-minute schedule (December 2026), 12 got about 90 runs a day and 18 only about 3, with gaps of about 8 hours and
up to 26. An outage between two runs is not seen, and the first alert can be as late as the gap.
Check what this repository really gets:
`gh run list -R ahmedel-tawil/saytech-watch --workflow watch.yml --event schedule`.

## Alerts

One Telegram message, without a repeat storm:

| Situation | Message |
|---|---|
| first failing run | 🔴 **DOWN from outside**, with each failing URL and curl's reason |
| still failing | nothing, except once each time another hour of downtime has passed: 🔴 **STILL DOWN (~2 h 0 min)**. Runs more than an hour apart: one per run |
| first passing run after failures | ✅ **RECOVERED (down for ~3 h 15 min)** |

A failing run also ends red. GitHub then sends its own "workflow failed" email to the user who last changed the
schedule, which is a second channel if Telegram itself is down.

**Why it works this way:** the state ("is this the first failure? since when?") is read from this workflow's own
history: the previous scheduled runs and their start times, through the API, with `actions: read`
([`history.sh`](history.sh)). That needs no cache, no artifact, no commits and no extra action. It pages back to the
last successful run, so the outage is measured in **time** from the first failed run: a late or skipped schedule
doesn't shift the reminders, and a long outage keeps its real length. Both ends of every comparison are run start
times from the API, so a run that starts seconds before the hour mark doesn't repeat a reminder. After ~10 days of
history without a success the real start is out of reach: the message then says "at least", and the reminder comes
once per clock hour instead. Cancelled or timed-out runs neither count nor break the streak. The cost is that the state
covers all URLs together: if a second URL starts failing while the first is already down, it shows up in the next
hourly reminder, not in an alert of its own. If the history can't be read, the log says
`history unreadable (HTTP <code>)` (the status code only) and a failing run alerts as if new, saying the history
could not be read (fail loud, not silent).

## Switch the status.saytech.ae check on or off

No code change: a repository variable (Settings → Secrets and variables → Actions → Variables):

```bash
gh variable set WATCH_STATUS --body on -R ahmedel-tawil/saytech-watch    # on, once status.saytech.ae is deployed
gh variable set WATCH_STATUS --body off -R ahmedel-tawil/saytech-watch   # off (or delete the variable)
```

## Secrets

Two repository **secrets**, set by DevOps (never committed, never printed: GitHub masks them in the logs):

```bash
gh secret set TELEGRAM_BOT_TOKEN -R ahmedel-tawil/saytech-watch   # prompts for the value: not in shell history
gh secret set TELEGRAM_CHAT_ID   -R ahmedel-tawil/saytech-watch
```

Without them the workflow still runs and turns red on a failure, but sends nothing (it prints a warning).

## Test it (no message is sent)

Run it by hand with a deliberately bad URL. `dry_run` is on by default: the run log prints the alert it WOULD send.

```bash
gh workflow run watch.yml -R ahmedel-tawil/saytech-watch -f dry_run=true \
  -f extra_url=https://api.saytech.ae/api/health/no-such-path
gh run watch -R ahmedel-tawil/saytech-watch
```

Set `-f dry_run=false` to send one real test message through the real channel. A manual run never changes the
alert state: only scheduled runs are counted.

Locally (needs bash, curl, python3, jq), against a fake server that also stands in for Telegram, and a fake `gh`
that serves run history and workflow states (it runs the real `--jq` filters through jq):

```bash
tests/run.sh
```

## Pause it

```bash
gh workflow disable watch.yml -R ahmedel-tawil/saytech-watch
gh workflow enable  watch.yml -R ahmedel-tawil/saytech-watch
```

A paused workflow stays paused: the weekly keepalive skips it (see below).

## The 60-day rule (keepalive)

GitHub disables scheduled workflows in a public repository after 60 days without repository activity.
[`keepalive.yml`](.github/workflows/keepalive.yml) runs weekly and re-enables both workflows through the API, with
`actions: write` and nothing else: no commits, no `contents` permission.

It never undoes a deliberate pause. [`keepalive.sh`](keepalive.sh) reads each workflow's state first and enables
only `active` (the call that keeps it alive) or `disabled_inactivity` (switched off by the 60-day rule). A workflow
paused with `gh workflow disable` is `disabled_manually`: it is left alone, and the run log says
`skipped: watch.yml is disabled_manually`. Errors print the HTTP status code only. To see what it would do:
`DRY_RUN=true GITHUB_REPOSITORY=ahmedel-tawil/saytech-watch ./keepalive.sh` (reads the states, changes nothing).

**Caveat:** GitHub does not document that this API call resets the 60-day timer. It is established community
practice (the API mode of the keepalive tools). If it ever stops working, the Actions tab shows "This scheduled
workflow is disabled because there hasn't been activity in this repository for at least 60 days". Fix: click
**Enable workflow** (or run the two `gh workflow enable` commands above for `watch.yml` and `keepalive.yml`), or
push any commit.

## Security

- This repository and its run logs are **public**: they contain only public hostnames and curl's one-line errors.
  No response bodies, no IPs, no internal names.
- Triggers are `schedule` and `workflow_dispatch` only. There is never a `pull_request` or `pull_request_target`
  trigger, so code from a fork never runs with the secrets. Only users with write access can start a manual run.
- `permissions: {}` at the top. The watch job gets `actions: read`; the keepalive job gets `actions: write`.
  The checkout keeps no credentials.
- The only action used, `actions/checkout`, is pinned to a commit SHA.
- The Telegram URL (which holds the bot token) reaches curl on stdin, never as an argument, and curl's error text
  for that call is discarded.
- `extra_url` is accepted only as a plain `https://` URL; anything else stops the run.

## License

[MIT](LICENSE)
