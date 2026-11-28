#!/usr/bin/env python3
"""Report calls to names that are never defined or imported.

The module split produced crashes of exactly this shape:

    main.lua:600: attempt to call global 'getArchiver' (a nil value)

A helper had been moved to another file but a call site remained, and Lua only
complains at runtime — on the device.

Scope: direct calls `name(` in code (comments and string literals are ignored).
Method calls `obj:name(` are not checked.

Usage: python3 tests/check_undefined.py [file ...]
"""

from __future__ import annotations

import re
import sys

DEFAULT_FILES = ["plugins/translate.koplugin/main.lua"]

WHITELIST = {
    # Lua
    "assert", "collectgarbage", "coroutine", "debug", "dofile", "error", "getmetatable",
    "ipairs", "jit", "load", "loadfile", "loadstring", "module", "next", "os", "pairs",
    "pcall", "print", "rawequal", "rawget", "rawset", "require", "select", "setmetatable",
    "string", "table", "math", "io", "tonumber", "tostring", "type", "unpack", "utf8",
    "xpcall",
    # LuaJIT / ffi
    "ffi", "bit",
    # Lua keywords (defensive; the scanner should not emit these)
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto",
    "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true",
    "until", "while",
}

DECL = [
    re.compile(r"^\s*local\s+function\s+(\w+)"),
    re.compile(r"^\s*local\s+(\w+)\s*(?:,|=(?!=))"),
    re.compile(r"^\s*function\s+(\w+)\s*\("),
    re.compile(r"^\s*function\s+[\w.]+[:.](\w+)\s*\("),
    re.compile(r"\bfor\s+(\w+)(?:\s*,\s*(\w+))?\s*(?:=|\bin\b)"),
]
PARAMS = re.compile(r"\bfunction\s*[\w.:]*\s*\(([^)]*)\)")
CALL = re.compile(r"(?<![\w.:])(\w+)\s*\(")
SELF_CALL = re.compile(r"\b(?:self|plugin|ctx)\s*:\s*(\w+)\s*\(")
METHREF = re.compile(r"pcall\(\s*(?:self|plugin|ctx)\s*\.\s*(\w+)")
QLUA_METHOD = re.compile(r"^function Qimao:(\w+)", re.M)


def strip_noise(text: str) -> str:
    """Blank out comments and string literals, preserving line structure."""
    out = []
    i, n = 0, len(text)
    in_block = False
    while i < n:
        if in_block:
            end = text.find("]]", i)
            if end < 0:
                out.append("\n" * text.count("\n", i))
                return "".join(out)
            chunk = text[i:end + 2]
            out.append("\n" * chunk.count("\n"))
            i = end + 2
            in_block = False
            continue
        if text.startswith("--[[", i):
            in_block = True
            i += 4
            continue
        if text.startswith("--", i):
            end = text.find("\n", i)
            if end < 0:
                return "".join(out)
            i = end
            continue
        ch = text[i]
        if ch in "\"'":
            quote = ch
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == quote:
                    j += 1
                    break
                if text[j] == "\n":
                    break
                j += 1
            out.append('""')
            i = j
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def check(path: str) -> list[str]:
    with open(path, encoding="utf-8") as fh:
        raw = fh.read()
    code = strip_noise(raw)
    lines = code.split("\n")

    declared: set[str] = set()
    for line in lines:
        for pattern in DECL:
            for match in pattern.finditer(line):
                for group in match.groups():
                    if group:
                        declared.add(group)
        for match in PARAMS.finditer(line):
            for param in match.group(1).split(","):
                param = param.strip()
                if param:
                    declared.add(param)

    methods = set(QLUA_METHOD.findall(raw))

    problems = []
    for lineno, line in enumerate(lines, 1):
        for match in METHREF.finditer(line):
            name = match.group(1)
            if methods and name not in methods:
                problems.append(f"{path}:{lineno}: pcall({name}) has no Qimao definition")
        for match in SELF_CALL.finditer(line):
            name = match.group(1)
            if methods and name not in methods:
                problems.append(f"{path}:{lineno}: self:{name}() has no Qimao definition")
        for match in CALL.finditer(line):
            name = match.group(1)
            if name in declared or name in WHITELIST:
                continue
            # 同一行宣告（例如 `local x = fn()` 的 fn 不在此列，但 `x = function(` 要排除）
            problems.append(f"{path}:{lineno}: `{name}` called but never defined")
    return problems


def main(argv: list[str]) -> int:
    files = argv[1:] or DEFAULT_FILES
    problems = [p for f in files for p in check(f)]
    for problem in problems:
        print(problem)
    if problems:
        print(f"\n{len(problems)} undefined call(s)")
        return 1
    print(f"no undefined calls ({len(files)} file(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
