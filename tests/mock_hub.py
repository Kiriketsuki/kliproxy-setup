"""A stand-in for one hub pool: the proxy, its management API and the router status.

Usage: python3 mock_hub.py <port> <pool> <state.json>

The state file holds {"files": [...], "status": {...}, "models": n}. The server reads it
for each request and writes it back after a change, so a test can read the result.
An optional "management_delay" in seconds makes each management call that much slower,
like a proxy that is in swap.
The management API checks the key in keys/<pool>.mgmt next to the state file, or in
keys/<pool>.mgmt.server when that file exists.
"""

import json
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT, POOL, STATE = int(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
KEYS = STATE.parent / "keys"


def load() -> dict:
    return json.loads(STATE.read_text())


def save(state: dict) -> None:
    STATE.write_text(json.dumps(state, indent=2))


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:
        return

    def reply(self, code: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def management_key_ok(self) -> bool:
        sent = self.headers.get("Authorization", "").removeprefix("Bearer ").strip()
        # A test writes <pool>.mgmt.server to make the mock expect another key.
        server = KEYS / f"{POOL}.mgmt.server"
        return sent == (server if server.exists() else KEYS / f"{POOL}.mgmt").read_text().strip()

    def access_key_ok(self) -> bool:
        return self.headers.get("X-Api-Key", "").strip() == (KEYS / f"{POOL}.access").read_text().strip()

    def route(self, method: str) -> None:
        url = urllib.parse.urlparse(self.path)
        query = urllib.parse.parse_qs(url.query)
        state = load()
        if url.path == "/v1/models" and method == "GET":
            if not self.access_key_ok():
                return self.reply(401, {"error": "bad key"})
            return self.reply(200, {"data": [{"id": f"m{i}"} for i in range(state.get("models", 3))]})
        if url.path == f"/status/{POOL}" and method == "GET":
            if not self.access_key_ok():
                return self.reply(401, {"error": "bad key"})
            status = dict(state["status"])
            status.setdefault("updated_epoch", int(time.time()) - status.pop("age", 5))
            return self.reply(200, status)
        if not url.path.startswith("/v0/management/"):
            return self.reply(404, {"error": "not found"})
        time.sleep(state.get("management_delay", 0))
        if not self.management_key_ok():
            return self.reply(401, {"error": "bad management key"})
        path = url.path.removeprefix("/v0/management")
        if path == "/auth-files" and method == "GET":
            return self.reply(200, {"files": state["files"]})
        if path == "/auth-files" and method == "DELETE":
            name = query.get("name", [""])[0]
            kept = [entry for entry in state["files"] if entry["name"] != name]
            if len(kept) == len(state["files"]):
                return self.reply(404, {"error": "auth file not found"})
            save({**state, "files": kept})
            return self.reply(200, {"status": "ok"})
        if path == "/auth-files/status" and method == "PATCH":
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            files = [
                {**entry, "disabled": bool(body["disabled"])} if entry["name"] == body.get("name") else entry
                for entry in state["files"]
            ]
            save({**state, "files": files})
            return self.reply(200, {"status": "ok"})
        return self.reply(404, {"error": "not found"})

    def do_GET(self) -> None:
        self.route("GET")

    def do_DELETE(self) -> None:
        self.route("DELETE")

    def do_PATCH(self) -> None:
        self.route("PATCH")


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
