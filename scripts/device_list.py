#!/usr/bin/env python3
"""List Kindle books that still need converting, for kindle.koplugin.

Run ON THE DEVICE with the plugin's bundled CPython:

    PLUG=/mnt/us/koreader/plugins/kindle.koplugin
    env PYTHONHOME=$PLUG/dist PYTHONPATH=$PLUG/dist \
      $PLUG/dist/lib/runtime/ld-linux-armhf.so.3 --library-path $PLUG/dist/lib/runtime \
      $PLUG/dist/bin/python3 device_list.py --max-size 20

Prints: uuid|path|title|bytes   (smallest first, cache-fresh entries skipped)
"""

import argparse
import json
import os
import sqlite3

CC_DB = "/var/local/cc.db"
CACHE_DIR = "/mnt/us/koreader/cache/kindle.koplugin"
CONVERTER_VERSION = "5"

QUERY = """
SELECT p_uuid, p_location, p_titles_0_nominal, p_diskUsage
FROM Entries
WHERE p_type = 'Entry:Item'
  AND p_mimeType IN ('application/x-kfx-ebook', 'application/x-mobipocket-ebook')
  AND p_isVisibleInHome = 1
  AND COALESCE(p_isArchived, 0) = 0
  AND p_location IS NOT NULL AND p_location <> ''
ORDER BY p_diskUsage ASC
"""


def fresh(epub, meta, source):
    if not (os.path.exists(epub) and os.path.exists(meta)
            and os.path.exists(epub.replace(".epub", ".positions.json"))):
        return False
    try:
        st = os.stat(source)
        with open(meta) as fh:
            data = json.load(fh)
        return (data.get("converter_version") == CONVERTER_VERSION
                and int(data.get("source_mtime") or -1) == int(st.st_mtime)
                and int(data.get("source_size") or -1) == st.st_size)
    except Exception:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--max-size", type=int, default=0, help="skip sources larger than MB")
    args = ap.parse_args()

    con = sqlite3.connect("file:%s?mode=ro" % CC_DB, uri=True)
    rows = con.execute(QUERY).fetchall()
    con.close()

    for uuid, location, title, _disk in rows:
        source = (location if os.path.isabs(location)
                  else os.path.join("/mnt/us/documents", os.path.basename(location)))
        if not os.path.exists(source) and location.startswith("file:"):
            source = location[5:]
        if not os.path.exists(source):
            continue
        size = os.path.getsize(source)
        if args.max_size and size > args.max_size * 1024 * 1024:
            continue
        base = os.path.join(CACHE_DIR, "cc_" + uuid)
        if fresh(base + ".epub", base + ".json", source):
            continue
        title = (title or os.path.basename(source)).replace("|", "/").replace("\n", " ")
        print("%s|%s|%s|%d" % (uuid, source, title, size))


if __name__ == "__main__":
    main()
