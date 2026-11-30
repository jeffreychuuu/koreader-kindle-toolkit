#!/bin/sh
# Copy the translate plugin to a mounted Kindle and verify every byte arrived.
#
# FAT + USB has produced truncated files before (a half-written module made the
# whole plugin fail to load, with the only clue buried in crash.log). This
# script copies, flushes, then compares checksums and exits non-zero on drift.
#
# Usage: scripts/deploy_plugin.sh [plugin-dir] [volume]

set -eu

SRC="${1:-plugins/translate.koplugin}"
VOLUME="${2:-/Volumes/Kindle}"
DST="$VOLUME/koreader/plugins/$(basename "$SRC")"

[ -d "$VOLUME/koreader" ] || { echo "Kindle 未掛載：$VOLUME" >&2; exit 1; }
[ -d "$SRC" ] || { echo "找不到插件目錄：$SRC" >&2; exit 1; }

mkdir -p "$DST"

# 刪除舊前綴殘留（s2t_* 是改名前的模組）
rm -f "$DST"/s2t_*.lua

# 刪除本機已移除的模組，否則舊檔會一直留在機上
for f in "$DST"/translate_*.lua; do
    [ -e "$f" ] || continue
    [ -f "$SRC/$(basename "$f")" ] || rm -f "$f"
done

cp "$SRC"/*.lua "$DST"/
find "$DST" -name '._*' -delete
sync

fail=0
for f in "$SRC"/*.lua; do
    name=$(basename "$f")
    if [ ! -f "$DST/$name" ]; then
        echo "MISSING  $name"
        fail=1
    elif [ "$(md5 -q "$f")" != "$(md5 -q "$DST/$name")" ]; then
        echo "CORRUPT  $name  (repo $(wc -c < "$f" | tr -d ' ') bytes, device $(wc -c < "$DST/$name" | tr -d ' ') bytes)"
        fail=1
    fi
done

if [ "$fail" -ne 0 ]; then
    echo "部署未完成，請重試（或重新插拔 USB）" >&2
    exit 1
fi

REF="${PLUGIN_REF:-}"
if [ -z "$REF" ]; then
    BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    SHA=$(git rev-parse --short=7 HEAD 2>/dev/null || true)
    [ -n "$SHA" ] && REF="${BRANCH:-main}@$SHA"
fi
if [ -n "$REF" ]; then
    printf '%s\n' "$REF" > "$DST/commit.txt"
    echo "build: $REF"
fi

echo "已部署並驗證 $(ls "$SRC"/*.lua | wc -l | tr -d ' ') 個檔案 → $DST"
