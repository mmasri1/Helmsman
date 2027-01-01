#!/usr/bin/env python3
"""A container image archive for tests, with busybox in it: what `docker save` writes.

  fake-image.py OUT NAME... [--format docker|oci|new] [--arch amd64] [--text TEXT]

docker: manifest.json with the config and layer next to it, as Docker wrote until version 25.
oci:    an OCI layout, without manifest.json, as other tools write it.
new:    both, as Docker writes since, with an image index that also names an arm64 image whose
        blobs are not in the archive (docker pull only fetched amd64).
TEXT goes into the layer, so that two archives differ.
"""
import argparse, hashlib, io, json, tarfile

p = argparse.ArgumentParser()
p.add_argument("out")
p.add_argument("names", nargs="*")
p.add_argument("--format", default="docker", choices=["docker", "oci", "new"])
p.add_argument("--arch", default="amd64")
p.add_argument("--text", default="")
p.add_argument("--busybox", default="/bin/busybox")
A = p.parse_args()


def add(t, name, data, mode=0o644):
    i = tarfile.TarInfo(name)
    i.size, i.mode = len(data), mode
    t.addfile(i, io.BytesIO(data))


def sha(b):
    return hashlib.sha256(b).hexdigest()


buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as t:
    for d in ("bin", "tmp", "etc", "proc", "dev", "sys"):
        i = tarfile.TarInfo(d)
        i.type, i.mode = tarfile.DIRTYPE, 0o755
        t.addfile(i)
    add(t, "bin/busybox", open(A.busybox, "rb").read(), 0o755)
    add(t, "etc/text", A.text.encode())
LAYER = buf.getvalue()
CONFIG = json.dumps({
    "architecture": A.arch, "os": "linux",
    "config": {"Entrypoint": ["/bin/busybox", "sleep", "1000000"], "Env": ["PATH=/bin"]},
    "rootfs": {"type": "layers", "diff_ids": ["sha256:" + sha(LAYER)]},
}).encode()
V1 = "application/vnd.oci.image."


def desc(kind, data, **more):
    return {"mediaType": V1 + kind, "digest": "sha256:" + sha(data), "size": len(data), **more}


def blob(data):
    return "blobs/sha256/" + sha(data)


with tarfile.open(A.out, "w") as t:
    if A.format == "docker":
        c, l = sha(CONFIG) + ".json", sha(LAYER) + "/layer.tar"
        add(t, c, CONFIG)
        add(t, l, LAYER)
    else:
        c, l = blob(CONFIG), blob(LAYER)
        m = json.dumps({"schemaVersion": 2, "mediaType": V1 + "manifest.v1+json",
                        "config": desc("config.v1+json", CONFIG), "layers": [desc("layer.v1.tar", LAYER)]}).encode()
        top, kind = m, "manifest.v1+json"
        for b in (CONFIG, LAYER, m):
            add(t, blob(b), b)
        if A.format == "new":
            arm = b'{"not":"here"}'
            top = json.dumps({"schemaVersion": 2, "mediaType": V1 + "index.v1+json", "manifests": [
                desc("manifest.v1+json", m, platform={"architecture": A.arch, "os": "linux"}),
                desc("manifest.v1+json", arm, platform={"architecture": "arm64", "os": "linux"})]}).encode()
            kind = "index.v1+json"
            add(t, blob(top), top)
        add(t, "oci-layout", b'{"imageLayoutVersion":"1.0.0"}')
        add(t, "index.json", json.dumps({"schemaVersion": 2, "mediaType": V1 + "index.v1+json", "manifests": [
            desc(kind, top, annotations={"io.containerd.image.name": n, "org.opencontainers.image.ref.name": n.rsplit(":", 1)[-1]})
            for n in A.names] or [desc(kind, top)]}).encode())
    if A.format != "oci":
        # Docker writes short names here.
        add(t, "manifest.json", json.dumps([{"Config": c, "RepoTags": [
            n.removeprefix("docker.io/library/").removeprefix("docker.io/") for n in A.names] or None, "Layers": [l]}]).encode())
