#!/usr/bin/env python3
"""Mode B batch over USB: EPUB into documents/, delete the .kfx (and .sdr).

Runs against the mounted FAT volume (/Volumes/Kindle), so no SSH is needed. All
mtime/size values come from a device-side dump (scripts/device_meta.py).

Keeps a local backup of every removed .kfx under backup_kfx/.
Skips books that already have a plugin cache entry (converted in mode A).

    python3 usb_docs_batch.py --limit 50 --workers 4
"""

import argparse
import concurrent.futures as cf
import json
import os
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DIST = os.path.join(HERE, "distmac")
CONVERTER_VERSION = "5"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--meta", default=os.path.join(HERE, "meta_raw.txt"))
    ap.add_argument("--volume", default="/Volumes/Kindle")
    ap.add_argument("--limit", type=int, default=50)
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--max-size", type=int, default=0)
    ap.add_argument("--min-size", type=int, default=0)
    ap.add_argument("--min-free", type=int, default=150)
    ap.add_argument("--timeout", type=int, default=1800)
    args = ap.parse_args()

    stage = os.path.join(HERE, "stage_b")
    backup = os.path.join(HERE, "backup_kfx")
    os.makedirs(stage, exist_ok=True)
    os.makedirs(backup, exist_ok=True)
    docs = os.path.join(args.volume, "documents")
    cache = os.path.join(args.volume, "koreader/cache/kindle.koplugin")

    rows = []
    with open(args.meta) as fh:
        for line in fh:
            p = line.rstrip("\n").split("|")
            if len(p) != 6:
                continue
            uuid, path, title, size, mtime, _cached = p
            size = int(size)
            if size > args.max_size * 1048576:
                continue
            if size < args.min_size * 1048576:
                continue
            if os.path.exists(os.path.join(cache, "cc_%s.epub" % uuid)):
                continue
            src = os.path.join(docs, os.path.basename(path))
            if not os.path.exists(src):
                continue
            rows.append((uuid, path, title, size))
    rows.sort(key=lambda r: r[3])
    if args.limit:
        rows = rows[:args.limit]

    def log(msg):
        line = "%s %s" % (time.strftime("%H:%M:%S"), msg)
        print(line, flush=True)
        with open(os.path.join(HERE, "docs_batch.log"), "a") as fh:
            fh.write(line + "\n")

    log("mode=B pending=%d workers=%d" % (len(rows), args.workers))

    def work(row):
        uuid, path, title, size = row
        src = os.path.join(docs, os.path.basename(path))
        staged = os.path.join(stage, uuid + ".kfx")
        out = os.path.join(stage, uuid + ".epub")
        try:
            shutil.copyfile(src, staged)
            r = subprocess.run([sys.executable, os.path.join(DIST, "mac_convert.py"), "convert",
                                "--input", staged, "--output", out, "--cache-dir", "/tmp/mac_kc"],
                               capture_output=True, text=True, timeout=args.timeout)
            res = json.loads(r.stdout.strip().splitlines()[-1]) if r.stdout.strip() else {}
            if not res.get("ok"):
                return (row, "convert: " + (r.stdout or r.stderr).strip()[-120:], 0)
            safe = "".join(c for c in title if c not in '/\\:*?"<>|').strip() or uuid
            dst = os.path.join(docs, safe + ".epub")
            if os.path.exists(dst):
                dst = os.path.join(docs, "%s_%s.epub" % (safe, uuid[:8]))
            shutil.copyfile(out, dst)
            epub_mb = os.path.getsize(dst) / 1048576.0
            shutil.move(staged, os.path.join(backup, os.path.basename(path)))
            sdr = src[:-4] + ".sdr"
            os.remove(src)
            if os.path.isdir(sdr):
                shutil.rmtree(sdr)
            return (row, None, epub_mb)
        except Exception as exc:
            return (row, "error: %s" % exc, 0)
        finally:
            for p in (staged, out, out[:-5] + ".positions.json"):
                if os.path.exists(p):
                    os.remove(p)

    done = failed = 0
    with cf.ThreadPoolExecutor(max_workers=args.workers) as pool:
        for fut in cf.as_completed([pool.submit(work, r) for r in rows]):
            row, err, epub_mb = fut.result()
            uuid, path, title, size = row
            if err:
                failed += 1
                log("FAIL %s: %s" % (title[:28], err))
            else:
                done += 1
                st = os.statvfs(args.volume)
                log("OK %s (%.1f->%.1fMB, %dMB free)" % (
                    title[:28], size / 1048576.0, epub_mb,
                    st.f_bavail * st.f_frsize // 1048576))

    log("=== done %d, failed %d ===" % (done, failed))


if __name__ == "__main__":
    main()
