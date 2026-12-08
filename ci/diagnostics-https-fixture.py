"""Local TLS peer for the real macOS curl subprocess integration tests.

Each path stands in for one kind of endpoint the Throughput page can meet. None of them
is a real service, and nothing here reaches the network beyond loopback.
"""
import http.server
from pathlib import Path
import re
import ssl
import sys
import time

root = Path(sys.argv[1])

# 1,046 bytes, like the small JSON API in issue #21: answers 200 and ignores Range.
SMALL_JSON = (b'{"status":"success","data":"' + b"x" * 1_016 + b'"}')[:1_046]
assert len(SMALL_JSON) == 1_046
# 301,208 bytes, like the JPEG positive control in issue #21: honours Range with 206.
MEDIA = bytes(301_208)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        sys.stderr.write("%s\n" % (format % args))

    def body(self, code, payload, content_type="application/octet-stream", headers=()):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        (root / "request").write_text(self.path)
        status = re.fullmatch(r"/status/(\d{3})", self.path)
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
        elif self.path == "/json-small":
            # No Content-Length and no Accept-Ranges, as a dynamic API answers.
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(SMALL_JSON)
            self.close_connection = True
        elif self.path == "/media":
            match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if match is None:
                self.body(200, MEDIA, "image/jpeg", [("Accept-Ranges", "bytes")])
                return
            start, end = int(match[1]), min(int(match[2]), len(MEDIA) - 1)
            if start >= len(MEDIA):
                self.body(416, b"", headers=[("Content-Range", f"bytes */{len(MEDIA)}")])
                return
            self.body(206, MEDIA[start:end + 1], "image/jpeg",
                      [("Accept-Ranges", "bytes"), ("Content-Range", f"bytes {start}-{end}/{len(MEDIA)}")])
        elif self.path == "/large":
            # Ignores Range and declares more than a 1 MiB limit allows.
            self.body(200, bytes(2 * 1_048_576))
        elif self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/normal")
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path == "/truncated":
            # Promises more than it sends, then closes: curl reports a partial file.
            self.send_response(200)
            self.send_header("Content-Length", "4096")
            self.end_headers()
            self.wfile.write(bytes(100))
            self.wfile.flush()
            self.close_connection = True
        elif status:
            self.body(int(status[1]), b'{"message":"fixture"}', "application/json")
        else:
            self.body(200, bytes(1024))

    def do_PUT(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        (root / "request").write_text(self.path)
        if self.path == "/upload":
            self.body(201, b"")
            return
        status = re.fullmatch(r"/status/(\d{3})", self.path)
        if status:
            self.body(int(status[1]), b"")
            return
        time.sleep(30)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "cert.pem", root / "key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
(root / "port").write_text(str(server.server_port))
server.serve_forever()
