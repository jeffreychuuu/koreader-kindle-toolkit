#!/usr/bin/env python3
"""Report — and optionally remove — duplicate EPUBs in documents/.

Two files count as the same book when their titles match after normalisation
(NFKC, whitespace removed, case-folded) and their sizes are within 1.5x. Anything
whose sizes differ more is reported as AMBIGUOUS and never deleted automatically:
that is usually a different edition, not a duplicate.

    python3 dedupe_docs.py                 # report only (default)
    python3 dedupe_docs.py --apply         # delete the smaller copies

Never touches `._*` AppleDouble files (they are macOS junk on FAT); the caller
should strip those separately with `find documents -maxdepth 1 -name '._*' -delete`.
"""

import argparse
import os
import re
import unicodedata
from collections import defaultdict

SIMILARITY = 1.5


def norm(title):
    t = unicodedata.normalize("NFKC", title)
    t = re.sub(r"\s+", "", t)
    return t.lower()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--volume", default="/Volumes/Kindle")
    ap.add_argument("--apply", action="store_true", help="delete the extra copies")
    args = ap.parse_args()

    docs = os.path.join(args.volume, "documents")
    groups = defaultdict(list)
    for name in os.listdir(docs):
        if name.startswith("._") or not name.lower().endswith(".epub"):
            continue
        stem = re.sub(r"_[0-9a-f]{8}$", "", name[:-5])
        groups[norm(stem)].append((os.path.getsize(os.path.join(docs, name)), name))

    dups = {k: sorted(v, reverse=True) for k, v in groups.items() if len(v) > 1}
    extra = sum(len(v) - 1 for v in dups.values())
    print("epub=%d unique=%d duplicate_groups=%d extra_copies=%d"
          % (sum(len(v) for v in groups.values()), len(groups), len(dups), extra))

    to_delete = []
    for key, items in sorted(dups.items()):
        sizes = [s for s, _ in items]
        if sizes[0] > sizes[-1] * SIMILARITY:
            print("AMBIGUOUS %-30s sizes=%s (kept, probably different editions)"
                  % (key[:30], [round(s / 1048576, 2) for s in sizes]))
            continue
        print("DUPLICATE %-30s keep=%s drop=%s"
              % (key[:30], items[0][1], ", ".join(n for _, n in items[1:])))
        to_delete.extend(n for _, n in items[1:])

    if args.apply and to_delete:
        for name in to_delete:
            os.remove(os.path.join(docs, name))
        print("removed=%d" % len(to_delete))
    elif to_delete:
        print("dry-run: would remove %d (rerun with --apply)" % len(to_delete))


if __name__ == "__main__":
    main()
