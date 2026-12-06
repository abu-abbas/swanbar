"""Local TLS peer for the real macOS curl subprocess integration tests."""
import http.server
from pathlib import Path
import ssl
import sys
import time

root = Path(sys.argv[1])


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        (root / "request").write_text(self.path)
        if self.path == "/chunked":
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                for _ in range(64):
                    self.wfile.write(b"10000\r\n" + bytes(65_536) + b"\r\n")
                    self.wfile.flush()
                    time.sleep(0.01)
                self.wfile.write(b"0\r\n\r\n")
            except (OSError, ssl.SSLError):
                return
        elif self.path == "/slow":
            time.sleep(30)
        else:
            self.send_response(200)
            self.send_header("Content-Length", "1024")
            self.end_headers()
            self.wfile.write(bytes(1024))

    def do_PUT(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        (root / "request").write_text(self.path)
        time.sleep(30)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "cert.pem", root / "key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
(root / "port").write_text(str(server.server_port))
server.serve_forever()
