#!/bin/sh
# Tag the current commit with the version from _meta.lua and push it.
# The release workflow then creates the GitHub release that OTA updates read.
set -eu

BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [ "$BRANCH" != "main" ]; then
    echo "請先 merge dev 去 main，再喺 main 上 release（目前：$BRANCH）" >&2
    exit 1
fi
git fetch origin dev >/dev/null 2>&1 || true
if git rev-parse -q --verify refs/remotes/origin/dev >/dev/null &&
   ! git merge-base --is-ancestor origin/dev HEAD; then
    echo "dev 有未 merge 嘅 commit，請先 merge 去 main" >&2
    exit 1
fi

META="plugins/translate.koplugin/_meta.lua"
VERSION=$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' "$META" | head -1)
[ -n "$VERSION" ] || { echo "找不到 _meta.lua 的 version" >&2; exit 1; }

# OTA 用 files.txt 做檔案清單，發佈前必須同實際 *.lua 一致
FILES="plugins/translate.koplugin/files.txt"
(cd plugins/translate.koplugin && ls -1 *.lua | sort) > "$FILES.tmp"
if ! cmp -s "$FILES.tmp" "$FILES"; then
    mv "$FILES.tmp" "$FILES"
    echo "$FILES 已更新，請 commit 後再發佈" >&2
    exit 1
fi
rm -f "$FILES.tmp"

TAG="v$VERSION"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "tag $TAG 已存在" >&2
    exit 1
fi

git tag -a "$TAG" -m "translate $TAG"
git push origin "$TAG"
echo "已推送 ${TAG}；GitHub Actions 會建立 release。"
