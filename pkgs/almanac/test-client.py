#!/usr/bin/env python3
"""Tiny MCP streamable-HTTP client for tests: test-client.py <url> <tool|list> <json args> [token]."""
import json, sys, urllib.request

url, tool, args = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
token = sys.argv[4] if len(sys.argv) > 4 else None
sid = None
proto = None

def post(msg):
    global sid, proto
    h = {"content-type": "application/json", "accept": "application/json, text/event-stream"}
    if token: h["authorization"] = "Bearer " + token
    if sid: h["mcp-session-id"] = sid
    if proto: h["mcp-protocol-version"] = proto
    req = urllib.request.Request(url, data=json.dumps(msg).encode(), headers=h)
    with urllib.request.urlopen(req, timeout=900) as r:
        sid = r.headers.get("mcp-session-id") or sid
        body = r.read().decode()
        if r.headers.get("content-type", "").startswith("text/event-stream"):
            out = []
            for block in body.split("\n\n"):
                data = "\n".join(l[5:].lstrip() for l in block.splitlines() if l.startswith("data:"))
                if data.strip(): out.append(json.loads(data))
            return out[-1] if out else None
        return json.loads(body) if body.strip() else None

init = post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "0"}}})
proto = init["result"]["protocolVersion"]
post({"jsonrpc": "2.0", "method": "notifications/initialized"})
if tool == "list":
    r = post({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    print("\n".join(t["name"] for t in r["result"]["tools"]))
else:
    r = post({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": args}})
    res = r.get("result", r)
    print(json.dumps(res.get("structuredContent", res), indent=1))
