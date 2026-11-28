#!/usr/bin/env python3
"""Guard against duplicate definitions in the plugin's Lua files.

Two classes of bug showed up during the module split:

* the same method defined twice, where the later copy referenced locals that
  had already been moved out (nil at runtime);
* a helper shadowed by an older local implementation further down the file.

Lua silently keeps the last definition, so nothing complains until it runs on
the device. This check fails fast instead.

Usage: python3 tests/check_duplicates.py [file ...]
"""

from __future__ import annotations

import collections
import re
import sys

DEFAULT_FILES = ["plugins/translate.koplugin/main.lua"]

METHOD = re.compile(r"^function Qimao:(\w+)", re.M)
LOCAL_FN = re.compile(r"^local function (\w+)", re.M)
LOCAL_VAR = re.compile(r"^local (\w+)\s*=", re.M)


def check(path: str) -> list[str]:
    with open(path, encoding="utf-8") as fh:
        text = fh.read()

    problems = []
    for label, pattern in (("method", METHOD), ("local function", LOCAL_FN)):
        names = pattern.findall(text)
        for name, count in collections.Counter(names).items():
            if count > 1:
                problems.append(f"{path}: {label} `{name}` defined {count} times")

    # local x = ... 之後再 local x = ...（同一個名稱重複宣告）
    declared = collections.Counter(LOCAL_VAR.findall(text))
    for name, count in declared.items():
        if count > 1 and name not in {"_", "i"}:
            problems.append(f"{path}: local `{name}` declared {count} times")

    return problems


def main(argv: list[str]) -> int:
    files = argv[1:] or DEFAULT_FILES
    problems = [p for f in files for p in check(f)]
    for problem in problems:
        print(problem)
    if problems:
        print(f"\n{len(problems)} duplicate definition(s)")
        return 1
    print(f"no duplicate definitions ({len(files)} file(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
