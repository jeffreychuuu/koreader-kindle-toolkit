#!/usr/bin/env python3
"""Convert a Kindle KFX library on the Mac and ship the EPUBs back.

    python3 batch_convert.py --host root@192.168.0.171 --mode cache
    python3 batch_convert.py --host root@192.168.0.171 --mode documents --limit 3

Mode "cache" (default) writes cc_<uuid>.epub + .positions.json + .json into
koreader/cache/kindle.koplugin/. The .kfx must be kept afterwards.
Mode "documents" writes <title>.epub into /mnt/us/documents/; the .kfx may then
be deleted, but the Kindle native library entry, cover and position sync go away.

Resumable: books the plugin already considers fresh are skipped. Free space is
checked on the device before every book.
"""

import argparse
import json
import os
import shlex
import subprocess
import sys
import time

SSH_OPTS = [
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-o", "HostKeyAlgorithms=+ssh-rsa",
    "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
    "-o", "KexAlgorithms=+diffie-hellman-group14-sha1",
    "-o", "ConnectTimeout=10",
]

CONVERTER_VERSION = "5"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="root@192.168.0.171")
    ap.add_argument("--mode", choices=["cache", "documents"], default="cache")
    ap.add_argument("--max-size", type=int, default=0, help="skip sources larger than MB (0 = no cap)")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--min-free", type=int, default=220, help="stop below this many MB free")
    ap.add_argument("--timeout", type=int, default=900, help="per-book conversion timeout")
    ap.add_argument("--device-plugin", default="/mnt/us/koreader/plugins/kindle.koplugin")
    ap.add_argument("--device-cache", default="/mnt/us/koreader/cache/kindle.koplugin")
    ap.add_argument("--device-docs", default="/mnt/us/documents")
    ap.add_argument("--dist", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "distmac"))
    ap.add_argument("--stage", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stage"))
    ap.add_argument("--log", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "batch.log"))
    args = ap.parse_args()

    dist = os.path.abspath(args.dist)
    stage = os.path.abspath(args.stage)
    log_path = os.path.abspath(args.log)
    os.makedirs(stage, exist_ok=True)
    os.makedirs(os.path.dirname(log_path), exist_ok=True)

    def log(msg):
        line = "%s %s" % (time.strftime("%H:%M:%S"), msg)
        print(line, flush=True)
        with open(log_path, "a") as fh:
            fh.write(line + "\n")

    def ssh(script, timeout=120):
        return subprocess.run(["ssh"] + SSH_OPTS + [args.host, script],
                              capture_output=True, text=True, timeout=timeout)

    def scp(remote, local):
        return subprocess.run(["scp", "-O", "-q"] + SSH_OPTS + [remote, local],
                              capture_output=True, text=True, timeout=1800)

    def free_mb():
        out = ssh("df -m /mnt/us | awk 'NR==2 {print $4}'", timeout=60).stdout.strip()
        return int(out) if out.isdigit() else -1

    plug = args.device_plugin
    list_cmd = ("env PYTHONHOME=%s/dist PYTHONPATH=%s/dist %s/dist/lib/runtime/ld-linux-armhf.so.3 "
                "--library-path %s/dist/lib/runtime %s/dist/bin/python3 /mnt/us/koreader/device_list.py "
                "--max-size %d" % (plug, plug, plug, plug, plug, args.max_size))

    res = ssh(list_cmd, timeout=300)
    if res.returncode != 0:
        log("ERROR: listing failed (device asleep?): %s" % res.stderr.strip()[:160])
        return 2
    todo = [l for l in res.stdout.splitlines() if l.count("|") == 3]
    log("mode=%s pending=%d (max %dMB)" % (args.mode, len(todo), args.max_size))

    done = failed = 0
    for i, line in enumerate(todo, 1):
        if args.limit and done >= args.limit:
            break
        uuid, path, title, size = line.split("|")
        size = int(size)
        product = os.path.basename(path).rsplit("_", 1)[-1]
        if product.endswith(".kfx"):
            product = product[:-4]
        local_kfx = os.path.join(stage, product + ".kfx")

        free = free_mb()
        if 0 <= free < args.min_free:
            log("STOP: device free space %dMB < %dMB" % (free, args.min_free))
            break

        t0 = time.time()
        log("[%d/%d] %s (%.1fMB, dev free %dMB)" % (i, len(todo), title[:34], size / 1048576.0, free))

        if not os.path.exists(local_kfx):
            part = local_kfx + ".part"
            r = scp("%s:%s/*%s.kfx" % (args.host, args.device_docs, product), part)
            if r.returncode != 0 or not os.path.exists(part):
                log("  PULL FAILED: %s" % r.stderr.strip()[:120])
                failed += 1
                continue
            os.replace(part, local_kfx)

        out_epub = os.path.join(stage, uuid + ".epub")
        r = subprocess.run([sys.executable, os.path.join(dist, "mac_convert.py"), "convert",
                            "--input", local_kfx, "--output", out_epub, "--cache-dir", "/tmp/mac_kc"],
                           capture_output=True, text=True, timeout=args.timeout)
        try:
            result = json.loads(r.stdout.strip().splitlines()[-1]) if r.stdout.strip() else {}
        except Exception:
            result = {}
        if not result.get("ok"):
            log("  CONVERT FAILED: %s" % ((r.stdout or r.stderr).strip()[-140:]))
            failed += 1
            if os.path.exists(out_epub):
                os.remove(out_epub)
            continue

        if args.mode == "documents":
            safe = "".join(c for c in title if c not in '/\\:*?"<>|').strip() or uuid
            target = "%s:%s/%s.epub" % (args.host, args.device_docs, safe)
            r = scp(out_epub, target)
            if r.returncode != 0:
                log("  PUSH FAILED: %s" % r.stderr.strip()[:120])
                failed += 1
                continue
        else:
            pos = out_epub[:-5] + ".positions.json"
            if not os.path.exists(pos):
                log("  MISSING positions.json")
                failed += 1
                continue
            ok = True
            for src, dst in ((out_epub, "cc_%s.epub" % uuid),
                             (pos, "cc_%s.positions.json" % uuid)):
                r = scp(src, "%s:%s/%s" % (args.host, args.device_cache, dst))
                if r.returncode != 0:
                    log("  PUSH FAILED: %s" % r.stderr.strip()[:120])
                    ok = False
                    break
            if not ok:
                failed += 1
                continue
            p = shlex.quote(path)
            cmd = ("mt=$(stat -c %%Y %s); sz=$(stat -c %%s %s); "
                   "printf '{\"converter_version\":\"%s\",\"source_mtime\":%%s,\"source_size\":%%s}' "
                   "\"$mt\" \"$sz\" > %s/cc_%s.json"
                   % (p, p, CONVERTER_VERSION, args.device_cache, uuid))
            r = ssh(cmd, timeout=60)
            if r.returncode != 0:
                log("  META FAILED: %s" % r.stderr.strip()[:120])
                failed += 1
                continue

        done += 1
        log("  OK in %ds" % (time.time() - t0))
        os.remove(local_kfx)

    log("=== finished: %d converted, %d failed ===" % (done, failed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
