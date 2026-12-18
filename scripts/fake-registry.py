#!/usr/bin/env python3
"""A small image registry for tests: serves one runnable image under every repository it is given.

  fake-registry.py --port P --repo library/box [--repo ...] [--cert C --key K]
                   [--auth basic|token --login USER:PASSWORD] [--busybox FILE] [--log FILE]

The image is a static busybox whose entrypoint sleeps, so it also works as the pause image. Any
tag works. --auth basic asks for the login on every request, like a plain private registry;
--auth token sends clients to /token for a bearer token first, like Harbor or Docker Hub.
--log gets a line per request: METHOD PATH STATUS.
"""
import argparse, base64, hashlib, http.server, io, json, re, ssl, tarfile, urllib.parse

p = argparse.ArgumentParser()
p.add_argument("--port", type=int, required=True)
p.add_argument("--repo", action="append", default=[])
p.add_argument("--cert")
p.add_argument("--key")
p.add_argument("--auth", choices=["basic", "token"])
p.add_argument("--login", default="")
p.add_argument("--busybox", default="build/rootfs/usr/bin/busybox")
p.add_argument("--log")
A = p.parse_args()

MANIFEST_TYPE = "application/vnd.oci.image.manifest.v1+json"
TOKEN = hashlib.sha256(("token:" + A.login).encode()).hexdigest()
digest = lambda b: "sha256:" + hashlib.sha256(b).hexdigest()


def layer():
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w") as t:
        for d in ("bin", "tmp", "etc", "proc", "dev", "sys"):
            i = tarfile.TarInfo(d)
            i.type, i.mode = tarfile.DIRTYPE, 0o755
            t.addfile(i)
        data = open(A.busybox, "rb").read()
        i = tarfile.TarInfo("bin/busybox")
        i.mode, i.size = 0o755, len(data)
        t.addfile(i, io.BytesIO(data))
    return out.getvalue()


LAYER = layer()
CONFIG = json.dumps({
    "architecture": "amd64", "os": "linux",
    "config": {"Entrypoint": ["/bin/busybox", "sleep", "1000000"], "Env": ["PATH=/bin"]},
    "rootfs": {"type": "layers", "diff_ids": [digest(LAYER)]},
}).encode()
MANIFEST = json.dumps({
    "schemaVersion": 2, "mediaType": MANIFEST_TYPE,
    "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": digest(CONFIG), "size": len(CONFIG)},
    "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": digest(LAYER), "size": len(LAYER)}],
}).encode()
BLOBS = {digest(CONFIG): CONFIG, digest(LAYER): LAYER}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body=b"", ctype="application/json", **headers):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        if A.log:
            with open(A.log, "a") as f:
                f.write(f"{self.command} {self.path} {code}\n")

    def error(self, code, name, **headers):
        self.reply(code, json.dumps({"errors": [{"code": name, "message": name.lower()}]}).encode(), **headers)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        auth = self.headers.get("Authorization", "")
        basic = auth == "Basic " + base64.b64encode(A.login.encode()).decode()
        if url.path == "/token" and A.auth == "token":
            q = urllib.parse.parse_qs(url.query)
            if not basic or q.get("service") != ["fake"]:
                return self.error(401, "UNAUTHORIZED")
            return self.reply(200, json.dumps({"token": TOKEN}).encode())
        if A.auth == "basic" and not basic:
            return self.error(401, "UNAUTHORIZED", WWW_Authenticate='Basic realm="fake"')
        m = re.fullmatch(r"/v2/(.+)/(manifests|blobs)/([^/]+)", url.path)
        if A.auth == "token" and auth != "Bearer " + TOKEN:
            scheme = "https" if A.cert else "http"
            scope = f',scope="repository:{m[1]}:pull"' if m else ""
            return self.error(401, "UNAUTHORIZED", WWW_Authenticate=
                              f'Bearer realm="{scheme}://{self.headers["Host"]}/token",service="fake"{scope}')
        if url.path == "/v2/":
            return self.reply(200, b"{}")
        if not m or m[1] not in A.repo:
            return self.error(404, "NAME_UNKNOWN")
        if m[2] == "manifests" and (":" not in m[3] or m[3] == digest(MANIFEST)):
            return self.reply(200, MANIFEST, MANIFEST_TYPE, Docker_Content_Digest=digest(MANIFEST))
        if m[2] == "blobs" and m[3] in BLOBS:
            return self.reply(200, BLOBS[m[3]], "application/octet-stream")
        return self.error(404, "MANIFEST_UNKNOWN")

    do_HEAD = do_GET

    def do_POST(self):  # containerd tries an OAuth POST for the token first; Harbor answers this
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.error(405, "UNSUPPORTED")


class Server(http.server.ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        pass  # a client that does not trust the certificate hangs up: expected in tests


s = Server(("0.0.0.0", A.port), Handler)
if A.cert:
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(A.cert, A.key)
    s.socket = c.wrap_socket(s.socket, server_side=True, do_handshake_on_connect=False)
s.serve_forever()
