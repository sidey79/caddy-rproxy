#!/usr/bin/env python3
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def _handle(self):
        # Echo the headers Paperless would see, so tests can assert on them.
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("X-Upstream", "paperless-mock")
        self.send_header("X-Seen-Authorization", self.headers.get("Authorization", "-"))
        self.send_header("X-Seen-Proxy-Auth", self.headers.get("X-Proxy-Auth", "-"))
        self.send_header("X-Seen-Remote-User", self.headers.get("Remote-User", "-"))
        self.end_headers()
        self.wfile.write(b"paperless")

    def log_message(self, fmt, *args):
        return


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
