#!/usr/bin/env python3

import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        return

    def _send(self, status, body, content_type):
        encoded = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(encoded)

    def _handle(self):
        parsed = urlsplit(self.path)
        length = int(self.headers.get("Content-Length", "0") or 0)
        raw_body = self.rfile.read(length) if length else b""
        body = raw_body.decode("utf-8", errors="replace")

        if parsed.path == "/gbk":
            payload = "中文编码测试|fixture".encode("gbk")
            self._send(200, payload, "text/plain; charset=gbk")
            return

        response = {
            "method": self.command,
            "path": parsed.path,
            "rawQuery": parsed.query,
            "query": parse_qs(parsed.query, keep_blank_values=True),
            "body": body,
            "headers": {key.lower(): value for key, value in self.headers.items()},
        }
        self._send(
            200,
            json.dumps(response, ensure_ascii=False, separators=(",", ":")),
            "application/json; charset=utf-8",
        )

    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: m21-mock-server.py <port-file>")
    server = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
    with open(sys.argv[1], "w", encoding="utf-8") as handle:
        handle.write(str(server.server_port))
    server.serve_forever()


if __name__ == "__main__":
    main()
