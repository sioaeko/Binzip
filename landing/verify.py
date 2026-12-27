"""End-to-end test for the local ZIP preview and its release payloads."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import re
from threading import Thread
from zipfile import ZipFile

from build import DIST, PACKAGE, SITE, RELEASES, page_html
from preview import Preview


class QuietPreview(Preview):
    def log_message(self, *args):
        pass


def check_package(filename):
    checks = dict(line.split("  ")[::-1] for line in RELEASES.read_text("ascii").splitlines())
    with ZipFile(filename) as bundle, ThreadingHTTPServer(("127.0.0.1", 0), QuietPreview) as server:
        server.package = bundle
        thread = Thread(target=server.serve_forever)
        thread.start()

        def verify(path):
            client = HTTPConnection(*server.server_address, timeout=10)
            url = "/" if path == "index.html" else "/" + path
            client.request("GET", url)
            response = client.getresponse()
            assert response.status == 200, (path, response.status)
            assert int(response.getheader("Content-Length")) == bundle.getinfo(path).file_size
            content_type = response.getheader("Content-Type")
            if path.endswith(".webp"):
                assert content_type == "image/webp"
            if path.endswith(".woff2"):
                assert content_type == "font/woff2"
            result = sha256()
            for block in iter(lambda: response.read(256 * 1024), b""):
                result.update(block)
            if path.startswith("downloads/"):
                assert response.getheader("Content-Disposition").startswith("attachment;")
            if Path(path).name in checks:
                assert result.hexdigest() == checks[Path(path).name], path
            elif path != "index.html":
                assert result.hexdigest() == sha256((SITE / path).read_bytes()).hexdigest()
            client.close()
            return path

        try:
            names = bundle.namelist()
            with ThreadPoolExecutor(max_workers=4) as executor:
                done = list(executor.map(verify, names))
            assert len(done) == len(set(names))
            assert {path[10:] for path in names if path.startswith("downloads/")} == (
                set(checks) | {"SHA256SUMS.txt"}
            )
            client = HTTPConnection(*server.server_address, timeout=5)
            for method, name, status in (
                ("HEAD", "/index.html", 200),
                ("HEAD", "/missing", 404),
                ("HEAD", "/build.py", 404),
                ("HEAD", "/assets/binzip-sample.zip", 200),
            ):
                client.request(method, name)
                response = client.getresponse()
                assert response.status == status and response.read() == b""
            client.close()
            print(f"HTTP preview passed for {len(done)} files and {len(checks)} release checksums")
        finally:
            server.shutdown()
            thread.join()
    with ZipFile(SITE / "downloads/Binzip-engine-r4-20261227-verification.zip") as results:
        json_path = "engine-r4-20261227/benchmarks-zip-r3-r4.json"
        data = json.loads(results.read(json_path).decode("utf-8-sig"))
    source = (SITE / "main.js").read_text("utf-8")
    for platform, payload in data.items():
        report = payload["results"]["zip-tree:file"]
        assert report["files"] == 719 and report["input_bytes"] == 203305543
        assert report["before"]["archive_bytes"] == report["after"]["archive_bytes"] == 94640176
        pattern = rf'{platform}:\s*\["[^"]+", ([\d.]+), ([\d.]+)\]'
        pair = re.search(pattern, source)
        assert pair, platform
        for phase, number in zip(("before", "after"), pair.groups()):
            assert abs(float(number) - report[phase]["seconds"]) < 0.000001
    sample = page_html("https://example.invalid/product")
    assert 'href="https://example.invalid/product/"' in sample
    assert 'content="https://example.invalid/product/assets/share.png"' in sample
    assert "https://example.invalid" not in page_html(None)
    print("Verified platform measurements and URL metadata")


if __name__ == "__main__":
    check_package(DIST / PACKAGE)
