#!/bin/sh
# Merge dev into main without releasing. Releases stay a separate action.
set -eu

git fetch origin dev main >/dev/null 2>&1 || true
git checkout main
git pull --ff-only origin main
git merge --no-edit origin/dev
git push origin main
echo "已將 dev merge 到 main（未 release）。"
