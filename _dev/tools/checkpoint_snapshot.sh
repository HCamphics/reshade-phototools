#!/usr/bin/env bash
#
# checkpoint_snapshot.sh - capture uncommitted work in a git commit without touching the worktree.
#
# Usage:
#   _dev/tools/checkpoint_snapshot.sh "<reason>"
#
# Creates a commit object reaching the current worktree state and points a local ref at it under
# refs/checkpoints/. The real index, HEAD, and all files are left untouched. Run this immediately
# before any destructive operation (git checkout/restore, git rm, rm -rf, git clean, bulk rewrite).
#
# Included: tracked files, files already staged (including force-added ignored files), and
# non-ignored untracked files. Untracked ignored files are not captured.
#
set -euo pipefail

root=$(git rev-parse --show-toplevel)
cd "$root"

label=${1:-before-destructive-change}
stamp=$(date +%Y%m%d-%H%M%S)
slug=$(printf '%s' "$label" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//')
[ -n "$slug" ] || slug=checkpoint

tmp_index=$(mktemp)
trap 'rm -f "$tmp_index"' EXIT

if [ -f "$root/.git/index" ]; then
    cp "$root/.git/index" "$tmp_index"
else
    GIT_INDEX_FILE="$tmp_index" git read-tree HEAD
fi

export GIT_INDEX_FILE="$tmp_index"
git add -A
tree=$(git write-tree)
parent=$(git rev-parse HEAD)
commit=$(git commit-tree "$tree" -p "$parent" -m "checkpoint: $label")
ref="refs/checkpoints/${stamp}-${slug}"

git update-ref "$ref" "$commit"

echo "checkpoint created: $ref"
echo "commit:             $commit"
echo "parent:             $parent"
echo
echo "Restore one path:   git checkout $ref -- <path>"
echo "Inspect tree:       git show --stat $ref"
echo "Note: real index, HEAD and worktree were not modified."
echo "Untracked ignored files are not included; stage or track them first if they matter."
