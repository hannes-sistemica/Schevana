#!/usr/bin/env python3
"""Serves web/out on every interface with the headers a page needs to run
threads (cross-origin isolation):

    python3 serve.py [PORT] [--tls CERT KEY]

Port 0 takes a free one, which it prints.
A browser gives WebGPU and threads only to a secure context: localhost, or
HTTPS. From another machine, serve with --tls (a self-signed certificate
will do, once the browser has been told to accept it)."""

import http.server
import os
import ssl
import sys


class Isolated(http.server.SimpleHTTPRequestHandler):
    # The page's boot log, which it posts to log: kept in client-log.txt,
    # each line with the address it came from.
    def do_POST(self):
        if self.path.split("?")[0] != "/log":
            self.send_error(404)
            return
        n = int(self.headers.get("Content-Length", 0))
        text = self.rfile.read(min(n, 1 << 20)).decode("utf-8", "replace")
        who = self.client_address[0]
        with open("client-log.txt", "a", encoding="utf-8") as log:
            for line in text.splitlines():
                log.write(f"{who}  {line}\n")
        self.send_response(204)
        self.end_headers()

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cache-Control", "no-cache")
        super().end_headers()


args = sys.argv[1:]
tls = None
if "--tls" in args:
    at = args.index("--tls")
    tls = args[at + 1 : at + 3]
    del args[at : at + 3]
port = int(args[0]) if args else 8000

os.chdir(os.path.dirname(os.path.abspath(__file__)))
server = http.server.ThreadingHTTPServer(("0.0.0.0", port), Isolated)
if tls:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(*tls)
    server.socket = context.wrap_socket(server.socket, server_side=True)
print(f"serving on {'https' if tls else 'http'}://0.0.0.0:{server.server_address[1]}/",
      flush=True)
server.serve_forever()
