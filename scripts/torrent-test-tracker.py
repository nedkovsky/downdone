#!/usr/bin/env python3
"""Минимальный HTTP BitTorrent-трекер для локальных интеграционных тестов.

Возвращает компактный список пиров 127.0.0.1. Никакой внешней сети.
"""
import http.server
import struct
import sys
import urllib.parse


def bstr(value):
    data = value.encode() if isinstance(value, str) else value
    return str(len(data)).encode() + b":" + data


def bint(value):
    return b"i" + str(value).encode() + b"e"


def main():
    if len(sys.argv) < 3:
        print("usage: torrent-test-tracker.py PORT PEER_PORT...", file=sys.stderr)
        sys.exit(2)
    port = int(sys.argv[1])
    peers = [int(value) for value in sys.argv[2:]]
    compact = b"".join(struct.pack(">IH", 0x7F000001, peer) for peer in peers)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/announce":
                self.send_error(404)
                return
            body = (
                b"d"
                + bstr("interval")
                + bint(2)
                + bstr("min interval")
                + bint(1)
                + bstr("peers")
                + bstr(compact)
                + b"e"
            )
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            return

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"tracker on 127.0.0.1:{port}, peers={peers}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
