#!/bin/sh
# Tag the current commit with the version from _meta.lua and push it.
# The release workflow then creates the GitHub release that OTA updates read.
set -eu

META="plugins/translate.koplugin/_meta.lua"
VERSION=$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' "$META" | head -1)
[ -n "$VERSION" ] || { echo "找不到 _meta.lua 的 version" >&2; exit 1; }

TAG="v$VERSION"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "tag $TAG 已存在" >&2
    exit 1
fi

git tag -a "$TAG" -m "translate $TAG"
git push origin "$TAG"
echo "已推送 ${TAG}；GitHub Actions 會建立 release。"
