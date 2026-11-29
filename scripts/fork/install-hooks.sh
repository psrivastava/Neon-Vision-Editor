#!/usr/bin/env bash
# Install fork git hooks into .git/hooks/.
#
# Why not core.hooksPath? Amazon's git-defender sets it globally to
# /usr/local/amazon/var/git-defender/hooks. Pointing this repo at its own
# directory would bypass git-defender. Instead the per-repo hook chains to
# the global one.
set -eu
cd "$(git rev-parse --show-toplevel)"

SRC="scripts/fork/hooks"
DST=".git/hooks"

install_one() {
    local name="$1"
    install -m 0755 "${SRC}/${name}" "${DST}/${name}"
    echo "  installed ${DST}/${name}"
}

install_one pre-commit

echo
echo "Fork hooks installed. Bypass once with:  NVE_SKIP_NOTES_CHECK=1 git commit ..."
