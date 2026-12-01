#!/usr/bin/env python3
"""scripts/dep_audit_replay.py <fixtures dir> - serve GET /packages/<name> from captured hex.pm responses (self-test only).

Prints the port it listens on (127.0.0.1, ephemeral) as its first line, then serves until killed.
  <name>.json   a 200 JSON body (captured 2026-12-01 from https://hex.pm/api/packages/<name>, reduced to the keys
                scripts/dep_audit.py reads; each file says so in `_captured`)
  <name>.http   first line = the status, the rest = the body, both captured from the real service
                (ratelimited: HTTP 429 after 110 requests in a minute, the client IP replaced by 203.0.113.7;
                 nosuchpkg: HTTP 404 for a package that does not exist)
Three answers the real service was never made to give are DERIVED from a captured one by one edit, so the check that
refuses them is proven refutable: `garbage` (200 with an HTML body), `otherpkg` (plug's body under another name) and
`norelease` (plug's body without the releases the self-test locks).
"""
import http.server
import json
import os
import sys

FIX = sys.argv[1]


def load(name):
    p = os.path.join(FIX, name + ".json")
    if os.path.isfile(p):
        return 200, open(p, "rb").read()
    p = os.path.join(FIX, name + ".http")
    if os.path.isfile(p):
        raw = open(p, "rb").read()
        head, _, body = raw.partition(b"\n")
        return int(head), body
    return None


def derived(name):
    if name == "garbage":
        return 200, b"<html><body>captive portal</body></html>"
    plug = json.load(open(os.path.join(FIX, "plug.json")))
    if name == "otherpkg":
        return 200, json.dumps(plug).encode()          # claims to be plug
    if name == "norelease":
        plug["name"] = "norelease"
        plug["releases"] = [{"version": "0.0.1"}]
        return 200, json.dumps(plug).encode()
    return None


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.rsplit("/", 1)[-1].split("?")[0]
        r = load(name) or derived(name) or (404, b'{"message":"Page not found","status":404}')
        self.send_response(r[0])
        self.send_header("content-type", "application/json; charset=utf-8")
        self.send_header("content-length", str(len(r[1])))
        self.end_headers()
        self.wfile.write(r[1])

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
