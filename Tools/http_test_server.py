#!/usr/bin/env python3
"""Local HTTP test server for Stage 5. Not part of the application."""
import hashlib
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

PAYLOAD = bytes(range(256)) * 16384  # 4 MiB
DROP_LOCK = threading.Lock()
DROP_STATE = {"count": 0}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def do_HEAD(self):
        self.route(head=True)

    def do_GET(self):
        self.route(head=False)

    def route(self, head: bool):
        path = urlparse(self.path).path
        if path == "/file":
            self.send_payload(head=head, accept_ranges=True)
        elif path == "/no-range":
            self.send_payload(head=head, accept_ranges=False, honor_range=False)
        elif path == "/head405":
            if head:
                self.simple(405, b"", "text/plain")
            else:
                self.send_payload(head=False, accept_ranges=True)
        elif path == "/html":
            body = b"<!doctype html><html><body><h1>Test page</h1></body></html>"
            self.simple(200, body, "text/html; charset=utf-8", head=head)
        elif path == "/browser":
            body = b"""<!doctype html>
<html><head><meta charset="utf-8"><title>Browser test</title></head>
<body>
<h1>Browser test</h1>
<p><a id="aria-link" href="/attachment">Download report</a></p>
<p><a id="session-link" href="/session-file">Download session file</a></p>
<p><a id="session-slow-link" href="/session-slow">Download slow session file</a></p>
<p><a id="session-very-slow-link" href="/session-very-slow">Download very slow session file</a></p>
<p><a id="popup-link" href="/attachment" target="_blank">Popup download</a></p>
</body></html>"""
            self.simple(
                200,
                body,
                "text/html; charset=utf-8",
                extra_headers={"Set-Cookie": "session=ok; Path=/; HttpOnly"},
                head=head,
            )
        elif path == "/session-file":
            if "session=ok" not in (self.headers.get("Cookie") or ""):
                self.simple(403, b"session required", "text/plain", head=head)
            else:
                self.send_payload(
                    head=head,
                    accept_ranges=True,
                    extra_headers={
                        "Content-Disposition": 'attachment; filename="session-only.bin"'
                    },
                )
        elif path == "/session-slow":
            if "session=ok" not in (self.headers.get("Cookie") or ""):
                self.simple(403, b"session required", "text/plain", head=head)
            else:
                self.slow(
                    head=head,
                    honor_range=True,
                    extra_headers={
                        "Content-Disposition": 'attachment; filename="session-slow.bin"'
                    },
                )
        elif path == "/session-very-slow":
            if "session=ok" not in (self.headers.get("Cookie") or ""):
                self.simple(403, b"session required", "text/plain", head=head)
            else:
                self.slow(
                    head=head,
                    honor_range=True,
                    delay=0.5,
                    extra_headers={
                        "Content-Disposition": 'attachment; filename="session-very-slow.bin"'
                    },
                )
        elif path == "/gui":
            self.send_payload(
                head=head,
                accept_ranges=True,
                extra_headers={
                    "Content-Disposition": 'attachment; filename="stage5-gui-download.bin"'
                },
            )
        elif path == "/attachment":
            body = b"attachment payload\n"
            self.simple(
                200,
                body,
                "application/octet-stream",
                extra_headers={"Content-Disposition": 'attachment; filename="report.txt"'},
                head=head,
            )
        elif path == "/utf8":
            body = b"pdf payload\n"
            self.simple(
                200,
                body,
                "application/pdf",
                extra_headers={
                    "Content-Disposition": "attachment; filename*=UTF-8''%D0%9F%D1%80%D0%B8%D0%BC%D0%B5%D1%80%20%D1%84%D0%B0%D0%B9%D0%BB.pdf"
                },
                head=head,
            )
        elif path == "/redirect":
            self.redirect("/file")
        elif path == "/redirect2":
            self.redirect("/redirect")
        elif path == "/private-redirect":
            self.redirect("http://10.0.0.1/secret")
        elif path == "/metadata-redirect":
            self.redirect("http://169.254.169.254/latest/meta-data/")
        elif path == "/expired":
            self.simple(410, b"gone", "text/plain", head=head)
        elif path == "/slow":
            self.slow(head=head, honor_range=False)
        elif path == "/gui-slow":
            self.slow(
                head=head,
                honor_range=False,
                extra_headers={
                    "Content-Disposition": 'attachment; filename="stage5-gui-slow.bin"'
                },
            )
        elif path == "/slow-range":
            self.slow(head=head, honor_range=True)
        elif path == "/drop-once":
            self.drop_once(head=head)
        else:
            self.simple(404, b"not found", "text/plain", head=head)

    def simple(self, status, body, content_type, extra_headers=None, head=False):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (extra_headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def redirect(self, location):
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def send_payload(self, head, accept_ranges, honor_range=True, extra_headers=None):
        total = len(PAYLOAD)
        range_header = self.headers.get("Range") if honor_range else None
        start = 0
        end = total - 1
        status = 200

        if range_header and range_header.startswith("bytes="):
            spec = range_header[6:].split(",", 1)[0].strip()
            try:
                left, right = spec.split("-", 1)
                if left:
                    start = int(left)
                if right:
                    end = min(int(right), total - 1)
            except ValueError:
                start, end = 0, total - 1
            if start >= total:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            status = 206

        body = PAYLOAD[start:end + 1]
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        if accept_ranges:
            self.send_header("Accept-Ranges", "bytes")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        for key, value in (extra_headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if not head:
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def slow(self, head, honor_range=False, extra_headers=None, delay=0.1):
        total = len(PAYLOAD)
        start = 0
        end = total - 1
        status = 200
        range_header = self.headers.get("Range") if honor_range else None
        if range_header and range_header.startswith("bytes="):
            spec = range_header[6:].split(",", 1)[0].strip()
            try:
                left, right = spec.split("-", 1)
                if left:
                    start = int(left)
                if right:
                    end = min(int(right), total - 1)
            except ValueError:
                start, end = 0, total - 1
            if start < total:
                status = 206

        body = PAYLOAD[start:end + 1]
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        if honor_range:
            self.send_header("Accept-Ranges", "bytes")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        for key, value in (extra_headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if head:
            return
        try:
            for offset in range(0, len(body), 65536):
                self.wfile.write(body[offset:offset + 65536])
                self.wfile.flush()
                time.sleep(delay)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def drop_once(self, head):
        with DROP_LOCK:
            DROP_STATE["count"] += 1
            should_drop = DROP_STATE["count"] == 1
        if head:
            self.send_payload(head=True, accept_ranges=True)
            return
        if not should_drop:
            self.send_payload(head=False, accept_ranges=True)
            return
        total = len(PAYLOAD)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(total))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        try:
            self.wfile.write(PAYLOAD[:65536])
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True
        try:
            self.connection.close()
        except OSError:
            pass


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    port = server.server_address[1]
    print(f"PORT={port}", flush=True)
    print(f"SHA256={hashlib.sha256(PAYLOAD).hexdigest()}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
