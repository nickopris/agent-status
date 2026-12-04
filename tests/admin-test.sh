#!/usr/bin/env bash
# Tests the admin page (generate / revoke machine tokens) and closed-job details on the board.
# Usage: bash tests/admin-test.sh [dashboard-url] [api-url] [header-file]
# The dashboard login comes from .env via a netrc file (mode 600); no secret is put in argv.
# Generated tokens are kept in shell variables only and are revoked before the script ends.
set -euo pipefail
cd "$(dirname "$0")/.."

DASH=${1:-http://127.0.0.1:8080/dashboard/}
API=${2:-http://127.0.0.1:8080/api}
HEADER=${3:-scratch/local.header}

USER_NAME=$(sed -n 's/^DASHBOARD_USER=//p' .env)
PASS=$(sed -n 's/^DASHBOARD_PASS=//p' .env)
[ -n "$USER_NAME" ] && [ -n "$PASS" ] || { echo "DASHBOARD_USER/DASHBOARD_PASS missing in .env" >&2; exit 1; }
HOST=$(printf '%s' "$DASH" | sed -E 's#^https?://([^/:]+).*#\1#')

OUT=scratch/admin-test
mkdir -p "$OUT"
umask 077
printf 'machine %s login %s password %s\n' "$HOST" "$USER_NAME" "$PASS" > "$OUT/netrc"

pass=0; fail=0
check() { if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok    $1"; else fail=$((fail + 1)); echo "FAIL  $1"; fi; }
jqok() { local out; out=$(jq -e "$@"); }
dash() { curl -sS --netrc-file "$OUT/netrc" -o "$OUT/body.html" -D "$OUT/headers.txt" -w '%{http_code}' "$@"; }
# API call with a token from a variable: passed to curl via --config on stdin, never in argv.
api_with() { # token, path
    printf 'header = "X-Agent-Token: %s"\n' "$1" | curl -sS -K - -o "$OUT/api.json" -w '%{http_code}' "$API$2"
}

ADMIN="${DASH}admin.php"
SAME=(-H 'Sec-Fetch-Site: same-origin')
N=$(date +%s)
M="test-box-$N"

# 1. Page and guard
st=$(dash "$ADMIN")
check "GET admin.php -> 200" "$([ "$st" = 200 ]; echo $?)"
check "CSP sent" "$(grep -qi "default-src 'none'" "$OUT/headers.txt"; echo $?)"
FT=$(sed -n 's/.*name="token" value="\([0-9a-f]*\)".*/\1/p' "$OUT/body.html" | head -n 1)
check "form token present" "$([ ${#FT} -eq 64 ]; echo $?)"
st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$FT" \
    --data-urlencode "action=create" --data-urlencode "machine=$M" "$ADMIN")
check "cross-site generate -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "action=create" --data-urlencode "machine=$M" "$ADMIN")
check "generate without form token -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$FT" --data-urlencode "action=create" --data-urlencode "machine=Bad Name!" "$ADMIN")
check "invalid machine name -> 422" "$([ "$st" = 422 ]; echo $?)"
st=$(dash -X PUT "$ADMIN")
check "PUT -> 405" "$([ "$st" = 405 ]; echo $?)"

# 2. Generate: shown once, works against the API
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$FT" --data-urlencode "action=create" --data-urlencode "machine=$M" "$ADMIN")
check "generate -> 200" "$([ "$st" = 200 ]; echo $?)"
TOK=$(grep -o 'data-copy="ags-[0-9a-f]\{64\}"' "$OUT/body.html" | head -n 1 | sed 's/^data-copy="//; s/"$//')
check "token shown, ags- + 64 hex" "$([ ${#TOK} -eq 68 ]; echo $?)"
check "page says it is shown once" "$(grep -q 'shown only once' "$OUT/body.html"; echo $?)"
check "API URL hint points at /api" "$(grep -q 'data-copy="http[^"]*/api"' "$OUT/body.html"; echo $?)"

st=$(api_with "$TOK" "/jobs?state=open")
check "new token authenticates against the API" "$([ "$st" = 200 ]; echo $?)"
check "API names the new machine" "$(jqok --arg m "$M" '.machine == $m' "$OUT/api.json"; echo $?)"
st=$(api_with "ags-$(printf '0%.0s' $(seq 1 64))" "/jobs?state=open")
check "unknown ags- token -> 401" "$([ "$st" = 401 ]; echo $?)"

# 3. Listed by hint only, then revoked
st=$(dash "$ADMIN")
check "list shows the machine" "$(grep -q "<strong>$M</strong>" "$OUT/body.html"; echo $?)"
check "list never shows the token" "$(! grep -q "$TOK" "$OUT/body.html"; echo $?)"
check "list shows last 4 as hint" "$(grep -q "…${TOK: -4}" "$OUT/body.html"; echo $?)"
check "last used is recorded" "$(tr -d '\n' < "$OUT/body.html" | grep -o "<strong>$M</strong>.*" | grep -qE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}'; echo $?)"
ID=$(tr -d '\n' < "$OUT/body.html" | grep -o "<strong>$M</strong>.*" | grep -o 'name="id" value="[0-9]*"' | head -n 1 | sed 's/.*value="//; s/"$//')
check "revoke form present" "$([ -n "$ID" ]; echo $?)"
st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$FT" \
    --data-urlencode "action=revoke" --data-urlencode "id=$ID" "$ADMIN")
check "cross-site revoke -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$FT" --data-urlencode "action=revoke" --data-urlencode "id=$ID" "$ADMIN")
check "revoke -> 303" "$([ "$st" = 303 ]; echo $?)"
st=$(api_with "$TOK" "/jobs?state=open")
check "revoked token -> 401" "$([ "$st" = 401 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$FT" --data-urlencode "action=revoke" --data-urlencode "id=$ID" "$ADMIN")
check "revoke twice -> 404" "$([ "$st" = 404 ]; echo $?)"
TOK=""

# 4. Board links to the admin page
st=$(dash "$DASH")
check "board links to admin page" "$(grep -q 'href="admin.php"' "$OUT/body.html"; echo $?)"

# 5. Closed jobs keep their progress: checklist bar in the row, details on open
CKEY="closed-test-$N"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"title":"Closed progress test","state":"in_progress","summary":"closed summary text"}' "$API/jobs/$CKEY"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"title":"First step","done":true}' "$API/jobs/$CKEY/items/one"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"title":"Second step"}' "$API/jobs/$CKEY/items/two"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"state":"ready_for_review"}' "$API/jobs/$CKEY"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"state":"done"}' "$API/jobs/$CKEY"
st=$(dash "${DASH}?status=closed&q=$CKEY")
check "closed row shows checklist progress" "$(tr -d '\n' < "$OUT/body.html" | grep -o "id=\"j-$CKEY\".*" | grep -q 'class="progress mini"'; echo $?)"
check "closed row has 1/2" "$(tr -d '\n' < "$OUT/body.html" | grep -o "id=\"j-$CKEY\".*" | grep -q '<span>1/2</span>'; echo $?)"
check "closed details hidden until opened" "$(! grep -q 'class="closed-detail"' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?status=closed&q=$CKEY&open=$CKEY")
check "opened closed row shows details" "$(grep -q 'class="closed-detail"' "$OUT/body.html" && grep -q 'closed summary text' "$OUT/body.html" && grep -q 'Second step' "$OUT/body.html"; echo $?)"
check "opened closed row shows notes" "$(grep -q 'ready_for_review → done' "$OUT/body.html"; echo $?)"

echo "passed $pass, failed $fail (machine $M revoked; created $CKEY)"
[ "$fail" -eq 0 ]
