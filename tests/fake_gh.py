"""Local stand-in for `gh api` (tests only: nothing leaves the machine). The real --jq filter is applied with jq.

  GET  .../actions/workflows/watch.yml/runs?...&per_page=N&page=P   runs from $FAKE_RUNS ("id conclusion epoch"
                                                                     lines, newest first), paged like the API
  GET  .../actions/runs/<id>                                         {"run_started_at": $FAKE_STARTED (epoch)},
                                                                     or a 404 when that is not set
  GET  .../actions/workflows/<wf>                                    {"state": $FAKE_STATE_<wf, . as _>}
  PUT  .../actions/workflows/<wf>/enable                             recorded as "ENABLE <wf>"
Every call is recorded in $FAKE_GH_LOG. $FAKE_GH_FAIL=<code> makes every call fail the way gh does (exit 1, an
error line ending "(HTTP <code>)" that also holds a response text the scripts must never print)."""
import datetime
import json
import os
import subprocess
import sys
import urllib.parse


def iso(epoch):
    return datetime.datetime.fromtimestamp(int(epoch), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


args = sys.argv[1:]
assert args[0] == "api", args
args = args[1:]
method, jq, path = "GET", None, None
while args:
    a = args.pop(0)
    if a == "--method":
        method = args.pop(0)
    elif a == "--jq":
        jq = args.pop(0)
    else:
        path = a

with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(f"{method} {path}\n")

if os.environ.get("FAKE_GH_FAIL"):
    sys.stderr.write(f"gh: Resource not accessible SECRET-RESPONSE-TEXT (HTTP {os.environ['FAKE_GH_FAIL']})\n")
    sys.exit(1)

url = urllib.parse.urlparse(path)
parts = url.path.split("/")
if parts[-1] == "runs":
    q = dict(urllib.parse.parse_qsl(url.query))
    assert q["event"] == "schedule" and q["status"] == "completed", q
    per_page, page = int(q["per_page"]), int(q["page"])
    with open(os.environ["FAKE_RUNS"]) as f:
        rows = [line.split() for line in f if line.strip()]
    rows = rows[(page - 1) * per_page: page * per_page]
    body = {"total_count": len(rows), "workflow_runs": [
        {"id": int(i), "conclusion": c, "status": "completed",
         "run_started_at": iso(t)}
        for i, c, t in rows]}
elif parts[-2] == "runs":
    if not os.environ.get("FAKE_STARTED"):
        sys.stderr.write("gh: Not Found SECRET-RESPONSE-TEXT (HTTP 404)\n")
        sys.exit(1)
    body = {"id": int(parts[-1]), "run_started_at": iso(os.environ["FAKE_STARTED"])}
elif parts[-1] == "enable" and method == "PUT":
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(f"ENABLE {parts[-2]}\n")
    sys.exit(0)
else:
    body = {"state": os.environ.get("FAKE_STATE_" + parts[-1].replace(".", "_"), "active")}

text = json.dumps(body)
if jq is not None:
    sys.stdout.write(subprocess.run(["jq", "-r", jq], input=text, capture_output=True, text=True, check=True).stdout)
else:
    sys.stdout.write(text + "\n")
