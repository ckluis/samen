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
  badwire       plug's Signed message with its payload field encoded as a varint, not bytes
  servererror   HTTP 500
  redirect      HTTP 302 to another host
and, when the server is started with an option, for the name `plug` itself (the one the self-test locks):
  --forge-plug          a well-formed plug record whose release 1.20.3 has lost its advisory indexes, with plug's ORIGINAL signature:
                        only the signature check can refuse it (with the check removed the audit of plug 1.20.3 passes)
  --redirect-plug PORT  HTTP 302 to http://127.0.0.1:PORT/packages/plug, a server on another port: a redirect followed anywhere
                        reaches a genuine, clean answer and passes

NOT MADE: a validly signed payload that names another REPOSITORY (an organization repo) cannot be produced without hex.pm's private
key. That branch (scripts/dep_audit.py `identity_problem`, which also holds the package-name half) is covered by a unit test in
the DEPAUDIT case of scripts/ci_test.sh, on decoded values without a signature.
"""
import gzip
import http.server
import os
import sys

FIX = sys.argv[1]
OPTS = sys.argv[2:]
FORGE = "--forge-plug" in OPTS
# the first N requests for plug answer HTTP 503
FLAKY_PLUG = iter(range(int(OPTS[OPTS.index("--flaky-plug") + 1]))) if "--flaky-plug" in OPTS else iter(())
REDIRECT_PLUG = OPTS[OPTS.index("--redirect-plug") + 1] if "--redirect-plug" in OPTS else None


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


def segments(b):
    """-> [(field number, wire type, raw bytes of the whole field incl. tag, value bytes or int)] of a protobuf message"""
    i, out = 0, []
    def rv(j):
        n = shift = 0
        while True:
            x = b[j]
            j += 1
            n |= (x & 0x7F) << shift
            shift += 7
            if x < 0x80:
                return n, j
    while i < len(b):
        start = i
        k, i = rv(i)
        f, w = k >> 3, k & 7
        if w == 0:
            v, i = rv(i)
        elif w == 2:
            n, i = rv(i)
            v, i = b[i:i + n], i + n
        else:
            raise SystemExit("replay: unsupported wire type %d" % w)
        out.append((f, w, b[start:i], v))
    return out


def forge_plug(raw):
    """plug's payload with the advisory indexes (field 6) of release 1.20.3 removed, the original signature kept."""
    parts = signed_fields(raw)
    rebuilt = b""
    for f, w, whole, v in segments(parts[0][1]):
        if f == 1:
            inner = segments(v)
            if any(f2 == 1 and v2 == b"1.20.3" for f2, w2, _, v2 in inner):
                body = b"".join(whole2 for f2, w2, whole2, _ in inner if f2 != 6)
                rebuilt += bytes([0x0A]) + varint(len(body)) + body
                continue
        rebuilt += whole
    return encode_signed([(0x0A, rebuilt), parts[1]])


def encode_signed(parts):
    return gzip.compress(b"".join(bytes([k]) + varint(len(v)) + v for k, v in parts))


def answer(name):
    if name == "plug" and FORGE:
        return 200, forge_plug(read("plug.registry"))
    if name == "badwire":
        parts = signed_fields(read("plug.registry"))
        return 200, gzip.compress(bytes([0x08]) + varint(7) + bytes([0x12]) + varint(len(parts[1][1])) + parts[1][1])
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
        if name == "plug" and REDIRECT_PLUG:
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:%s/packages/plug" % REDIRECT_PLUG)
            self.send_header("content-length", "0")
            self.end_headers()
            return
        if name == "plug" and next(FLAKY_PLUG, None) is not None:
            self.send_response(503)
            self.send_header("content-length", "0")
            self.end_headers()
            return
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
