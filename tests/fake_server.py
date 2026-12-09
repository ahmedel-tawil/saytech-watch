"""Local stand-in for the watched endpoints and for the Telegram API (tests only: nothing leaves the machine).
GET /ok → 200, GET /bad → 503. POST /bot<token>/sendMessage → recorded in $FAKE_LOG; 500 if $FAKE_TG_FAIL exists."""
import http.server
import os
import sys
import urllib.parse

LOG = os.environ["FAKE_LOG"]
FAIL_FLAG = os.environ["FAKE_TG_FAIL"]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response({"/ok": 200, "/bad": 503}.get(self.path, 404))
        self.end_headers()

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0))).decode()
        fields = {k: v[0] for k, v in urllib.parse.parse_qs(body).items()}
        with open(LOG, "a") as f:
            f.write(f"PATH={self.path}\nCHAT={fields.get('chat_id')}\nTEXT={fields.get('text')}\n---\n")
        self.send_response(500 if os.path.exists(FAIL_FLAG) else 200)
        self.end_headers()

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
