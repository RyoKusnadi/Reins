#!/usr/bin/env python3
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

port_file, log_file, updates_file = (Path(a) for a in sys.argv[1:4])


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def record(self, body: bytes) -> None:
        entry = {
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body.decode("utf-8", "replace"),
        }
        with log_file.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry) + "\n")

    def reply(self, value) -> None:
        data = json.dumps(value).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.record(b"")
        if "/getUpdates" in self.path:
            updates = json.loads(updates_file.read_text()) if updates_file.exists() else []
            self.reply({"ok": True, "result": updates})
        else:
            self.reply({"ok": False})

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0") or 0))
        self.record(body)
        if self.path.startswith("/redirect"):
            self.send_response(302)
            self.send_header("Location", "/landed")
            self.end_headers()
            return
        if self.path.startswith("/fail"):
            self.send_response(500)
            self.end_headers()
            return
        self.reply({"ok": True, "status": 1})


server = HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]))
server.serve_forever()
