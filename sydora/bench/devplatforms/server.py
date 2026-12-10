#!/usr/bin/env python3
"""Local fixture server for the developer-workload benchmark (RF-012).

Serves sydora/bench/devplatforms/fixtures and emulates the traffic shapes
of developer services, deterministically and offline:

  /sse/stream?tokens=N&rate=R  a streamed answer (AI chat), N tokens at R/s
  /sse/tail?rate=R             a live log tail (cloud log explorers), endless
  /api/poll?name=X             a poll a dashboard makes on a timer
  /api/upload                  accepts a body slowly (file upload in progress)
  /ws                          a WebSocket: idle sync channel (?mode=sync) or a
                               remote terminal (?mode=terminal) that prints a
                               line every 2 s and echoes input
  /stats[?reset=1]             counters: requests per path, streams finished
                               or aborted, sockets opened/closed

Only the standard library; binds 127.0.0.1. Counters let the benchmark see
background work without a consumer (polling of hidden tabs) and
interruptions of protected work (a terminal socket closed by a sleep).

  python3 -I server.py --port 0 --ready <file>   # writes the port to <file>
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import struct
import threading
import time
from collections import Counter
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

FIXTURES = Path(__file__).resolve().parent / "fixtures"
LOCK = threading.Lock()
STATS: Counter[str] = Counter()
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC11B65"


def count(key: str, amount: int = 1) -> None:
    with LOCK:
        STATS[key] += amount


class Handler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(FIXTURES), **kwargs)

    def log_message(self, format, *args):  # quiet: counters are the record
        pass

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    # Routing ---------------------------------------------------------------

    def do_GET(self):
        url = urlparse(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        count("GET " + url.path)
        if url.path == "/stats":
            with LOCK:
                body = json.dumps(dict(STATS), sort_keys=True).encode()
                if query.get("reset"):
                    STATS.clear()
            return self.reply(200, body, "application/json")
        if url.path == "/sse/stream":
            return self.stream(int(query.get("tokens", "400")), float(query.get("rate", "40")), "stream")
        if url.path == "/sse/tail":
            return self.stream(10**9, float(query.get("rate", "2")), "tail")
        if url.path == "/api/poll":
            count("poll " + query.get("name", "?"))
            return self.reply(200, json.dumps({"t": time.time(), "value": STATS["GET /api/poll"] % 97}).encode(),
                              "application/json")
        if url.path == "/ws":
            return self.websocket(query.get("mode", "sync"))
        return super().do_GET()

    def do_POST(self):
        url = urlparse(self.path)
        count("POST " + url.path)
        length = int(self.headers.get("Content-Length") or 0)
        received = 0
        try:
            while received < length:
                chunk = self.rfile.read(min(65536, length - received))
                if not chunk:
                    break
                received += len(chunk)
                time.sleep(0.05)  # a slow uplink: the upload takes a while
        except OSError:
            pass
        count("upload finished" if received >= length else "upload aborted")
        self.reply(200, json.dumps({"received": received}).encode(), "application/json")

    def reply(self, status: int, body: bytes, kind: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    # Streams -----------------------------------------------------------------

    def stream(self, tokens: int, rate: float, name: str) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        count(f"{name} started")
        try:
            for index in range(tokens):
                self.wfile.write(f"data: token{index} \n\n".encode())
                self.wfile.flush()
                time.sleep(1 / rate)
            self.wfile.write(b"event: done\ndata: end\n\n")
            self.wfile.flush()
            count(f"{name} finished")
        except OSError:
            count(f"{name} aborted")
        self.close_connection = True

    # WebSocket (RFC 6455, text frames, enough for the fixtures) ---------------

    def websocket(self, mode: str) -> None:
        key = self.headers.get("Sec-WebSocket-Key")
        if not key:
            return self.reply(400, b"websocket expected", "text/plain")
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        count(f"ws {mode} opened")
        self.connection.settimeout(2.0 if mode == "terminal" else 30.0)
        line = 0
        try:
            while True:
                try:
                    frame = self.read_frame()
                    if frame is None:
                        break
                    self.send_frame(b"echo:" + frame)
                except TimeoutError:
                    if mode == "terminal":
                        line += 1
                        self.send_frame(f"$ build step {line} ok".encode())
                    else:
                        self.send_frame(b"ping")
        except OSError:
            pass
        count(f"ws {mode} closed")
        self.close_connection = True

    def read_frame(self) -> bytes | None:
        head = self.rfile.read(2)
        if len(head) < 2:
            return None
        opcode, length = head[0] & 0x0F, head[1] & 0x7F
        if length == 126:
            length = struct.unpack(">H", self.rfile.read(2))[0]
        elif length == 127:
            length = struct.unpack(">Q", self.rfile.read(8))[0]
        mask = self.rfile.read(4) if head[1] & 0x80 else b"\0\0\0\0"
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(length)))
        if opcode == 0x8:
            return None
        return data

    def send_frame(self, data: bytes) -> None:
        header = bytes([0x81, len(data)]) if len(data) < 126 else bytes([0x81, 126]) + struct.pack(">H", len(data))
        self.wfile.write(header + data)
        self.wfile.flush()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--ready", help="file to write the port to once listening")
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    if args.ready:
        Path(args.ready).write_text(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
