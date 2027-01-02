"""HolyArrs and Silo, as far as recast asks them, for nixos-test.nix."""
import json
import os
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MEDIA = "/media"


def files():
    for top in ("movies", "originals"):
        for d, _, names in os.walk(f"{MEDIA}/{top}"):
            for n in names:
                yield os.path.join(d, n)


def torrents():
    with urllib.request.urlopen("http://127.0.0.1:8085/api/v2/torrents/info") as r:
        return json.load(r)


def answer(path):
    if path == "/api/v1/downloads":
        return {"downloads": [{"ID": i + 1, "ExternalID": t["hash"]} for i, t in enumerate(torrents())]}
    if path == "/api/v1/imports":
        return {"imports": [{"DownloadID": i + 1, "State": "done"} for i, _ in enumerate(torrents())]}
    if path == "/api/v1/titles":
        return {"titles": [{"id": 1, "kind": "movie"}]}
    if path == "/api/v1/titles/1/copies":
        return {
            "files": [{"ID": 1, "VersionID": 1, "RelativePath": os.path.relpath(f, MEDIA)} for f in files()],
            "versions": [{"id": 1, "folder_path": MEDIA}],
        }
    if path == "/api/v2/profiles":
        return {"items": [{"id": "p", "is_primary": True}]}
    if path == "/api/v2/admin/catalog/items":
        return {
            "items": [{"content_id": f, "type": "movie", "versions": [{"file_path": f}]} for f in files()],
            "page": {},
        }
    if path in ("/api/v2/catalog/custom-tags", "/api/v2/admin/sessions"):
        return {"items": []}
    if path in ("/api/v1/titles/1/rescan", "/api/v2/scan"):
        return {}
    return None


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = answer(self.path.split("?")[0])
        self.send_response(404 if body is None else 200)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    do_POST = do_PUT = do_GET


ThreadingHTTPServer(("127.0.0.1", 9000), Handler).serve_forever()
