#!/usr/bin/env bash
# Tests the dashboard forms against the local stack (New job, Mark done, search, comments for
# the agent): CSRF refusals, validation, and the results via the API, including inbox and ack.
# Usage: bash tests/dashboard-form-test.sh [dashboard-url] [api-url] [header-file]
# The dashboard login comes from .env via a netrc file (mode 600); the password is never in argv.
set -euo pipefail
cd "$(dirname "$0")/.."

DASH=${1:-http://127.0.0.1:8080/dashboard/}
API=${2:-http://127.0.0.1:8080/api}
HEADER=${3:-scratch/local.header}

USER_NAME=$(sed -n 's/^DASHBOARD_USER=//p' .env)
PASS=$(sed -n 's/^DASHBOARD_PASS=//p' .env)
[ -n "$USER_NAME" ] && [ -n "$PASS" ] || { echo "DASHBOARD_USER/DASHBOARD_PASS missing in .env" >&2; exit 1; }
HOST=$(printf '%s' "$DASH" | sed -E 's#^https?://([^/:]+).*#\1#')
ORIGIN=$(printf '%s' "$DASH" | sed -E 's#^(https?://[^/]+).*#\1#')

mkdir -p scratch/form-test
umask 077
printf 'machine %s login %s password %s\n' "$HOST" "$USER_NAME" "$PASS" > scratch/form-test/netrc
OUT=scratch/form-test

pass=0; fail=0
check() { # name, condition result (0 = ok)
    if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok    $1"; else fail=$((fail + 1)); echo "FAIL  $1"; fi
}
jqok() { # jq -e filter file; status only (output captured, not printed)
    local out
    out=$(jq -e "$@")
}
dash() { # extra curl args...; prints status, body in $OUT/body.html, headers in $OUT/headers.txt
    curl -sS --netrc-file "$OUT/netrc" -o "$OUT/body.html" -D "$OUT/headers.txt" -w '%{http_code}' "$@"
}

# 1. Form renders, auto-refresh paused, token present
st=$(dash "${DASH}?new=1")
check "GET ?new=1 -> 200" "$([ "$st" = 200 ]; echo $?)"
check "form present" "$(grep -q 'name="title"' "$OUT/body.html"; echo $?)"
check "no auto-refresh while the form is open" "$(! grep -q 'http-equiv="refresh"' "$OUT/body.html"; echo $?)"
check "CSP allows form-action 'self' only" "$(grep -qi "form-action 'self'" "$OUT/headers.txt"; echo $?)"
TOKEN=$(sed -n 's/.*name="token" value="\([0-9a-f]*\)".*/\1/p' "$OUT/body.html" | head -n 1)
check "token present" "$([ ${#TOKEN} -eq 64 ]; echo $?)"

st=$(dash "$DASH")
check "board still auto-refreshes" "$(grep -q 'http-equiv="refresh"' "$OUT/body.html"; echo $?)"

SAME=(-H 'Sec-Fetch-Site: same-origin')
TITLE="Form test $(date +%s)"

# 2. CSRF refusals
st=$(dash -X POST --data-urlencode "token=$TOKEN" --data-urlencode "title=$TITLE" --data-urlencode "machine=local" "$DASH")
check "POST without same-origin proof -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$TOKEN" --data-urlencode "title=$TITLE" --data-urlencode "machine=local" "$DASH")
check "cross-site POST -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=deadbeef" --data-urlencode "title=$TITLE" --data-urlencode "machine=local" "$DASH")
check "bad token -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "title=$TITLE" --data-urlencode "machine=local" "$DASH")
check "missing token -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST -H "Origin: $ORIGIN" --data-urlencode "token=$TOKEN" --data-urlencode "title=" --data-urlencode "machine=local" "$DASH")
check "matching Origin accepted (reaches validation: empty title -> 422)" "$([ "$st" = 422 ]; echo $?)"

# 3. Validation keeps the form open with the input
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "title=   " --data-urlencode "description=keep me" --data-urlencode "machine=local" "$DASH")
check "blank title -> 422" "$([ "$st" = 422 ]; echo $?)"
check "error shown, description kept" "$(grep -q 'class="form-error"' "$OUT/body.html" && grep -q 'keep me' "$OUT/body.html"; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "title=$TITLE" --data-urlencode "machine=nope" "$DASH")
check "unknown machine -> 422" "$([ "$st" = 422 ]; echo $?)"
LONG=$(printf 'x%.0s' $(seq 1 201))
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "title=$LONG" --data-urlencode "machine=local" "$DASH")
check "title over 200 chars -> 422" "$([ "$st" = 422 ]; echo $?)"
st=$(dash -X PUT "$DASH")
check "PUT -> 405" "$([ "$st" = 405 ]; echo $?)"

# 4. Create
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "title=$TITLE" \
    --data-urlencode $'description=Line one <b>\nLine two' --data-urlencode "machine=local" "$DASH")
check "valid POST -> 303" "$([ "$st" = 303 ]; echo $?)"
LOC=$(tr -d '\r' < "$OUT/headers.txt" | sed -n 's/^[Ll]ocation: //p')
KEY=$(printf '%s' "$LOC" | sed -n 's/^\.\/?open=\([^#]*\)#.*/\1/p')
check "redirects to the open card" "$([ -n "$KEY" ]; echo $?)"
check "key is title slug + suffix" "$(printf '%s' "$KEY" | grep -Eq '^form-test-[0-9]+-[0-9a-f]{4}$'; echo $?)"

curl -sS -H @"$HEADER" -o "$OUT/job.json" "$API/jobs/$KEY?events=5"
check "job is queued" "$(jqok '.job.state == "queued"' "$OUT/job.json"; echo $?)"
check "manager is dashboard, machine local" "$(jqok '.job.manager == "dashboard" and .job.machine == "local"' "$OUT/job.json"; echo $?)"
check "description stored as summary" "$(jqok '.job.summary == "Line one <b>\nLine two"' "$OUT/job.json"; echo $?)"
check "creation note names the user" "$(jqok --arg u "$USER_NAME" 'any(.events[]; .note == "created from the dashboard by " + $u)' "$OUT/job.json"; echo $?)"

st=$(dash "${DASH}?open=$KEY")
check "card shows on the board, open, description escaped" "$(grep -q "id=\"j-$KEY\"" "$OUT/body.html" && grep -q 'Line one &lt;b&gt;' "$OUT/body.html"; echo $?)"

# 5. Mark done on a Ready for review card
RKEY="review-test-$(date +%s)"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"title":"Review test","state":"ready_for_review","summary":"Ready"}' "$API/jobs/$RKEY"
st=$(dash "${DASH}?status=ready_for_review")
check "Mark done button on review card" "$(grep -q "name=\"key\" value=\"$RKEY\"" "$OUT/body.html"; echo $?)"
check "review badge is an eye icon, labelled" "$(grep -q 'class="badge icon-badge s-ready_for_review" title="ready for review" aria-label="ready for review"' "$OUT/body.html"; echo $?)"
check "expand control is an icon, labelled" "$(grep -q 'class="toggle" href="[^"]*" title="Show more" aria-expanded="false"><svg' "$OUT/body.html" && ! grep -q '▾ Show more' "$OUT/body.html"; echo $?)"
check "no Mark done on other states" "$(! grep -q "name=\"key\" value=\"$KEY\"" "$OUT/body.html"; echo $?)"

st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$TOKEN" \
    --data-urlencode "action=done" --data-urlencode "key=$RKEY" "$DASH")
check "cross-site Mark done -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=done" --data-urlencode "key=$KEY" "${DASH}?status=ready_for_review")
check "Mark done on a queued job -> 409" "$([ "$st" = 409 ]; echo $?)"
check "409 shows a notice on the board" "$(grep -q 'class="form-error notice"' "$OUT/body.html"; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=done" --data-urlencode "key=no-such-job-xyz" "$DASH")
check "Mark done on a missing job -> 404" "$([ "$st" = 404 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=bogus" "$DASH")
check "unknown action -> 422" "$([ "$st" = 422 ]; echo $?)"

st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=done" --data-urlencode "key=$RKEY" "${DASH}?status=ready_for_review")
check "Mark done -> 303" "$([ "$st" = 303 ]; echo $?)"
LOC=$(tr -d '\r' < "$OUT/headers.txt" | sed -n 's/^[Ll]ocation: //p')
check "redirects back to the same view" "$([ "$LOC" = './?status=ready_for_review' ]; echo $?)"
curl -sS -H @"$HEADER" -o "$OUT/job.json" "$API/jobs/$RKEY?events=5"
check "job is done, machine unchanged" "$(jqok '.job.state == "done" and .job.machine == "local"' "$OUT/job.json"; echo $?)"
check "acceptance note names the user" "$(jqok --arg u "$USER_NAME" 'any(.events[]; .kind == "decision" and .note == "accepted on the dashboard by " + $u)' "$OUT/job.json"; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=done" --data-urlencode "key=$RKEY" "$DASH")
check "Mark done twice -> 409" "$([ "$st" = 409 ]; echo $?)"

# 6. Search (?q=) across card fields, checklist items and every note
N=$(date +%s)
SKEY="search-test-$N"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data "{\"title\":\"Search test\",\"state\":\"in_progress\",\"summary\":\"needle summary sumword$N\"}" "$API/jobs/$SKEY"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data "{\"title\":\"Check itemword$N here\"}" "$API/jobs/$SKEY/items/step-one"
curl -sS -X POST -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data "{\"kind\":\"note\",\"note\":\"old noteword$N\"}" "$API/jobs/$SKEY/events"
for i in 1 2 3 4 5 6; do # push that note out of the five shown on the card
    curl -sS -X POST -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
        --data "{\"kind\":\"progress\",\"note\":\"filler $i\"}" "$API/jobs/$SKEY/events"
done

st=$(dash "${DASH}?q=sumword$N")
check "search finds description" "$(grep -q "id=\"j-$SKEY\"" "$OUT/body.html" && grep -q '1 card match' "$OUT/body.html"; echo $?)"
check "search hides other cards" "$(! grep -q "id=\"j-$KEY\"" "$OUT/body.html"; echo $?)"
check "filter links keep the search" "$(grep -q "?q=sumword$N&amp;status=in_progress" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=ITEMWORD$N")
check "search finds checklist item, case-insensitive" "$(grep -q "id=\"j-$SKEY\"" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=noteword$N")
check "search finds a note older than the five shown" "$(grep -q "id=\"j-$SKEY\"" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=$RKEY")
check "search finds done jobs in the closed table" "$(grep -q ">$RKEY<" "$OUT/body.html" && grep -q '<details class="closed" open>' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=zz-nothing-matches-$N")
check "no match -> 0 cards" "$(grep -q '0 cards match' "$OUT/body.html" && ! grep -q 'class="job ' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=%25%25_%25")
check "% and _ are literal, not wildcards" "$(grep -q '0 cards match' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=%3Cscript%3Ex")
check "search text is escaped" "$(grep -q 'value="&lt;script&gt;x"' "$OUT/body.html" && ! grep -q '<script>x' "$OUT/body.html"; echo $?)"

# 7. Card details: checklist list, footer age, click-to-copy IDs, JIRA label link
st=$(dash "${DASH}?q=sumword$N&open=$SKEY")
check "open card lists checklist items" "$(grep -q 'class="checklist"' "$OUT/body.html" && grep -q "Check itemword$N here" "$OUT/body.html"; echo $?)"
check "job key copies on click" "$(grep -q "class=\"copy\" data-copy=\"$SKEY\"" "$OUT/body.html"; echo $?)"
check "card footer shows duration and updated time, with icons" "$(grep -q 'class="age"><svg class="clock"' "$OUT/body.html" && grep -q 'class="foot-times"><span class="duration" title="' "$OUT/body.html" && ! grep -q '>updated <time' "$OUT/body.html"; echo $?)"
check "CSP allows same-origin script only" "$(grep -qi "script-src 'self'" "$OUT/headers.txt"; echo $?)"
st=$(dash "${DASH}?q=sumword$N")
check "collapsed card: checklist row opens the card" "$(grep -q "class=\"progress\" href=\"?q=sumword$N&amp;open=$SKEY#j-$SKEY\"" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}copy.js?v=1")
check "copy.js served" "$([ "$st" = 200 ] && grep -q 'clipboard' "$OUT/body.html"; echo $?)"

JKEY="JTEST-$N"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data "{\"title\":\"Jira link test\",\"state\":\"queued\",\"source\":\"jira\",\"url\":\"https://example.atlassian.net/browse/$JKEY\"}" "$API/jobs/$JKEY"
st=$(dash "${DASH}?q=$JKEY")
check "JIRA label links to the issue" "$(grep -q "<a class=\"jira-tag\" href=\"https://example.atlassian.net/browse/$JKEY\"" "$OUT/body.html"; echo $?)"
MKEY="multi-jira-$N"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data "{\"title\":\"Multi ticket test\",\"state\":\"queued\",\"source\":\"jira\",\"jira\":[\"MJA-$N\",\"MJB-$N\"]}" "$API/jobs/$MKEY"
st=$(dash "${DASH}?q=$MKEY")
check "slug key shown and copies itself" "$(grep -q "class=\"copy\" data-copy=\"$MKEY\"" "$OUT/body.html"; echo $?)"
check "one chip per Jira ticket, linked via the learnt base URL" "$(grep -q "<a class=\"jira-tag\" href=\"https://example.atlassian.net/browse/MJA-$N\"" "$OUT/body.html" && grep -q "data-copy=\"https://example.atlassian.net/browse/MJB-$N\"[^>]*>MJB-$N</span>" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=MJB-$N")
check "search finds a job by any of its Jira tickets" "$(grep -q "data-copy=\"$MKEY\"" "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=$JKEY")
check "Jira ID copies the issue URL, not a link" "$(grep -q "class=\"copy\" data-copy=\"https://example.atlassian.net/browse/$JKEY\"[^>]*>$JKEY</span>" "$OUT/body.html" && ! grep -q "<a class=\"jira\"" "$OUT/body.html"; echo $?)"

# 8. Comments for the agent: dashboard box, API inbox and ack, receipts on the card
CKEY="comment-test-$N"
curl -sS -X PUT -H @"$HEADER" -H 'Content-Type: application/json' -o "$OUT/put.json" \
    --data '{"title":"Comment test","state":"in_progress"}' "$API/jobs/$CKEY"
UPDATED_BEFORE=$(curl -sS -H @"$HEADER" "$API/jobs/$CKEY" | jq -r .job.updated_at)
st=$(dash "${DASH}?open=$CKEY")
check "open card offers a comment link, no box yet" "$(grep -q "comment=$CKEY#j-$CKEY" "$OUT/body.html" && ! grep -q 'name="comment"' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?comment=$CKEY")
check "?comment=KEY opens the box on that card, refresh paused" "$(grep -q 'name="comment"' "$OUT/body.html" && grep -q "id=\"j-$CKEY\"" "$OUT/body.html" && ! grep -q 'http-equiv="refresh"' "$OUT/body.html"; echo $?)"
st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$TOKEN" \
    --data-urlencode "action=comment" --data-urlencode "key=$CKEY" --data-urlencode "comment=hi" "$DASH")
check "cross-site comment -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=comment" --data-urlencode "key=$CKEY" --data-urlencode "comment=   " "${DASH}?open=$CKEY")
check "empty comment -> 422, box stays open" "$([ "$st" = 422 ] && grep -q 'name="comment"' "$OUT/body.html"; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=comment" --data-urlencode "key=$RKEY" --data-urlencode "comment=too late" "$DASH")
check "comment on a done job -> 409" "$([ "$st" = 409 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=comment" --data-urlencode "key=$CKEY" \
    --data-urlencode $'comment=Use the <b>UK</b> layout\ncommentword'"$N" "${DASH}?open=$CKEY")
check "comment -> 303" "$([ "$st" = 303 ]; echo $?)"
LOC=$(tr -d '\r' < "$OUT/headers.txt" | sed -n 's/^[Ll]ocation: //p')
check "redirects back to the card" "$([ "$LOC" = "./?open=$CKEY#j-$CKEY" ]; echo $?)"
check "comment does not change the job's updated time" "$([ "$(curl -sS -H @"$HEADER" "$API/jobs/$CKEY" | jq -r .job.updated_at)" = "$UPDATED_BEFORE" ]; echo $?)"

st=$(dash "${DASH}?open=$CKEY")
check "card shows the comment escaped, not seen yet" "$(grep -q 'Use the &lt;b&gt;UK&lt;/b&gt; layout' "$OUT/body.html" && grep -q 'not seen by an agent yet' "$OUT/body.html"; echo $?)"
st=$(dash "$DASH")
check "collapsed card counts unseen comments" "$(grep -q 'title="1 unseen comment (no agent has acknowledged it yet)"' "$OUT/body.html" && grep -q '</svg>1</a>' "$OUT/body.html"; echo $?)"
st=$(dash "${DASH}?q=commentword$N")
check "search finds comment text" "$(grep -q "id=\"j-$CKEY\"" "$OUT/body.html"; echo $?)"

curl -sS -H @"$HEADER" -o "$OUT/inbox.json" "$API/inbox"
CID=$(jq -r --arg k "$CKEY" '[.comments[] | select(.job_key == $k)][0].id // empty' "$OUT/inbox.json")
check "API inbox lists it for the job's machine, with author" "$([ -n "$CID" ] && jqok --arg k "$CKEY" --arg u "$USER_NAME" 'any(.comments[]; .job_key == $k and .author == $u and .acked_at == null)' "$OUT/inbox.json"; echo $?)"
curl -sS -H @scratch/cloud.header -o "$OUT/inbox-cloud.json" "$API/inbox"
check "other machines' inbox does not" "$(jqok --arg k "$CKEY" 'all(.comments[]; .job_key != $k)' "$OUT/inbox-cloud.json"; echo $?)"
curl -sS -H @"$HEADER" -o "$OUT/job.json" "$API/jobs/$CKEY"
check "GET job includes comments" "$(jqok --argjson id "$CID" 'any(.comments[]; .id == $id)' "$OUT/job.json"; echo $?)"

st=$(curl -sS -o "$OUT/ack.json" -w '%{http_code}' -X POST -H @"$HEADER" "$API/comments/$CID/ack")
check "ack -> 200, changed" "$([ "$st" = 200 ] && jqok '.changed == true and .comment.acked_by == "local"' "$OUT/ack.json"; echo $?)"
st=$(curl -sS -o "$OUT/ack.json" -w '%{http_code}' -X POST -H @scratch/cloud.header "$API/comments/$CID/ack")
check "ack again keeps the first machine" "$([ "$st" = 200 ] && jqok '.changed == false and .comment.acked_by == "local"' "$OUT/ack.json"; echo $?)"
st=$(curl -sS -o "$OUT/ack.json" -w '%{http_code}' -X POST -H @"$HEADER" "$API/comments/999999999/ack")
check "ack missing comment -> 404" "$([ "$st" = 404 ]; echo $?)"
st=$(curl -sS -o "$OUT/ack.json" -w '%{http_code}' -X POST -H @"$HEADER" "$API/comments/abc/ack")
check "ack bad id -> 422" "$([ "$st" = 422 ]; echo $?)"
st=$(curl -sS -o "$OUT/ack.json" -w '%{http_code}' -H @"$HEADER" "$API/comments/$CID/ack")
check "GET ack -> 405" "$([ "$st" = 405 ]; echo $?)"
curl -sS -H @"$HEADER" -o "$OUT/inbox.json" "$API/inbox"
check "acked comment leaves the inbox" "$(jqok --arg k "$CKEY" 'all(.comments[]; .job_key != $k)' "$OUT/inbox.json"; echo $?)"
st=$(dash "${DASH}?open=$CKEY")
check "card shows who saw it" "$(grep -q '✓ seen by local' "$OUT/body.html" && ! grep -q 'not seen by an agent yet' "$OUT/body.html"; echo $?)"

# 9. Daily report popup: a machine uploads the report; the dashboard shows it and can ask for a new one
st=$(dash "$DASH")
check "top bar links to the report popup" "$(grep -q 'class="report-btn"' "$OUT/body.html" && grep -q 'href="./?report=1"' "$OUT/body.html"; echo $?)"
curl -sS -o "$OUT/report.json" -X POST -H @"$HEADER" -H 'Content-Type: application/json' \
    --data "{\"body\":\"Update for test $N\\n- <b>Shipped</b> & tested\"}" "$API/reports"
st=$(dash "${DASH}?report=1")
check "?report=1 shows the latest report escaped, with Copy" "$([ "$st" = 200 ] && grep -q 'role="dialog"' "$OUT/body.html" && grep -q "Update for test $N" "$OUT/body.html" && grep -q '&lt;b&gt;Shipped&lt;/b&gt; &amp; tested' "$OUT/body.html" && grep -q 'class="copy-report" data-copy="Update for test' "$OUT/body.html"; echo $?)"
check "report popup keeps the auto-refresh" "$(grep -q 'http-equiv="refresh"' "$OUT/body.html"; echo $?)"
st=$(dash -X POST -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' --data-urlencode "token=$TOKEN" --data-urlencode "action=report" "${DASH}?report=1")
check "cross-site report request -> 403" "$([ "$st" = 403 ]; echo $?)"
st=$(dash -X POST "${SAME[@]}" --data-urlencode "token=$TOKEN" --data-urlencode "action=report" "${DASH}?report=1&status=queued")
LOC=$(tr -d '\r' < "$OUT/headers.txt" | sed -n 's/^[Ll]ocation: //p')
check "report request -> 303 back to the popup" "$([ "$st" = 303 ] && [ "$LOC" = "./?report=1&status=queued" ]; echo $?)"
curl -sS -H @"$HEADER" -o "$OUT/latest.json" "$API/reports/latest"
check "API shows the request, with who asked" "$(jqok --arg u "$USER_NAME" '.requested == true and .requested_by == $u' "$OUT/latest.json"; echo $?)"
st=$(dash "${DASH}?report=1")
check "popup says a report was asked for" "$(grep -q 'New report asked for at' "$OUT/body.html" && ! grep -q 'value="report"' "$OUT/body.html"; echo $?)"
curl -sS -o "$OUT/report.json" -X POST -H @"$HEADER" -H 'Content-Type: application/json' --data '{"body":"Update after request"}' "$API/reports"
curl -sS -H @"$HEADER" -o "$OUT/latest.json" "$API/reports/latest"
check "uploading a report clears the request" "$(jqok '.requested == false and .report.body == "Update after request"' "$OUT/latest.json"; echo $?)"

echo "passed $pass, failed $fail (created $KEY, $RKEY, $SKEY, $JKEY, $CKEY)"
[ "$fail" -eq 0 ]
