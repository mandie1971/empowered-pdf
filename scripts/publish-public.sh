#!/bin/bash
# Copy this repo's committed code into the public, source-available repo as one new commit.
#
# The public repo has its own short history: one commit per release, no development history,
# authored with GitHub's no-reply address instead of a personal email.
#
#   ./scripts/publish-public.sh <version> [git-ref]
#
#   <version>  the package version being published, e.g. 1.3.0 (also becomes tag v1.3.0)
#   [git-ref]  what to publish from this repo; defaults to HEAD. Only committed files are copied.
#
# The public copy lives in ../empoweredPDF-public (set EPDF_PUBLIC_DIR to use another folder).
# This script never pushes. Review the result, then push from that folder:
#   git push origin main --tags
set -euo pipefail

die() { echo "Error: $*" >&2; exit 1; }

VERSION="${1:-}"
[ -n "$VERSION" ] || die "Give the version, e.g. $0 1.3.0"
REF="${2:-HEAD}"

REPO_ROOT="$(git rev-parse --show-toplevel)"
PUBLIC_DIR="${EPDF_PUBLIC_DIR:-$(dirname "$REPO_ROOT")/empoweredPDF-public}"
AUTHOR_NAME="Agency LLC"
AUTHOR_EMAIL="123649519+mandie1971@users.noreply.github.com"

git -C "$REPO_ROOT" rev-parse --verify --quiet "$REF^{commit}" >/dev/null || die "$REF is not a commit"
[ "$(cd "$(dirname "$PUBLIC_DIR")" 2>/dev/null && pwd)/$(basename "$PUBLIC_DIR")" != "$REPO_ROOT" ] \
    || die "The public folder can't be this repo"

if [ ! -d "$PUBLIC_DIR/.git" ]; then
    if [ -d "$PUBLIC_DIR" ] && [ -n "$(ls -A "$PUBLIC_DIR")" ]; then
        die "$PUBLIC_DIR exists, isn't empty, and isn't a git repo. Not touching it."
    fi
    mkdir -p "$PUBLIC_DIR"
    git -C "$PUBLIC_DIR" init -q -b main
    echo "Created a new git repo in $PUBLIC_DIR"
fi

git -C "$PUBLIC_DIR" rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null \
    && die "Tag v$VERSION already exists in the public repo"

# Replace everything except .git with the files committed at $REF.
find "$PUBLIC_DIR" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
git -C "$REPO_ROOT" archive "$REF" | tar -x -C "$PUBLIC_DIR"

cd "$PUBLIC_DIR"
git add -A
if git diff --cached --quiet; then
    echo "Nothing changed since the last public release."
    exit 0
fi

export GIT_AUTHOR_NAME="$AUTHOR_NAME" GIT_AUTHOR_EMAIL="$AUTHOR_EMAIL"
export GIT_COMMITTER_NAME="$AUTHOR_NAME" GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL"
git commit -q -m "Empowered PDF $VERSION"
git tag -a "v$VERSION" -m "Empowered PDF $VERSION"

echo "Committed and tagged v$VERSION in $PUBLIC_DIR"
echo "Review it, then push from there: git push origin main --tags"
