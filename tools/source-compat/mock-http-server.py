#!/usr/bin/env python3
"""Local deterministic HTTP server for BookSourceNetwork protocol tests."""

import http.server
import json
import os
import socket
import sys
import threading
import time
from urllib.parse import urlsplit


attempts = {}
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        return

    def _read_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        return self.rfile.read(length) if length > 0 else b""

    def _attempt(self, key):
        with lock:
            attempts[key] = attempts.get(key, 0) + 1
            return attempts[key]

    def _json(self, payload, status=200, extra_headers=None):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for key, value in (extra_headers or {}):
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def _echo(self, status=200, extra_headers=None):
        body = getattr(self, "_request_body", b"")
        payload = {
            "method": self.command,
            "path": self.path,
            "body_hex": body.hex(),
            "body": body.decode("latin-1"),
            "headers": {key.lower(): value for key, value in self.headers.items()},
            "attempt": self._attempt(self.path),
        }
        self._json(payload, status=status, extra_headers=extra_headers)

    def do_GET(self):
        self._dispatch()

    def do_POST(self):
        self._dispatch()

    def _dispatch(self):
        self._request_body = self._read_body()
        path = urlsplit(self.path).path
        port = self.server.server_address[1]
        if path == "/echo":
            self._echo()
            return
        if path == "/set-cookie":
            body = b"cookie-set"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Set-Cookie", "sid=scope-a; Path=/; Max-Age=3600; HttpOnly")
            self.send_header("Set-Cookie", "theme=dark; Path=/; Max-Age=3600")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path in ("/redirect302", "/redirect307", "/redirect303", "/cross-redirect"):
            status = {
                "/redirect302": 302,
                "/redirect307": 307,
                "/redirect303": 303,
                "/cross-redirect": 302,
            }[path]
            target = (f"http://localhost:{port}/echo"
                      if path == "/cross-redirect" else "/echo")
            self.send_response(status)
            self.send_header("Location", target)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redirect403":
            self.send_response(302)
            self.send_header("Location", "/status403-challenge")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/status403":
            body = (b"<html>captcha challenge SECRET-BODY" + b"x" * 600
                    + b"TAIL-MARKER</html>")
            self.send_response(403)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/status403-challenge":
            body = (b"<html><title>Just a moment...</title><body>"
                    b"captcha challenge SECRET-BODY"
                    b"/cdn-cgi/challenge-platform" + b"x" * 600
                    + b"TAIL-MARKER</body></html>")
            self.send_response(403)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("cf-mitigated", "challenge")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/status429":
            body = b"rate limited"
            self.send_response(429)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Retry-After", "0")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path in ("/flaky", "/flaky-post"):
            attempt = self._attempt(self.path)
            if attempt == 1:
                body = b"temporary unavailable"
                self.send_response(503)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self._echo()
            return
        if path == "/flaky429":
            attempt = self._attempt(self.path)
            if attempt == 1:
                body = b"rate limited"
                self.send_response(429)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Retry-After", "0")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self._echo()
            return
        if path == "/redirect-loop":
            self.send_response(302)
            self.send_header("Location", "/redirect-loop")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/gbk":
            body = "中文GBK".encode("gb18030")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=gbk")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/empty":
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/image-check":
            referer = self.headers.get("Referer", "")
            cookie = self.headers.get("Cookie", "")
            if referer == "https://cover.example/book/1" and "sid=scope-a" in cookie:
                body = b"\x89PNG\r\n\x1a\nMOCK-COVER"
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
            else:
                body = b"forbidden"
                self.send_response(403)
                self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/slow":
            time.sleep(3)
            self._echo()
            return
        if path == "/drop":
            try:
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", "100")
                self.end_headers()
                self.wfile.write(b"partial-body")
                self.wfile.flush()
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
            except OSError:
                pass
            return
        self._json({"error": "not found"}, status=404)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: mock-http-server.py <port-file>")
    server = http.server.ThreadingHTTPServer(("0.0.0.0", 0), Handler)
    with open(sys.argv[1], "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
        handle.flush()
        os.fsync(handle.fileno())
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
