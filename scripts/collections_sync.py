#!/usr/bin/env python3
"""Merge a hand-written category list into KOReader's collection.lua over USB.

KOReader stores its Collections in `<koreader-dir>/settings/collection.lua`,
written by `LuaSettings:flush()` -> `util.writeToFile(dump(data), ..., true, true)`.
The format produced by `frontend/dump.lua` is fully deterministic:

    -- /mnt/us/koreader/settings/collection.lua
    return {
        ["科幻"] = {
            ["settings"] = {
                ["order"] = 1,
            },
            [1] = {
                ["file"] = "/mnt/us/documents/三體.epub",
                ["order"] = 1,
            },
        },
    }

So we can parse it, merge, and rewrite it without a Lua interpreter.

Book paths inside the file are *device* paths (`/mnt/us/documents/...`), not the
macOS mount path, and KOReader silently drops entries whose file does not exist
(`readcollection.lua` -> `buildEntry()`).

Usage:
    python3 scripts/collections_sync.py                 # dry-run
    python3 scripts/collections_sync.py --apply         # write

Input format (`categories.txt` by default):

    ## 科幻
    三體
    沙丘

    ## 歷史
    萬曆十五年
"""

from __future__ import annotations

import argparse
import difflib
import os
import re
import shutil
import sys
import time
import unicodedata
from typing import Any, Iterable

BOOK_EXTS = (
    ".epub", ".azw3", ".azw", ".mobi", ".pdf", ".txt",
    ".fb2", ".cbz", ".cbr", ".djvu", ".djv", ".html", ".htm",
)

DEFAULT_EXCLUDE = ("dictionary", "詞典", "词典", "my clippings", "kppmaintests", "kppmainapp")

COLLECTION_MARK = "## "

# --------------------------------------------------------------------------
# Lua table (subset) parse / dump — mirror of frontend/dump.lua
# --------------------------------------------------------------------------


class LuaParseError(ValueError):
    pass


_UNESCAPE = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b",
             "f": "\f", "v": "\v", "\\": "\\", '"': '"', "'": "'", "\n": "\n"}


def _tokenize(text: str) -> Iterable[str]:
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c in " \t\r\n":
            i += 1
        elif text.startswith("--", i):
            # line comment (KOReader writes the file path as the first line)
            j = text.find("\n", i)
            i = n if j < 0 else j + 1
        elif c in "{}[]=,":
            yield (c, c)
            i += 1
        elif c in "\"'":
            quote = c
            i += 1
            buf = []
            while True:
                if i >= n:
                    raise LuaParseError("unterminated string")
                ch = text[i]
                if ch == "\\":
                    nxt = text[i + 1]
                    if nxt.isdigit():
                        buf.append(chr(int(text[i + 1:i + 4])))
                        i += 4
                        continue
                    buf.append(_UNESCAPE.get(nxt, nxt))
                    i += 2
                    continue
                if ch == quote:
                    i += 1
                    break
                buf.append(ch)
                i += 1
            yield ("str", "".join(buf))
        else:
            j = i
            while j < n and text[j] not in " \t\r\n{}[]=,":
                j += 1
            word = text[i:j]
            i = j
            if word in ("true", "false"):
                yield ("bool", word == "true")
            elif word == "nil":
                yield ("nil", None)
            elif word == "return":
                yield ("kw", "return")
            else:
                try:
                    yield ("num", int(word))
                except ValueError:
                    try:
                        yield ("num", float(word))
                    except ValueError:
                        raise LuaParseError(f"unexpected token {word!r}")


def parse_lua(text: str) -> Any:
    toks = list(_tokenize(text))
    pos = 0

    def peek():
        return toks[pos] if pos < len(toks) else (None, None)

    def take():
        nonlocal pos
        tok = peek()
        pos += 1
        return tok

    def value():
        nonlocal pos
        kind, val = take()
        if kind == "{":
            # table: keyed and/or array part
            tbl: dict[Any, Any] = {}
            idx = 1
            while True:
                if peek()[0] == "}":
                    take()
                    return tbl
                if peek()[0] == "[":
                    take()
                    k = value()
                    take()  # ]
                    take()  # =
                    tbl[k] = value()
                else:
                    take()  # scalar key (dump never emits these)
                    take()  # =
                    tbl[idx] = value()
                    idx += 1
                if peek()[0] == ",":
                    take()
        elif kind == "str":
            return val
        elif kind in ("num", "bool"):
            return val
        elif kind == "nil":
            return None
        raise LuaParseError(f"unexpected token {kind!r}")

    # tolerate a leading `return`
    while toks and toks[pos][0] not in ("{",):
        pos += 1
    if pos >= len(toks):
        raise LuaParseError("no table found")
    return value()


def lua_quote(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif o < 32 or o == 127:
            out.append("\\%03d" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def _lua_scalar(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, str):
        return lua_quote(v)
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return str(int(v)) if v.is_integer() else repr(v)
    if v is None:
        return "nil"
    raise TypeError(f"cannot serialise {type(v)!r}")


def dump_lua(obj: Any, indent: int = 0, out: list[str] | None = None) -> str:
    """Same shape as frontend/dump.lua: `[k] = v,` with 4-space indent."""
    out = [] if out is None else out
    if isinstance(obj, dict):
        out.append("{")
        for k, v in obj.items():
            out.append("\n")
            out.append("    " * (indent + 1))
            out.append("[")
            out.append(_lua_scalar(k))
            out.append("] = ")
            dump_lua(v, indent + 1, out)
            out.append(",")
        if obj:
            out.append("\n")
            out.append("    " * indent)
        out.append("}")
    else:
        out.append(_lua_scalar(obj))
    return "".join(out)


def read_collection_file(path: str) -> dict:
    if not os.path.exists(path):
        return {}
    with open(path, "r", encoding="utf-8") as fh:
        data = parse_lua(fh.read())
    return data if isinstance(data, dict) else {}


def write_collection_file(path: str, data: dict, backup: bool = True) -> None:
    body = "-- " + path + "\nreturn " + dump_lua(data, 0) + "\n"
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(body)
        fh.flush()
        os.fsync(fh.fileno())
    if backup and os.path.exists(path):
        shutil.copy2(path, path + ".bak")
    os.replace(tmp, path)


# --------------------------------------------------------------------------
# Book index + matching
# --------------------------------------------------------------------------

_STRIP = re.compile(
    r"(traditional chinese translated|traditional chinese translation)"
    r"|[\s_\-–—:：,，.。·・;；()（）\[\]「」『』/／?？!！'\"“”‘’=…+]+",
    re.IGNORECASE,
)


def normalize(s: str) -> str:
    s = unicodedata.normalize("NFKC", s)
    return _STRIP.sub("", s).casefold()


def strip_ext(path: str) -> str:
    stem, ext = os.path.splitext(path)
    return stem if ext.lower() in BOOK_EXTS else path


def score(query: str, candidate: str) -> float:
    a, b = normalize(query), normalize(candidate)
    if not a or not b:
        return 0.0
    if a == b:
        return 1.0
    if len(a) >= 3 and (a in b or b in a):
        # containment: prefer the candidate that covers more of the query
        ratio = min(len(a), len(b)) / max(len(a), len(b))
        return 0.9 + 0.09 * ratio
    return difflib.SequenceMatcher(None, a, b).ratio()


def scan_books(documents: str, exclude: Iterable[str] = DEFAULT_EXCLUDE) -> list[str]:
    """Return book paths relative to `documents`, POSIX-style."""
    excludes = [e.casefold() for e in exclude]
    found = []
    for root, dirs, files in os.walk(documents):
        dirs[:] = [d for d in dirs if not d.endswith(".sdr") and d != "dictionaries"]
        for name in files:
            if os.path.splitext(name)[1].lower() not in BOOK_EXTS:
                continue
            low = name.casefold()
            if any(x in low for x in excludes):
                continue
            full = os.path.join(root, name)
            found.append(os.path.relpath(full, documents).replace(os.sep, "/"))
    return sorted(found)


def parse_categories(path: str) -> list[tuple[str, list[str]]]:
    cats: list[tuple[str, list[str]]] = []
    current: list[str] | None = None
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line:
                continue
            if line.startswith(COLLECTION_MARK):
                current = []
                cats.append((line[len(COLLECTION_MARK):].strip(), current))
            elif line.startswith("#"):
                # single-# heading: a note/section divider, not a collection
                current = None
            elif current is not None:
                current.append(line)
    return cats


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------


def find_paths(volume: str) -> tuple[str, str]:
    settings = os.path.join(volume, "koreader", "settings")
    documents = os.path.join(volume, "documents")
    missing = [p for p in (settings, documents) if not os.path.isdir(p)]
    if missing:
        sys.exit("missing on device: " + ", ".join(missing))
    return settings, documents


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--volume", default="/Volumes/Kindle")
    ap.add_argument("--device-prefix", default="/mnt/us",
                    help="path the device uses for the volume root (default: /mnt/us)")
    ap.add_argument("--input", default="categories.txt")
    ap.add_argument("--threshold", type=float, default=0.75)
    ap.add_argument("--apply", action="store_true", help="write collection.lua")
    args = ap.parse_args(argv)

    settings_dir, documents = find_paths(args.volume)
    coll_path = os.path.join(settings_dir, "collection.lua")
    if not os.path.exists(args.input):
        sys.exit(f"input file not found: {args.input}")

    books = scan_books(documents)
    if not books:
        sys.exit("no books found under " + documents)

    print(f"device      : {args.volume}")
    print(f"books       : {len(books)}")
    print(f"collection  : {coll_path} "
          f"({'exists' if os.path.exists(coll_path) else 'will be created'})")

    pre_mtime = os.path.getmtime(coll_path) if os.path.exists(coll_path) else None
    existing = read_collection_file(coll_path)

    plan: dict[str, list[str]] = {}
    unmatched: list[tuple[str, str, float]] = []
    ambiguous: list[tuple[str, str, str, float, str, float]] = []

    for cat, titles in parse_categories(args.input):
        chosen: list[str] = []
        for title in titles:
            scored = sorted(((score(title, strip_ext(b)), b) for b in books), reverse=True)
            best_score, best = scored[0]
            second_score, second = scored[1] if len(scored) > 1 else (0.0, "")
            if best_score < args.threshold:
                unmatched.append((cat, title, best_score))
                continue
            if best_score < 1.0 and second_score >= best_score - 0.02:
                ambiguous.append((cat, title, best, best_score, second, second_score))
                continue
            chosen.append(best)
        plan[cat] = chosen

    # ---- report ----
    for cat, titles in parse_categories(args.input):
        got = plan.get(cat, [])
        print(f"\n[{cat}] {len(got)}/{len(titles)}")
        for title, book in zip(titles, got):
            print(f"  + {book}")
    if unmatched:
        print("\nUNMATCHED (not written):")
        for cat, title, s in unmatched:
            print(f"  ? [{cat}] {title!r} best={s:.2f}")
    if ambiguous:
        print("\nAMBIGUOUS (not written):")
        for cat, title, b1, s1, b2, s2 in ambiguous:
            print(f"  ~ [{cat}] {title!r}\n      {b1} ({s1:.2f})\n      {b2} ({s2:.2f})")

    if not sum(len(v) for v in plan.values()):
        print("\nnothing matched — not writing")
        return 0

    if not args.apply:
        print("\ndry-run; re-run with --apply to write")
        return 0

    # ---- merge (only the collections present in the input) ----
    if pre_mtime is not None and os.path.getmtime(coll_path) != pre_mtime:
        sys.exit("collection.lua changed while we were running — "
                 "quit KOReader and retry")

    next_order = 1
    for name, coll in existing.items():
        if isinstance(coll, dict):
            order = (coll.get("settings") or {}).get("order")
            if isinstance(order, int):
                next_order = max(next_order, order + 1)

    for cat, paths in plan.items():
        if not paths:
            continue
        coll = existing.get(cat)
        if not isinstance(coll, dict):
            coll = {"settings": {"order": next_order}}
            next_order += 1
            existing[cat] = coll
        settings = coll.setdefault("settings", {"order": next_order})
        if "order" not in settings:
            settings["order"] = next_order
            next_order += 1
        known = set()
        for key, item in coll.items():
            if key == "settings" or not isinstance(item, dict):
                continue
            known.add(item.get("file"))
        order = max([item.get("order", 0) for key, item in coll.items()
                     if key != "settings" and isinstance(item, dict)] or [0])
        for rel in paths:
            device_path = args.device_prefix.rstrip("/") + "/documents/" + rel
            if device_path in known:
                continue
            order += 1
            coll[_next_index(coll)] = {"file": device_path, "order": order}
            known.add(device_path)

    write_collection_file(coll_path, existing)
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"\nwritten {coll_path} at {stamp}"
          + (" (previous version kept as collection.lua.bak)"
             if os.path.exists(coll_path + ".bak") else ""))
    return 0


def _next_index(coll: dict) -> int:
    idx = 1
    while idx in coll:
        idx += 1
    return idx


if __name__ == "__main__":
    raise SystemExit(main())
