#!/usr/bin/env bash
# Seeds demo jobs through the API for eyeballing the dashboard.
# Usage: tests/seed-demo.sh [base_url] [local_header_file] [cloud_header_file]
set -euo pipefail

BASE="${1:-http://127.0.0.1:8080/api}"
HDR_LOCAL="${2:-scratch/local.header}"
HDR_CLOUD="${3:-scratch/cloud.header}"

call() { # header-file method path json
    curl -fsS -o scratch/seed-last.json -X "$2" -H "@$1" -H 'Content-Type: application/json' --data-binary "$4" "$BASE$3"
}
job()  { call "$1" PUT "/jobs/$2" "$3"; }
item() { call "$1" PUT "/jobs/$2/items/$3" "$(jq -nc --arg t "$4" --argjson d "$5" '{title:$t, done:$d}')"; }
note() { call "$1" POST "/jobs/$2/events" "$(jq -nc --arg k "$3" --arg n "$4" '{kind:$k, note:$n}')"; }

job "$HDR_LOCAL" DEMO-101 '{"title":"Migrate checkout to new payment SDK","source":"jira","url":"https://example.atlassian.net/browse/DEMO-101","manager":"mgr-local"}'
item "$HDR_LOCAL" DEMO-101 audit "Audit current SDK calls" true
item "$HDR_LOCAL" DEMO-101 swap "Swap client library" true
item "$HDR_LOCAL" DEMO-101 tests "Update integration tests" false
job "$HDR_LOCAL" DEMO-101 '{"state":"in_progress"}'
note "$HDR_LOCAL" DEMO-101 decision "Keep the v2 webhook format until marketing signs off."
job "$HDR_LOCAL" DEMO-101 '{"state":"blocked","blocked_reason":"Need sandbox API keys for the new SDK. Waiting on you to create them in the provider dashboard."}'

job "$HDR_LOCAL" newsletter-footer '{"title":"Fix newsletter footer links <b>escaped?</b>","summary":"Footer links pointed to the staging domain.\nReplaced with production URLs and added a test."}'
item "$HDR_LOCAL" newsletter-footer fix "Replace staging URLs" true
item "$HDR_LOCAL" newsletter-footer test "Add regression test" true
job "$HDR_LOCAL" newsletter-footer '{"state":"in_progress"}'
job "$HDR_LOCAL" newsletter-footer '{"state":"ready_for_review"}'

job "$HDR_CLOUD" DEMO-204 '{"title":"Nightly import job: retry on 429","source":"jira","url":"https://example.atlassian.net/browse/DEMO-204","manager":"mgr-cloud"}'
item "$HDR_CLOUD" DEMO-204 backoff "Add exponential backoff" true
item "$HDR_CLOUD" DEMO-204 metrics "Emit retry metrics" false
job "$HDR_CLOUD" DEMO-204 '{"state":"in_progress"}'
note "$HDR_CLOUD" DEMO-204 progress "Backoff merged into the importer branch."

job "$HDR_LOCAL" DEMO-150 '{"title":"Upgrade PHP to 8.5 on staging","source":"jira","url":"https://example.atlassian.net/browse/DEMO-150"}'
item "$HDR_LOCAL" DEMO-150 deps "Check extension compatibility" true
job "$HDR_LOCAL" DEMO-150 '{"state":"in_progress"}'

job "$HDR_LOCAL" docs-cleanup '{"title":"Tidy README setup section"}'

job "$HDR_CLOUD" old-report '{"title":"Weekly analytics export"}'
job "$HDR_CLOUD" old-report '{"state":"ready_for_review"}'
job "$HDR_CLOUD" old-report '{"state":"done"}'
job "$HDR_LOCAL" spike-x '{"title":"Spike: evaluate queue library","state":"cancelled"}'

# Only the local machine sends heartbeats, so DEMO-204 (cloud, in_progress) shows as STALE once
# stale_after_seconds (15 min by default) pass with no further update to it.
call "$HDR_LOCAL" POST /heartbeat '{"session":"9f1c2e7a-local-manager","role":"manager","job_key":"DEMO-150","status":"working"}'
call "$HDR_LOCAL" POST /heartbeat '{"session":"a77d03b1-local-sub","role":"subagent","job_key":"DEMO-101","status":"stopped"}'

echo "seeded"
