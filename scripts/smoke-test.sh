#!/usr/bin/env bash
# HTTP smoke test for a running tezibusiness-web container.
# Used by deploy.sh on the VPS and by the CI workflow; safe to run by hand.
#
#   scripts/smoke-test.sh [base-url]      (default http://127.0.0.1:9007)
#
# Exits non-zero with a message on the first failed check.
set -Eeuo pipefail

BASE_URL="${1:-http://127.0.0.1:${TEZI_HTTP_PORT:-9007}}"
BASE_URL="${BASE_URL%/}"

command -v curl >/dev/null 2>&1 || { echo "smoke-test: curl is required" >&2; exit 2; }

fail() { echo "smoke-test: FAIL: $*" >&2; exit 1; }
pass() { echo "smoke-test: ok   $*"; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# fetch <path> -> sets $status, headers in $tmp/h, body in $tmp/b
fetch() {
  status="$(curl -sS --max-time 10 --compressed -D "$tmp/h" -o "$tmp/b" -w '%{http_code}' "$BASE_URL$1")" \
    || fail "GET $1: request failed"
}
header() { grep -i "^$1:" "$tmp/h" | tail -n1 | cut -d: -f2- | tr -d '\r' | sed 's/^ *//'; }

# 1. Homepage is the app shell, served fresh.
fetch /
[[ "$status" == 200 ]] || fail "GET / returned $status"
grep -q '<div id="root">' "$tmp/b" || fail "GET / did not return the app shell"
[[ "$(header content-type)" == text/html* ]] || fail "GET / content-type is '$(header content-type)'"
[[ "$(header cache-control)" == *no-cache* ]] || fail "GET / cache-control is '$(header cache-control)'"
pass "/ -> 200 text/html, no-cache"

# 2. The fingerprinted JS/CSS referenced by index.html exist and are cached long-term.
mapfile -t assets < <(grep -oE '/assets/[A-Za-z0-9._-]+\.(js|css)' "$tmp/b" | sort -u)
(( ${#assets[@]} > 0 )) || fail "index.html references no /assets/*.js|css files"
for a in "${assets[@]}"; do
  fetch "$a"
  [[ "$status" == 200 ]] || fail "GET $a returned $status"
  case "$a" in
    *.js)  [[ "$(header content-type)" == *javascript* ]] || fail "$a content-type is '$(header content-type)'" ;;
    *.css) [[ "$(header content-type)" == text/css* ]]   || fail "$a content-type is '$(header content-type)'" ;;
  esac
  [[ "$(header cache-control)" == *immutable* ]] || fail "$a cache-control is '$(header cache-control)'"
  pass "$a -> 200 $(header content-type), immutable"
done

# 3. Gzip is negotiated for text assets.
enc="$(curl -sS --max-time 10 -o /dev/null -H 'Accept-Encoding: gzip' -D - "$BASE_URL${assets[0]}" \
        | grep -i '^content-encoding:' | tr -d '\r' | cut -d: -f2- | tr -d ' ' || true)"
[[ "$enc" == gzip ]] || fail "${assets[0]} not gzip-compressed (content-encoding '$enc')"
pass "${assets[0]} -> gzip"

# 4. Static files from public/.
for p in /robots.txt /sitemap.xml /favicon.ico /tezi-logo.png; do
  fetch "$p"
  [[ "$status" == 200 ]] || fail "GET $p returned $status"
  pass "$p -> 200 $(header content-type)"
done

# 5. Unknown paths are a real 404 (with the homepage as body); dotfiles are never served.
fetch /this-page-does-not-exist
[[ "$status" == 404 ]] || fail "unknown path returned $status, expected 404"
pass "/this-page-does-not-exist -> 404"
for p in /.htaccess /.env /.git/config; do
  fetch "$p"
  [[ "$status" == 404 ]] || fail "GET $p returned $status, expected 404"
done
pass "dotfiles -> 404"

# 6. Security headers.
fetch /
[[ "$(header x-content-type-options)" == nosniff ]] || fail "missing X-Content-Type-Options"
[[ -n "$(header referrer-policy)" ]] || fail "missing Referrer-Policy"
pass "security headers present"

echo "smoke-test: all checks passed for $BASE_URL"
