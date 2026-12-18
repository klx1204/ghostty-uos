#!/usr/bin/env python3
"""Download and unpack Ghostty's Zig dependencies into a cache directory.

Usage: fetch-zig-deps.py <ghostty-root> <cache-p-dir> <downloads-dir>

Populates <cache-p-dir>/<package-hash>/ with each package's extracted
contents, which is the layout `zig build --system <cache-p-dir>` expects.
"""

import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tarfile

if len(sys.argv) != 4:
    print(__doc__)
    sys.exit(2)

root, cache_p, downloads = sys.argv[1:4]
os.makedirs(cache_p, exist_ok=True)
os.makedirs(downloads, exist_ok=True)

pkgs = json.load(open(os.path.join(root, "deps", "packages.json")))


def extract_package(archive, pdir):
    if archive.endswith(".tar.xz"):
        mode = "r:xz"
        path = archive
    elif archive.endswith(".tar.gz") or archive.endswith(".tgz"):
        mode = "r:gz"
        path = archive
    elif archive.endswith(".tar.zst"):
        zstd = shutil.which("zstd")
        if not zstd:
            raise RuntimeError("zstd is required to unpack " + archive)
        path = archive + ".tar"
        subprocess.run([zstd, "-d", "-f", "-q", archive, "-o", path], check=True)
        mode = "r:"
    else:
        mode = "r:*"
        path = archive

    try:
        with tarfile.open(path, mode) as tf:
            members = tf.getmembers()
            names = [m.name for m in members if m.name and m.name != "."]
            tops = {n.split("/")[0] for n in names}
            skip_top = False
            if len(tops) == 1:
                top = next(iter(tops))
                nested = any(n.startswith(top + "/") for n in names)
                all_under = all(n == top or n.startswith(top + "/") for n in names)
                # Strip the single top-level directory even when the archive
                # has no explicit directory entry for it (e.g. `aro`).
                skip_top = nested and all_under
            for m in members:
                if skip_top:
                    parts = m.name.split("/", 1)
                    if len(parts) < 2 or not parts[1]:
                        continue
                    m.name = parts[1]
                elif m.name.startswith("./"):
                    m.name = m.name[2:]
                try:
                    tf.extract(m, pdir, numeric_owner=False, filter="fully_trusted")
                except TypeError:
                    tf.extract(m, pdir, numeric_owner=False)
    finally:
        if path != archive and os.path.exists(path):
            os.remove(path)


def fetch(item):
    h, v = item
    url = v["url"]
    base = os.path.basename(url)
    dest = os.path.join(downloads, h + "-" + base)
    pdir = os.path.join(cache_p, h)
    if os.path.isdir(pdir) and os.listdir(pdir):
        return h, "cached"
    rc = 1
    for _ in range(5):
        rc = subprocess.run(
            ["curl", "-fsSL", "--retry", "3", "--retry-delay", "2", "-o", dest, url]
        ).returncode
        if rc == 0:
            break
    if rc != 0:
        return h, "DOWNLOAD FAIL " + url
    os.makedirs(pdir, exist_ok=True)
    try:
        extract_package(dest, pdir)
        os.remove(dest)
        return h, "ok"
    except Exception as e:  # noqa: BLE001
        return h, "EXTRACT FAIL " + repr(e)


failed = False
with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
    for h, st in ex.map(fetch, pkgs.items()):
        print(h[:36], st, flush=True)
        if not st.startswith("ok") and st != "cached":
            failed = True
            print("ERROR", h, st, file=sys.stderr, flush=True)

if failed:
    sys.exit(1)
