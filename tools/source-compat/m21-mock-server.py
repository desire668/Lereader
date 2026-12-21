#!/usr/bin/env python3

import json
import sys
import time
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
        try:
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _handle(self):
        parsed = urlsplit(self.path)
        query = parse_qs(parsed.query, keep_blank_values=True)
        length = int(self.headers.get("Content-Length", "0") or 0)
        raw_body = self.rfile.read(length) if length else b""
        body = raw_body.decode("utf-8", errors="replace")

        if parsed.path == "/source-fixture/cover.jpg":
            self._send(200, b"\xff\xd8\xff\xe0" + b"fixture-cover" * 8,
                       "image/jpeg")
            return

        if parsed.path in ("/source-fixture/search", "/source-fixture/list"):
            page = (query.get("page") or ["1"])[0]
            book_id = "1" if page == "1" else "2"
            self._send(
                200,
                (
                    '<html><body><div class="result-list">'
                    '<article class="book">'
                    f'<a class="cover" href="/source-fixture/book/{book_id}">'
                    '<img src="/source-fixture/cover.jpg" alt="离线测试书"></a>'
                    f'<h2><a href="/source-fixture/book/{book_id}">离线测试书</a></h2>'
                    '<span class="author">测试作者</span>'
                    '<p class="intro">用于单书源快速验证的离线样本。</p>'
                    "</article></div></body></html>"
                ),
                "text/html; charset=utf-8",
            )
            return

        if parsed.path.startswith("/source-fixture/book/"):
            self._send(
                200,
                (
                    '<html><body>'
                    '<h1 class="book-name">离线测试书</h1>'
                    '<span class="author">测试作者</span>'
                    '<div class="intro">用于单书源快速验证的离线样本。</div>'
                    '<img class="cover" src="/source-fixture/cover.jpg">'
                    "</body></html>"
                ),
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/source-fixture/toc":
            page = (query.get("page") or ["1"])[0]
            if page == "1":
                items = (
                    '<li><a href="/source-fixture/content/1">第1章 起点</a></li>'
                    '<li><a href="/source-fixture/content/2">第2章 继续</a></li>'
                )
                next_link = '<a class="next" href="/source-fixture/toc?page=2">下一页</a>'
            else:
                items = '<li><a href="/source-fixture/content/3">第3章 终点</a></li>'
                next_link = ""
            self._send(
                200,
                f'<html><body><ul class="chapter-list">{items}</ul>{next_link}</body></html>',
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/source-fixture/content/1":
            page = (query.get("page") or ["1"])[0]
            if page == "1":
                content = "第一页正文。" * 40
                next_link = '<a class="next" href="/source-fixture/content/1?page=2">下一页</a>'
            else:
                content = "第二页正文。" * 40
                next_link = ""
            self._send(
                200,
                f'<html><body><div id="content">{content}</div>{next_link}</body></html>',
                "text/html; charset=utf-8",
            )
            return

        if parsed.path.startswith("/source-fixture/content/"):
            self._send(
                200,
                f'<html><body><div id="content">{"章节正文。" * 40}</div></body></html>',
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/source-fixture/comic-toc":
            page = (query.get("page") or ["1"])[0]
            if page == "1":
                items = (
                    '<li><a href="/source-fixture/comic/1">第1话 起点</a></li>'
                    '<li><a href="/source-fixture/comic/2">第2话 继续</a></li>'
                )
                next_link = '<a class="next" href="/source-fixture/comic-toc?page=2">下一页</a>'
            else:
                items = '<li><a href="/source-fixture/comic/3">第3话 终点</a></li>'
                next_link = ""
            self._send(
                200,
                f'<html><body><ul class="chapter-list">{items}</ul>{next_link}</body></html>',
                "text/html; charset=utf-8",
            )
            return

        if parsed.path.startswith("/source-fixture/comic/"):
            chapter = parsed.path.rsplit("/", 1)[-1]
            self._send(
                200,
                (
                    '<html><body><div id="pics">'
                    f'<img src="/source-fixture/cover.jpg?chapter={chapter}&amp;index=1">'
                    f'<img data-src="/source-fixture/cover.jpg?chapter={chapter}&amp;index=2">'
                    "</div></body></html>"
                ),
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/source-fixture/comic":
            self._send(
                200,
                (
                    '<html><body><div id="pics">'
                    '<img src="/source-fixture/cover.jpg">'
                    '<img src="/source-fixture/cover.jpg?page=2">'
                    "</div></body></html>"
                ),
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/gbk":
            payload = "中文编码测试|fixture".encode("gbk")
            self._send(200, payload, "text/plain; charset=gbk")
            return

        if parsed.path == "/echo-delay":
            delay_ms = max(0, min(3000, int((query.get("ms") or ["0"])[0])))
            time.sleep(delay_ms / 1000)

        if parsed.path == "/paged":
            page = ((parse_qs(body).get("page") or query.get("page") or ["1"])[0])
            labels = {"1": "第一页", "2": "第二页", "3": "第三页"}
            label = labels.get(page, f"第{page}页")
            self._send(
                200,
                f'<html><body><div id="content">{label}</div></body></html>',
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/comic":
            page = ((parse_qs(body).get("page") or query.get("page") or ["1"])[0])
            self._send(
                200,
                (
                    '<html><body><div id="pics">'
                    f'<img src="/image/{page}-1.jpg">'
                    f'<img src="/image/{page}-2.jpg">'
                    "</div></body></html>"
                ),
                "text/html; charset=utf-8",
            )
            return

        if parsed.path == "/script":
            marker = (self.headers.get("X-Script-Name") or "unknown").lower()
            self._send(
                200,
                f'function fixtureMarker() {{ return "{marker}"; }}',
                "application/javascript; charset=utf-8",
            )
            return

        response = {
            "method": self.command,
            "path": parsed.path,
            "rawQuery": parsed.query,
            "query": query,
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
