"""Serve the packaged site at a loopback address. Python 3.10+."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
from urllib.parse import unquote, urlsplit
from zipfile import ZipFile

from build import DIST, PACKAGE


class Preview(BaseHTTPRequestHandler):
    media = {
        ".webp": "image/webp",
        ".png": "image/png",
        ".woff2": "font/woff2",
        ".html": "text/html; charset=utf-8",
        ".js": "text/javascript; charset=utf-8",
        ".css": "text/css; charset=utf-8",
        ".svg": "image/svg+xml",
        ".txt": "text/plain; charset=utf-8",
        ".zip": "application/zip",
        ".gz": "application/gzip",
        ".deb": "application/vnd.debian.binary-package",
        ".dmg": "application/x-apple-diskimage",
    }

    def do_GET(self):
        self.send_page(True)

    def do_HEAD(self):
        self.send_page(False)

    def send_page(self, include_body):
        path = unquote(urlsplit(self.path).path).lstrip("/") or "index.html"
        if path == "favicon.ico":
            path = "assets/icons/app-256.png"
        try:
            entry = self.server.package.getinfo(path)
        except KeyError:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", self.media.get(Path(path).suffix, "application/octet-stream"))
        self.send_header("Content-Length", str(entry.file_size))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-cache")
        if path.startswith("downloads/"):
            self.send_header("Content-Disposition", f'attachment; filename="{Path(path).name}"')
        self.end_headers()
        if include_body:
            try:
                with self.server.package.open(entry) as stream:
                    shutil.copyfileobj(stream, self.wfile)
            except (ConnectionAbortedError, ConnectionResetError, BrokenPipeError):
                pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=4183)
    parser.add_argument("--package", type=Path, default=DIST / PACKAGE)
    args = parser.parse_args()
    with ZipFile(args.package) as package, ThreadingHTTPServer(("127.0.0.1", args.port), Preview) as server:
        server.package = package
        print(f"http://127.0.0.1:{server.server_port}/", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
