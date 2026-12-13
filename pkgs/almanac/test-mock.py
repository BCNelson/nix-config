"""Stand-ins for almanac's neighbours, for tests (stdlib only).

  /api/embed                 Ollama: deterministic 768-dimension vectors
  /v1/chat/completions       an OpenAI-compatible model scripting one
                             librarian turn: run_code, then an answer
  /api/documents/...         paperless-ngx (token "pl-token"): search,
  /api/tasks/                metadata with OCR content, download, thumbnail,
                             upload with an asynchronous consume task

Usage: python3 test-mock.py [port]   (default 9999)
"""
import hashlib
import json
import sys
import http.server
import urllib.parse

DOCS = {
    7: {"id": 7, "title": "Fridge owner's manual", "original_file_name": "RF28-manual.pdf", "mime_type": "application/pdf",
        "created": "2021-03-04T00:00:00Z", "modified": "2026-01-01T00:00:00Z",
        "content": "Samsung RF28 owner's manual.\n\nIce maker\n\nTo reset the ice maker, hold the TEST button for 3 seconds until it chimes.\n\nWater filter\n\nReplace the filter every 6 months."},
}
TASKS = {}


def vec(text):
    h = hashlib.sha256(text.encode()).digest()
    return [((h[i % 32] / 255.0) - 0.5) for i in range(768)]


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def paperless_auth(self):
        if self.headers.get("authorization") != "Token pl-token":
            self.send(401, {"detail": "Invalid token."})
            return False
        return True

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        parts = [p for p in u.path.split("/") if p]
        if parts[:2] == ["api", "documents"] or parts[:2] == ["api", "tasks"]:
            if not self.paperless_auth():
                return
        if parts == ["api", "documents"]:
            term = q.get("query", [""])[0].lower()
            hits = []
            for d in DOCS.values():
                if any(w in d["content"].lower() or w in d["title"].lower() for w in term.split()):
                    h = {k: v for k, v in d.items() if k != "content"}
                    h["__search_hit__"] = {"highlights": d["content"][:80].replace("ice", "<span class=\"match\">ice</span>")}
                    hits.append(h)
            return self.send(200, {"count": len(hits), "results": hits})
        if len(parts) >= 3 and parts[:2] == ["api", "documents"] and parts[2].isdigit():
            d = DOCS.get(int(parts[2]))
            if not d:
                return self.send(404, {"detail": "Not found."})
            if len(parts) == 3:
                return self.send(200, d)
            if parts[3] == "download":
                self.send_response(200)
                body = b"%PDF-1.4 fake " + d["title"].encode()
                self.send_header("content-type", "application/pdf")
                self.send_header("content-disposition", f'attachment; filename="{d["original_file_name"]}"')
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                return self.wfile.write(body)
            if parts[3] == "thumb":
                return self.send(200, b"RIFF\x00\x00\x00\x00WEBP", "image/webp")
        if parts == ["api", "tasks"]:
            t = TASKS.get(q.get("task_id", [""])[0])
            return self.send(200, [t] if t else [])
        self.send(404, {"detail": "Not found."})

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        raw = self.rfile.read(int(self.headers.get("content-length", 0)))
        if u.path == "/api/embed":
            body = json.loads(raw)
            return self.send(200, {"embeddings": [vec(t) for t in body["input"]]})
        if u.path == "/v1/chat/completions":
            body = json.loads(raw)
            with open("/tmp/llm.log", "a") as f:
                f.write(json.dumps({"auth": self.headers.get("authorization"), "model": body.get("model")}) + "\n")
            tool_msgs = [m for m in body["messages"] if m["role"] == "tool"]
            if not tool_msgs:
                code = 'const [f] = await kb.resolve("fridge");\nreturn kb.get(f.id);'
                msg = {"role": "assistant", "content": "", "tool_calls": [{"id": "c1", "type": "function",
                       "function": {"name": "run_code", "arguments": json.dumps({"code": code})}}]}
            else:
                got = json.loads(tool_msgs[-1]["content"])
                msg = {"role": "assistant", "content": "The fridge is a " + got["value"]["props"]["make"] + "."}
            return self.send(200, {"choices": [{"index": 0, "finish_reason": "stop", "message": msg}]})
        if u.path == "/api/documents/post_document/":
            if not self.paperless_auth():
                return
            new_id = max(DOCS) + 1
            DOCS[new_id] = {"id": new_id, "title": "Uploaded scan", "original_file_name": "scan.jpg", "mime_type": "image/jpeg",
                            "created": "2026-12-13T00:00:00Z", "modified": "2026-12-13T00:00:00Z",
                            "content": "Home insurance policy. Deductible 1000 dollars. Renews every March."}
            TASKS["task-%d" % new_id] = {"status": "SUCCESS", "related_document": str(new_id)}
            return self.send(200, "task-%d" % new_id)
        self.send(404, {"detail": "Not found."})


port = int(sys.argv[1]) if len(sys.argv) > 1 else 9999
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
