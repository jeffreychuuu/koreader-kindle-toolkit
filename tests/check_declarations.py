#!/usr/bin/env python3
"""Guard against Lua locals that are used before they are declared.

Lua binds `local x` only for code that appears after the declaration. A method
defined earlier that references `x` silently resolves to a global, which is nil
at runtime — the error then gets swallowed by any pcall on the calling path.

This already bit us twice (Notification, isEpubPath), so keep the check cheap
and run it with the other tests.

Usage: python3 tests/check_declarations.py [file ...]
"""

from __future__ import annotations

import re
import sys

DEFAULT_FILES = ["plugins/translate.koplugin/main.lua"]

DECL = re.compile(r"^local\s+(?:function\s+)?([A-Za-z_]\w*)")


def check(path: str) -> list[str]:
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().split("\n")

    declared: dict[str, int] = {}
    for lineno, line in enumerate(lines, 1):
        match = DECL.match(line)
        if match:
            declared.setdefault(match.group(1), lineno)

    # 只檢查檔案層級的 local：函式內的 local 屬於各自作用域，
    # 同名變數在不同函式使用屬正常，放寬會產生大量誤報。
    problems = []
    for name, decl_line in declared.items():
        usage = re.compile(r"(?<![\w.:])" + re.escape(name) + r"(?![\w])")
        for lineno, line in enumerate(lines, 1):
            if lineno >= decl_line:
                break
            if DECL.match(line):
                continue
            if usage.search(line):
                problems.append(
                    f"{path}:{lineno}: `{name}` used before its declaration on line {decl_line}"
                )
                break
    return problems


def main(argv: list[str]) -> int:
    files = argv[1:] or DEFAULT_FILES
    problems = [p for f in files for p in check(f)]
    for problem in problems:
        print(problem)
    if problems:
        print(f"\n{len(problems)} late-declaration problem(s)")
        return 1
    print(f"declaration order OK ({len(files)} file(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
