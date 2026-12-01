#!/usr/bin/env python3
"""scripts/dep_audit_replay.py <fixtures dir> - serve GET /packages/<name> like repo.hex.pm (self-test only).

Prints the port it listens on (127.0.0.1, ephemeral) as its first line, then serves until killed.

CAPTURED from the real registry on 2026-12-01 (`curl https://repo.hex.pm/packages/<name>`, bytes unchanged; the signature in
each verifies against scripts/dep_audit_hexpm_public_key.pem):
  <name>.registry   plug, ash_sql, telemetry, db_connection: the gzip body served for a package
  nosuchpkg.body    the real answer for a package that does not exist: HTTP 404, body `Not Found`

DERIVED here by ONE edit of a captured response, because the real registry was never made to answer this way; each proves a check
of scripts/dep_audit.py refutable:
  tampered      plug's payload with one byte changed (signature must fail)
  nosig         plug's Signed message without its signature field
  garbage       HTTP 200 with an HTML body (a captive portal), not gzip
  truncated     plug's gzip body cut in half
  swapped       telemetry's genuine, validly signed body served for a request about another package name
  servererror   HTTP 500
  redirect      HTTP 302 to another host

NOT MADE: a validly signed payload that names another REPOSITORY (an organization repo) cannot be produced without hex.pm's private
key. That branch (scripts/dep_audit.py `identity_problem`, which also holds the package-name half) is covered by a unit test in
the DEPAUDIT case of scripts/ci_test.sh, on decoded values without a signature.
"""
import gzip
import http.server
import os
import sys

FIX = sys.argv[1]


def read(name):
    return open(os.path.join(FIX, name), "rb").read()


def varint(n):
    out = b""
    while True:
        b = n & 0x7F
        n >>= 7
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def signed_fields(raw):
    d = gzip.decompress(raw)
    i, out = 0, []
    while i < len(d):
        k = d[i]
        assert k in (0x0A, 0x12), "unexpected Signed layout"
        i += 1
        n = shift = 0
        while True:
            x = d[i]
            i += 1
            n |= (x & 0x7F) << shift
            shift += 7
            if x < 0x80:
                break
        out.append((k, d[i:i + n]))
        i += n
    return out


def encode_signed(parts):
    return gzip.compress(b"".join(bytes([k]) + varint(len(v)) + v for k, v in parts))


def answer(name):
    if name in ("plug", "ash_sql", "telemetry", "db_connection"):
        return 200, read(name + ".registry")
    if name == "nosuchpkg":
        return 404, read("nosuchpkg.body")
    if name == "tampered":
        parts = signed_fields(read("plug.registry"))
        payload = bytearray(parts[0][1])
        payload[len(payload) // 2] ^= 1
        return 200, encode_signed([(0x0A, bytes(payload)), parts[1]])
    if name == "nosig":
        return 200, encode_signed([signed_fields(read("plug.registry"))[0]])
    if name == "garbage":
        return 200, b"<html><body>captive portal</body></html>"
    if name == "truncated":
        raw = read("plug.registry")
        return 200, raw[: len(raw) // 2]
    if name == "swapped":
        return 200, read("telemetry.registry")
    if name == "servererror":
        return 500, b"Internal Server Error"
    return 404, read("nosuchpkg.body")


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.rsplit("/", 1)[-1].split("?")[0]
        if name == "redirect":
            self.send_response(302)
            self.send_header("Location", "http://example.invalid/packages/plug")
            self.send_header("content-length", "0")
            self.end_headers()
            return
        status, body = answer(name)
        self.send_response(status)
        self.send_header("content-type", "binary/octet-stream")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
