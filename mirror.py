"""One-way Maven mirror. Only fixed HTTPS public origins and checksummed files."""
from hashlib import sha256, sha1
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import sys
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler, build_opener

ORIGINS = {
    "google": "https://dl.google.com/dl/android/maven2/",
    "central": "https://repo.maven.apache.org/maven2/",
}
MAX_SIZE = 160 * 1024 * 1024
LOG = Path(sys.argv[2])

class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

opener = build_opener(ProxyHandler({}), NoRedirect)

def fetch(url, limit, *, with_headers=False):
    with opener.open(url, timeout=20) as response:
        data = response.read(limit + 1)
        if len(data) > limit:
            raise ValueError("Oversized Maven response")
        return (data, response.headers) if with_headers else data

class MavenMirror(BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.deliver(False)

    def do_GET(self):
        self.deliver(True)

    def deliver(self, send_body):
        prefix, _, relative = self.path.lstrip("/").partition("/")
        if prefix not in ORIGINS or not re.fullmatch(r"[A-Za-z0-9_.+/-]+", relative):
            self.send_error(404)
            return
        if any(part in ("", ".", "..") for part in relative.split("/")):
            self.send_error(404)
            return
        url = ORIGINS[prefix] + relative
        try:
            body, headers = fetch(url, MAX_SIZE, with_headers=True)
            if not relative.endswith((".sha1", ".sha256", ".sha512", ".md5")):
                for suffix, algorithm, length in ((".sha256", sha256, 64), (".sha1", sha1, 40)):
                    published = headers.get("X-Checksum-" + suffix[1:])
                    if published is None:
                        try:
                            raw = fetch(url + suffix, 4096).decode("ascii").split()
                            published = raw[0] if raw else ""
                        except HTTPError as error:
                            if error.code == 404:
                                continue
                            raise
                    if not re.fullmatch(f"[0-9a-fA-F]{{{length}}}", published):
                        raise ValueError("Invalid published checksum")
                    if algorithm(body).hexdigest() != published.lower():
                        raise ValueError("Published checksum mismatch")
                    with LOG.open("a") as report:
                        report.write(f"{sha256(body).hexdigest()}\t{suffix[1:]}\t{url}\n")
                    break
                else:
                    raise ValueError("No checksum at Maven origin")
        except HTTPError as error:
            self.send_error(404 if error.code == 404 else 502)
            return
        except (OSError, ValueError, URLError) as error:
            self.log_error("%s", str(error))
            self.send_error(502)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if send_body:
            self.wfile.write(body)

ThreadingHTTPServer((sys.argv[1], 18765), MavenMirror).serve_forever()
