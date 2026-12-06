"""Local OTA fixture. Optional TLS uses an ephemeral, explicitly trusted test CA."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import socket
import ssl
import sys
import time

directory, port_file, *tls = sys.argv[1:]
root = Path(directory)


class Handler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        target = self.path.split("?", 1)[0]
        if target == "/redirect" or target == "/deny":
            self.send_response(302)
            self.send_header("Location", "/update.zip" if target == "/redirect" else "/prohibited")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if target == "/retry" or target == "/unavailable":
            if target == "/retry" and (root / "retry-seen").exists():
                self.path = "/update.zip"
                return super().do_GET()
            (root / "retry-seen").touch()
            self.send_error(503)
            return
        if target == "/slow":
            (root / "slow-seen").touch()
            time.sleep(10)
            return
        if target == "/interrupted" or target == "/truncated":
            self.send_response(200)
            self.send_header("Content-Length", str((root / "update.zip").stat().st_size))
            self.end_headers()
            self.wfile.write(b"short")
            self.wfile.flush()
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        if target in ("/chunked", "/oversized", "/stall", "/wrong-hash"):
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                with (root / "update.zip").open("rb") as stream:
                    while block := stream.read(65_536):
                        if target == "/wrong-hash":
                            block = bytes([42]) * len(block)
                        self.wfile.write(f"{len(block):x}\r\n".encode() + block + b"\r\n")
                if target == "/oversized":
                    self.wfile.write(b"1\r\nx\r\n")
                if target == "/stall":
                    time.sleep(10)
                self.wfile.write(b"0\r\n\r\n")
            except OSError:
                self.close_connection = True
            return
        return super().do_GET()


handler = partial(Handler, directory=directory)
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    if tls:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(*tls)
        server.socket = context.wrap_socket(server.socket, server_side=True)
    Path(port_file).write_text(str(server.server_port))
    server.serve_forever()
