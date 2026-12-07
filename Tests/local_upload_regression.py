#!/usr/bin/env python3
"""Check throughput and interruption recovery against a controlled local server."""
import gzip
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import socket
import subprocess
import sys
import threading
import time


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    accepted = 0
    lock = threading.Lock()
    interrupted_until = {}

    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError):
            # Normal when the test deadline cancels an unfinished payload.
            pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        if self.path == "/encoded":
            body = gzip.compress(b"x" * 1_000_000)
            self.send_response(200)
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != "/recover-download":
            self.reject()
            return
        size = 512 * 1024
        is_interrupted = self.is_interrupted()
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.end_headers()
        block = bytes(16 * 1024)
        for _ in range(2 if is_interrupted else size // len(block)):
            self.wfile.write(block)
            time.sleep(0.016)
        if is_interrupted:
            self.disconnect()

    def is_interrupted(self):
        with self.lock:
            now = time.monotonic()
            return now < Handler.interrupted_until.setdefault(self.path, now + 1.75)

    def disconnect(self):
        self.close_connection = True
        self.connection.shutdown(socket.SHUT_RDWR)

    def reject(self):
        self.send_response(403)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def do_PUT(self):
        if self.path == "/reject":
            self.reject()
            return
        if self.path == "/recover-upload" and self.is_interrupted():
            self.rfile.read(16 * 1024)
            self.disconnect()
            return
        size = int(self.headers.get("Content-Length", "0"))
        rate = {"/slow": 16_384, "/cadence": 262_144, "/fast": 3_000_000}.get(self.path, 1_000_000)
        received = 0
        start = time.monotonic()
        try:
            while received < size:
                block = self.rfile.read(min(16_384, size - received))
                if not block:
                    return
                received += len(block)
                delay = received / rate - (time.monotonic() - start)
                if delay > 0:
                    time.sleep(delay)
            with self.lock:
                Handler.accepted += received
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            return


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
try:
    url = f"http://127.0.0.1:{server.server_port}/upload"
    runner = Path(__file__).with_name("transfer_engine_regression.py")
    subprocess.run([sys.executable, str(runner), url], check=True)
    print(f"PASS: independent server accepted {Handler.accepted} payload bytes; no remote services were used")
finally:
    server.shutdown()
    server.server_close()
