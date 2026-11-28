#!/bin/bash
# code-tree.sh -- the fingerprint of everything a suite can read at one commit.
#
#   ./test/code-tree.sh [commit]        (default HEAD) -> 40 hex digits
#
# Workflow V6 S6: test evidence belongs to a CODE TREE, not to a commit, so a response, a
# verdict or a CHANGELOG edit reruns nothing. `remote-suite.sh` keys its result cache with
# this, and the CI dispatch prints it, so a lab result and a CI result can be matched.
#
# What is left out is only what no suite reads. Until 2026-11-28 the key left out all of
# `docs/` and every `*.md`, although test/deps.conf maps `docs/examples/` to configexamples
# and `release/README.md` to release: a change to an example config returned the stored
# result (Reviewer, PR #1387). So a path under `docs/` or ending in `.md` is left out
# UNLESS its `[file:]` section in that commit's test/deps.conf names a suite. A section
# ending in `/` covers everything below it, as in impact.sh. The graph is the only list.
# Review artifacts and Owner decisions stay out: the CI gates read them on every push.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
rev="${1:-HEAD}"
git rev-parse -q --verify "$rev^{commit}" >/dev/null || { echo "code-tree: '$rev' is not a commit" >&2; exit 2; }
conf=$(git show "$rev:test/deps.conf" 2>/dev/null) || { echo "code-tree: no test/deps.conf at $rev" >&2; exit 2; }
keep=$(printf '%s\n' "$conf" | awk '
    /^\[/ { name = ""; if ($0 ~ /^\[file:/) { name = $0; sub(/^\[file:/, "", name); sub(/\].*$/, "", name) } next }
    name != "" && /^suites[ \t]*=[ \t]*[^ \t]/ { print name; name = "" }
' | grep -E '^docs/|\.md$' || true)
git ls-tree -r "$rev" | awk -F'\t' -v keep="$keep" '
    BEGIN { n = split(keep, k, "\n") }
    {
        p = $2
        if (p ~ /^docs\// || p ~ /\.md$/) {
            hit = 0
            for (i = 1; i <= n; i++) {
                if (k[i] == "") continue
                if (p == k[i] || (k[i] ~ /\/$/ && index(p, k[i]) == 1)) { hit = 1; break }
            }
            if (!hit) next
        }
        print
    }' | git hash-object --stdin
