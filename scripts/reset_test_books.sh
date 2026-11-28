#!/bin/sh
# Reset the KOReader test books on a mounted Kindle.
#
# For each book name: delete the copy on the device, delete its work directory
# (translation cache, .orig backup, state), delete stray .part files, then copy
# a fresh copy from ~/Desktop and verify the checksum.
#
# Usage: scripts/reset_test_books.sh [book.epub ...]
#   (no arguments = the two books used for translate-plugin testing)

set -eu

VOLUME="${VOLUME:-/Volumes/Kindle}"
DOCS="$VOLUME/documents"
WORK="$VOLUME/koreader/.moon/cache/local/book"
DESKTOP="${DESKTOP:-$HOME/Desktop}"

if [ "$#" -gt 0 ]; then
    BOOKS="$*"
else
    BOOKS="shakespeare-henry-iv.epub
How Trump Thinks - Peter Oborne.epub"
fi

[ -d "$DOCS" ] || { echo "找不到 $DOCS（Kindle 未掛載？）" >&2; exit 1; }

echo "$BOOKS" | while IFS= read -r name; do
    [ -n "$name" ] || continue
    src="$DESKTOP/$name"
    [ -f "$src" ] || { echo "跳過（桌面沒有）：$name" >&2; continue; }

    # 1. 清機上的書 + 殘檔
    rm -f "$DOCS/$name" "$DOCS/$name.part" "$DOCS/._$name"

    # 2. 清工作目錄（key = md5 of device path）
    key=$(printf '%s' "/mnt/us/documents/$name" | md5)
    if [ -d "$WORK/$key" ]; then
        rm -rf "$WORK/$key"
        cleared="已清除快取"
    else
        cleared="無快取"
    fi

    # 3. 重新匯入
    cp "$src" "$DOCS/$name"

    # 4. 驗證
    a=$(md5 -q "$src")
    b=$(md5 -q "$DOCS/$name")
    if [ "$a" = "$b" ]; then
        printf '%-42s %s  %s bytes  (%s)\n' "$name" "OK" "$(stat -f %z "$DOCS/$name")" "$cleared"
    else
        printf '%-42s %s\n' "$name" "MD5 不一致！" >&2
        exit 1
    fi
done

echo "完成。可以拔線測試。"
