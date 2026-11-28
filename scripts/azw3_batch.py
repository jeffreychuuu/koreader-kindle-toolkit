#!/usr/bin/env python3
"""Convert DRM-free .azw3 (MOBI8) to EPUB with KindleUnpack.

kindle-helper/kfxlib rejects .azw3 ("Unknown main file type"), so AZW3 needs a
different unpacker. KindleUnpack is pure Python and produces an EPUB under
<mobi8>/ before cleaning up.

    python3 azw3_batch.py --limit 0
"""

import argparse
import concurrent.futures as cf
import glob
import os
import re
import shutil
import subprocess
import sys
import unicodedata


def norm(t):
    t = unicodedata.normalize("NFKC", t)
    return re.sub(r"\s+", "", t).lower()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--volume", default="/Volumes/Kindle")
    ap.add_argument("--unpacker", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "ku", "lib", "kindleunpack.py"))
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--workers", type=int, default=3)
    args = ap.parse_args()

    docs = os.path.join(args.volume, "documents")
    stage = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stage_azw3")
    backup = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "backup_azw3")
    os.makedirs(stage, exist_ok=True)
    os.makedirs(backup, exist_ok=True)

    existing = {norm(re.sub(r"_[0-9a-f]{8}$", "", n[:-5]))
                for n in os.listdir(docs) if n.endswith(".epub") and not n.startswith("._")}
    todo = [n for n in sorted(os.listdir(docs))
            if n.endswith(".azw3") and norm(n.rsplit("_", 1)[0]) not in existing]
    if args.limit:
        todo = todo[:args.limit]

    def work(name):
        src = os.path.join(docs, name)
        title = name.rsplit("_", 1)[0]
        outdir = os.path.join(stage, name[:-5])
        try:
            r = subprocess.run([sys.executable, args.unpacker, "-s", src, outdir],
                               capture_output=True, text=True, timeout=900)
            found = glob.glob(os.path.join(outdir, "mobi8", "*.epub")) + glob.glob(os.path.join(outdir, "*.epub"))
            if not found:
                return (name, "no epub produced: " + (r.stdout or r.stderr).strip()[-120:])
            safe = "".join(c for c in title if c not in '/\\:*?"<>|').strip() or name
            dst = os.path.join(docs, safe + ".epub")
            if os.path.exists(dst):
                dst = os.path.join(docs, "%s_%s.epub" % (safe, name.rsplit("_", 1)[-1][:8]))
            shutil.copyfile(found[0], dst)
            shutil.move(src, os.path.join(backup, name))
            sdr = src[:-5] + ".sdr"
            if os.path.isdir(sdr):
                shutil.rmtree(sdr)
            return (name, None)
        except Exception as exc:
            return (name, str(exc))
        finally:
            shutil.rmtree(outdir, ignore_errors=True)

    ok = bad = 0
    with cf.ThreadPoolExecutor(max_workers=args.workers) as pool:
        for name, err in pool.map(work, todo):
            if err:
                bad += 1
                print("FAIL %s: %s" % (name[:34], err))
            else:
                ok += 1
                print("OK %s" % name[:44])
    print("=== azw3 done %d, failed %d ===" % (ok, bad))


if __name__ == "__main__":
    sys.exit(main())
