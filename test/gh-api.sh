#!/bin/bash
# gh-api.sh -- talk to THIS repository's GitHub API, and only this one.
#
#   ./test/gh-api.sh GET  pulls/12
#   ./test/gh-api.sh GET  commits/<sha>/check-runs
#   ./test/gh-api.sh POST pulls            body.json
#   ./test/gh-api.sh PUT  pulls/12/merge   body.json
#
# Why a wrapper instead of curl at the call site:
#
# The token comes from `git credential fill`, so every call site grew a
# `TOKEN=$(printf ... | git credential fill ...)` prefix. That makes the command
# string start with a variable assignment, which a permission rule cannot match
# usefully -- the only rule that would cover it is `Bash(curl *)`, and that
# permits any URL, any method, any headers. For an unattended caller that is a
# general-purpose outbound HTTP tool with the user's GitHub credentials attached.
#
# So the URL is built here. A caller supplies a method and a path RELATIVE to this
# repository's API root; it cannot reach another repository, another host, or a
# different API. The token never appears in an argument, so it cannot end up in a
# command line, a log, or a permission prompt.
set -u

REPO_SLUG="${GH_API_REPO:-AdalbertKing/zfs-snapshot-all}"
die() { echo "gh-api: $*" >&2; exit 1; }

#   ./test/gh-api.sh GET --all issues/1383/comments
#
# --all reads EVERY page of a list endpoint and prints one JSON array. A plain GET
# of a list returns GitHub's first page only (30 items, oldest first for issue
# comments), so on 2026-12-05 the 25 newest comments of the 55 in #1383 -- two
# ANSWER-NEEDED orders among them -- were never seen. A page that is not a JSON
# array (an error object, a rate-limit answer, an empty body) fails the whole read:
# an incomplete list must not look like a complete one.
all=0
[ "${2:-}" = --all ] && { all=1; set -- "$1" "${@:3}"; }
method="${1:-}"; path="${2:-}"; body="${3:-}"
[ -n "$method" ] && [ -n "$path" ] || die "usage: $0 <GET|POST|PATCH|PUT> [--all] <path-under-repo> [body.json]"
[ "$all" -eq 0 ] || [ "$method" = GET ] || die "--all is for GET only"

case "$method" in
    GET|POST|PATCH|PUT) ;;
    *) die "method '$method' is not one of GET, POST, PATCH, PUT (DELETE is deliberately not offered)" ;;
esac

# A path under this repo, nothing that can climb out of it or start a second URL.
case "$path" in
    /*|*..*|*://*|*@*) die "'$path' must be a plain path under the repository API root" ;;
    *[!A-Za-z0-9/._%~=?-]*) die "'$path' contains characters that do not belong in an API path" ;;
esac

[ -z "$body" ] || [ -f "$body" ] || die "body file '$body' does not exist"

token="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')"
[ -n "$token" ] || die "no GitHub credential available from git credential fill"

url="https://api.github.com/repos/$REPO_SLUG/$path"
set -- -sS -X "$method" \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28"
[ -n "$body" ] && set -- "$@" -d @"$body"

# Follow redirects on reads only. The job-log endpoint answers 302 to a signed
# URL on a different host, and without this the wrapper returned an empty body --
# which reads as "the log is empty", not as "the log was never fetched". That is
# the difference between diagnosing a CI failure from its own output and
# reproducing it blind on the wrong platform, which is how a Linux-only failure
# was first mistaken for a Windows artifact.
#
# GET only, and deliberately not --location-trusted: curl drops the
# Authorization header when a redirect crosses to another host, and that is the
# behaviour we want -- the signed URL carries its own credentials and this token
# must not follow it anywhere.
[ "$method" = GET ] && set -- "$@" -L

[ "$all" -eq 1 ] || exec curl "$@" "$url"

# --all: per_page=100, page 1.. until a short page. The arrays are joined by a
# JSON parser, never by text surgery; no parser -> refuse rather than guess.
PY=""
for p in python3 python; do
    "$p" -c 'import json' >/dev/null 2>&1 && { PY=$p; break; }
done
[ -n "$PY" ] || die "--all needs python3 (or python) to join the pages"
case "$url" in *\?*) sep='&' ;; *) sep='?' ;; esac
tmp="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf "$tmp"' EXIT
n=1
while :; do
    curl "$@" -o "$tmp/p$n" -w '%{http_code}' "${url}${sep}per_page=100&page=$n" > "$tmp/code" 2>"$tmp/err" \
        || die "page $n: curl failed: $(head -c 300 "$tmp/err")"
    [ "$(cat "$tmp/code")" = 200 ] || die "page $n: HTTP $(cat "$tmp/code"): $(head -c 300 "$tmp/p$n")"
    c="$("$PY" -c 'import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
if not isinstance(d,list): sys.exit(3)
sys.stdout.write(str(len(d)))' "$tmp/p$n")" || die "page $n is not a JSON array: $(head -c 300 "$tmp/p$n")"
    [ "$c" -lt 100 ] && break
    n=$((n + 1))
    [ "$n" -le 100 ] || die "more than 100 pages -- refusing to guess where the list ends"
done
"$PY" -c 'import json,sys
out=[]
for f in sys.argv[1:]: out+=json.load(open(f,encoding="utf-8"))
json.dump(out,sys.stdout)' $(i=1; while [ "$i" -le "$n" ]; do printf '%s ' "$tmp/p$i"; i=$((i + 1)); done)
