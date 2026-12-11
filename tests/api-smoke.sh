#!/usr/bin/env bash
# End-to-end API check. Usage: tests/api-smoke.sh [base_url] [local_header_file] [cloud_header_file]
# Header files contain one line: "X-Agent-Token: <token>" (keeps tokens off the command line).
set -uo pipefail

BASE="${1:-http://127.0.0.1:8080/api}"
HDR_LOCAL="${2:-scratch/local.header}"
HDR_CLOUD="${3:-scratch/cloud.header}"
OUT="scratch/smoke-body.json"
KEY="SMOKE-$(date +%s)"
PASS=0
FAIL=0
STATUS=000

req() { # method path [body] [header-file|bad|none] [content-type]
    local method=$1 path=$2 body=${3:-} hdr=${4:-$HDR_LOCAL} ctype=${5:-application/json}
    local args=(-sS -o "$OUT" -w '%{http_code}' -X "$method")
    case "$hdr" in
        none) ;;
        bad) args+=(-H 'X-Agent-Token: wrong-token') ;;
        *) args+=(-H "@$hdr") ;;
    esac
    if [ -n "$body" ]; then
        args+=(-H "Content-Type: $ctype" --data-binary "$body")
    fi
    STATUS=$(curl "${args[@]}" "$BASE$path") || STATUS=000
}

expect() { # description expected-status [jq expression that must be true]
    local desc=$1 want=$2 filter=${3:-true} got
    if [ "$filter" = "-" ]; then
        got=true # status-only check (body may not be JSON, e.g. Apache 413 page)
    else
        got=$(jq -r "($filter) | tostring" "$OUT" 2>&1) || got="jq-error"
    fi
    if [ "$STATUS" = "$want" ] && [ "$got" = "true" ]; then
        PASS=$((PASS + 1))
        printf 'ok    %s\n' "$desc"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s (status %s, want %s, check=%s)\n      %s\n' "$desc" "$STATUS" "$want" "$got" "$(head -c 300 "$OUT")"
    fi
}

echo "Testing $BASE with job $KEY"

req GET /jobs '' none;                                expect 'missing token -> 401' 401 '.error == "missing X-Agent-Token header"'
req GET /jobs '' bad;                                 expect 'bad token -> 401' 401 '.error == "invalid token"'

req PUT "/jobs/$KEY" '{"state":"queued"}';            expect 'create without title -> 422' 422
req PUT "/jobs/$KEY" '{"title":"Smoke job","source":"jira","url":"https://example.com/browse/X-1","manager":"mgr-1"}'
expect 'create -> 201' 201 '.created and .job.state == "queued" and .job.machine == "local" and .job.source == "jira"'
req PUT "/jobs/$KEY" '{"title":"Smoke job","source":"jira","url":"https://example.com/browse/X-1","manager":"mgr-1"}'
expect 'repeat identical PUT is a no-op' 200 '(.created | not) and (.changed | not)'
req PUT "/jobs/$KEY" '{"summary":"partial update"}';  expect 'partial update keeps title' 200 '.changed and .job.title == "Smoke job" and .job.summary == "partial update"'

req PUT "/jobs/$KEY" '{"state":"blocked"}';           expect 'blocked without reason -> 422' 422
req PUT "/jobs/$KEY" '{"blocked_reason":"x"}';        expect 'reason while not blocked -> 422' 422
req PUT "/jobs/$KEY" '{"state":"blocked","blocked_reason":"Need API creds from Nick"}'
expect 'blocked with reason' 200 '.job.state == "blocked" and .job.blocked_reason == "Need API creds from Nick"'
req PUT "/jobs/$KEY" '{"state":"in_progress"}';       expect 'leaving blocked clears reason' 200 '.job.state == "in_progress" and .job.blocked_reason == null'
req PUT "/jobs/$KEY" '{"state":"done"}';              expect 'done from in_progress -> 409' 409

req PUT "/jobs/$KEY" '{"url":"javascript:alert(1)"}'; expect 'non-http url -> 422' 422
req PUT "/jobs/$KEY" '{"colour":"red"}';              expect 'unknown field -> 422' 422
req PUT "/jobs/$KEY" '{"state":"nope"}';              expect 'bad state -> 422' 422
req PUT "/jobs/$KEY" "{\"title\":\"$(printf 'a%.0s' {1..201})\"}"; expect 'title over 200 chars -> 422' 422
req PUT "/jobs/$KEY" '{"title":"x"}' "$HDR_LOCAL" 'text/plain'; expect 'wrong content-type -> 415' 415
req PUT "/jobs/$KEY" '[1,2]';                         expect 'JSON array body -> 400' 400
req PUT "/jobs/$KEY" '{bad json';                     expect 'invalid JSON -> 400' 400
req PUT "/jobs/$KEY" "{\"summary\":\"$(printf 'b%.0s' {1..70000})\"}"; expect 'body over 64KB -> 413' 413 -

req PUT "/jobs/$KEY/items/step-1" '{"done":true}';    expect 'item without title -> 422' 422
req PUT "/jobs/$KEY/items/step-1" '{"title":"First step"}';  expect 'item create -> 201' 201 '.created and .item.position == 0 and (.item.done | not)'
req PUT "/jobs/$KEY/items/step-2" '{"title":"Second step"}'; expect 'second item position 1' 201 '.item.position == 1'
req PUT "/jobs/$KEY/items/step-1" '{"done":true}';    expect 'tick item' 200 '.changed and .item.done'
req PUT "/jobs/$KEY/items/step-1" '{"done":true}';    expect 'tick again is a no-op' 200 '.changed | not'
req PUT "/jobs/$KEY/items/step-1" '{"done":"yes"}';   expect 'non-bool done -> 422' 422
req PUT "/jobs/NOPE-404/items/a" '{"title":"x"}';     expect 'item on missing job -> 404' 404

req POST "/jobs/$KEY/events" '{"note":"Chose approach B"}';            expect 'note -> 201' 201 '.event.kind == "note" and .event.machine == "local"'
req POST "/jobs/$KEY/events" '{"kind":"decision","note":"Use WAL"}';   expect 'decision event' 201 '.event.kind == "decision"'
req POST "/jobs/$KEY/events" '{"kind":"shout","note":"x"}';            expect 'bad kind -> 422' 422
req POST "/jobs/$KEY/events" '{"kind":"note"}';                        expect 'missing note -> 422' 422

req GET "/jobs/$KEY"
expect 'get job with items and events' 200 '.job.items_done == 1 and .job.items_total == 2 and (.items | length) == 2 and (.events | length) == 5 and .events[0].note == "Use WAL"'
req GET "/jobs/$KEY?events=2";                        expect 'events limit' 200 '(.events | length) == 2'
req GET "/jobs/$KEY" '' "$HDR_LOCAL"
expect 'auto events cover state changes' 200 '[.events[].note] | any(test("blocked — Need API creds")) and any(test("blocked → in_progress"))'

req PUT "/jobs/$KEY" '{"jira":["ABC-12","ABC-7","ABC-12"]}'
expect 'jira list set, deduped, order kept' 200 '.changed and .job.jira == ["ABC-12","ABC-7"]'
req PUT "/jobs/$KEY" '{"jira":["ABC-12","ABC-7"]}';   expect 'same jira list is a no-op' 200 '.changed | not'
req PUT "/jobs/$KEY" '{"jira":["ABC-7","ABC-12","XY-1"]}'; expect 'jira list replaced, new order' 200 '.job.jira == ["ABC-7","ABC-12","XY-1"]'
req PUT "/jobs/$KEY" '{"jira":"ABC-1"}';              expect 'jira not a list -> 422' 422
req PUT "/jobs/$KEY" '{"jira":["abc-1"]}';            expect 'bad jira key -> 422' 422
req GET "/jobs/$KEY";                                 expect 'get shows jira, change logged' 200 '.job.jira == ["ABC-7","ABC-12","XY-1"] and (.events[0].note == "jira: ABC-7, ABC-12, XY-1")'
req GET '/jobs';                                      expect 'list shows jira' 200 "(.jobs | map(select(.key == \"$KEY\")) | .[0].jira | length) == 3"
req PUT "/jobs/$KEY" '{"jira":[]}';                   expect 'jira [] clears' 200 '.job.jira == []'
req PUT "/jobs/$KEY" '{"jira":["ABC-7","ABC-12"]}';   expect 'jira set again' 200 '.job.jira == ["ABC-7","ABC-12"]'

req GET '/jobs'
expect 'list open has counts' 200 "(.jobs | map(select(.key == \"$KEY\")) | .[0] | .items_done == 1 and .items_total == 2)"
req GET '/jobs?state=done';                           expect 'list done excludes job' 200 "(.jobs | map(.key) | index(\"$KEY\")) == null"
req GET '/jobs?state=bogus';                          expect 'bad list filter -> 422' 422
req GET '/jobs?mine=1' '' "$HDR_CLOUD";               expect 'cloud mine=1 excludes local job' 200 ".machine == \"cloud\" and ((.jobs | map(.key) | index(\"$KEY\")) == null)"
req GET '/jobs?mine=1';                               expect 'local mine=1 includes job' 200 "(.jobs | map(.key) | index(\"$KEY\")) != null"

req PUT "/jobs/$KEY" '{"state":"ready_for_review"}' "$HDR_CLOUD"; expect 'machine follows token' 200 '.job.machine == "cloud" and .job.state == "ready_for_review"'
req PUT "/jobs/$KEY" '{"state":"done"}';              expect 'done from ready_for_review' 200 '.job.state == "done"'

req POST /heartbeat '{"session":"smoke-session","role":"manager","job_key":"'"$KEY"'","status":"working"}'
expect 'heartbeat' 200 '.heartbeat.machine == "local" and .heartbeat.session == "smoke-session"'
req POST /heartbeat '{"role":"manager"}';             expect 'heartbeat without session -> 422' 422
req GET /heartbeats;                                  expect 'heartbeats list with age' 200 '.heartbeats | map(select(.session == "smoke-session")) | .[0].age_seconds >= 0'

req GET /report/activity
expect 'report activity covers the job done today' 200 ".day != null and .since != null and (.jobs | map(select(.key == \"$KEY\")) | .[0] | .state == \"done\" and (.notes_since | length) > 0 and (.checklist | length) == 2)"
req GET '/report/activity?since=yesterday';            expect 'report since an ISO-ish time' 200 '.jobs | type == "array"'
req GET '/report/activity?since=1';                    expect 'report since too long ago -> 422' 422
req POST /reports '{}';                                expect 'report without body -> 422' 422
req POST /reports '{"body":"Update","colour":"red"}';  expect 'report unknown field -> 422' 422
# Storing a report would replace the real latest one on a deployed board, so only locally.
case "$BASE" in
    http://127.0.0.1:* | http://localhost:*)
        req POST /reports '{"body":"Update for smoke\n- did things"}'
        expect 'report stored -> 201' 201 '.report.machine == "local" and .report.body == "Update for smoke\n- did things" and (.report.created_ts == null)'
        req GET /reports/latest;                       expect 'latest report returned' 200 '.report.body == "Update for smoke\n- did things" and (.requested | type) == "boolean"'
        ;;
    *)
        req GET /reports/latest;                       expect 'latest report endpoint' 200 '(.requested | type) == "boolean"'
        ;;
esac
req GET /reports;                                      expect 'GET /reports -> 405' 405

req GET /jobs/NOPE-404;                               expect 'missing job -> 404' 404
req GET /nothing;                                     expect 'unknown route -> 404' 404
req DELETE "/jobs/$KEY";                              expect 'DELETE -> 405' 405
req GET '/jobs/bad%20key';                            expect 'invalid key -> 422' 422

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
