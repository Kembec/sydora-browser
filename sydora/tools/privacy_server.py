#!/usr/bin/env python3
"""Local HTTP server for the privacy gate (sydora/dev/privacy-gate.sh).

Serves the self-test's pages on 127.0.0.1 and tells each request which
cookies it carried, so `--privacy-test` can prove that a public fetch
sends none and that one profile's cookie never reaches another profile.

Only cookie *names* are recorded, never values; paths are recorded without
their query. Nothing leaves the machine.

  /page/<name>        a small page
  /set/<tag>          sets cookie sydora_gate_<tag> (credentialed fetches)
  /probe/<label>      JSON {"label": …, "cookies": [names]} for the caller
  anything else       404
"""
import argparse
import json
import re
import sys
import threading
from typing import Optional, TextIO
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TAG = re.compile(r"^[a-z0-9_-]{1,32}$")


def cookie_names(header):
    if not header:
        return []
    jar = SimpleCookie()
    try:
        jar.load(header)
    except Exception:  # a malformed header still counts as "carried cookies"
        return ["<unparsed>"]
    return sorted(jar.keys())


class Handler(BaseHTTPRequestHandler):
    log_lock = threading.Lock()
    log_file: Optional[TextIO] = None

    def log_message(self, format, *args):  # noqa: A002 - quiet; the JSONL log is the record
        del format, args

    def record(self, status, names):
        entry = {"path": self.path.split("?", 1)[0], "status": status, "cookies": names}
        assert self.log_file is not None
        with self.log_lock:
            self.log_file.write(json.dumps(entry) + "\n")
            self.log_file.flush()

    def send(self, status, body, ctype, extra=None):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for name, value in (extra or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802 (http.server API)
        names = cookie_names(self.headers.get("Cookie"))
        path = self.path.split("?", 1)[0]
        parts = path.strip("/").split("/")
        if len(parts) == 2 and parts[0] == "page" and TAG.match(parts[1]):
            self.record(200, names)
            return self.send(200, f"<!doctype html><title>{parts[1]}</title><p>{parts[1]}", "text/html")
        if len(parts) == 2 and parts[0] == "set" and TAG.match(parts[1]):
            self.record(200, names)
            # SameSite=None: the browser-process request has no first-party site.
            cookie = f"sydora_gate_{parts[1]}=1; Path=/; Max-Age=600; SameSite=None; Secure"
            return self.send(200, "{}", "application/json", {"Set-Cookie": cookie})
        if len(parts) == 2 and parts[0] == "set-lax" and TAG.match(parts[1]):
            self.record(200, names)
            # SameSite=Lax, like most sites' login (GitHub's): only a request
            # that belongs to this site may set or send it (a site fetch).
            cookie = f"sydora_lax_{parts[1]}=1; Path=/; Max-Age=600; SameSite=Lax"
            return self.send(200, "{}", "application/json", {"Set-Cookie": cookie})
        if len(parts) == 2 and parts[0] == "probe" and TAG.match(parts[1]):
            self.record(200, names)
            return self.send(200, json.dumps({"label": parts[1], "cookies": names}), "application/json")
        self.record(404, names)
        return self.send(404, "", "text/plain")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--log", required=True)
    args = parser.parse_args()
    Handler.log_file = open(args.log, "a", encoding="utf-8")
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(args.port_file, "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
