"""Serve a signed fixture to the production OTA downloader on loopback only."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

directory, port_file = sys.argv[1:]
handler = partial(SimpleHTTPRequestHandler, directory=directory)
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    Path(port_file).write_text(str(server.server_port))
    server.serve_forever()
