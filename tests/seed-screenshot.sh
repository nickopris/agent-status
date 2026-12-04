#!/usr/bin/env bash
# Seeds a realistic-looking board for screenshots: every state, two machines, both connected.
# Run against an empty database (docker compose down -v, then up). Unlike seed-demo.sh, nothing is STALE.
# Usage: bash tests/seed-screenshot.sh [base_url] [local_header_file] [cloud_header_file]
set -euo pipefail
cd "$(dirname "$0")/.."

BASE="${1:-http://127.0.0.1:8080/api}"
L="${2:-scratch/local.header}"
C="${3:-scratch/cloud.header}"
JIRA=https://example.atlassian.net/browse

call() { # header-file method path json
    curl -fsS -o scratch/seed-last.json -X "$2" -H "@$1" -H 'Content-Type: application/json' --data-binary "$4" "$BASE$3"
}
job()  { call "$1" PUT "/jobs/$2" "$3"; }
item() { call "$1" PUT "/jobs/$2/items/$3" "$(jq -nc --arg t "$4" --argjson d "$5" '{title:$t, done:$d}')"; }
note() { call "$1" POST "/jobs/$2/events" "$(jq -nc --arg k "$3" --arg n "$4" '{kind:$k, note:$n}')"; }
beat() { call "$1" POST /heartbeat "$(jq -nc --arg s "$2" --arg r "$3" --arg j "$4" --arg st "$5" '{session:$s, role:$r, job_key:$j, status:$st}')"; }

# ---- closed (oldest first, so they sink to the bottom)
job "$C" WEB-311 "{\"title\":\"Weekly analytics export to the data warehouse\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-311\",\"manager\":\"mgr-cloud\",\"summary\":\"Export runs Mondays 02:00 UTC; CSVs land in the warehouse bucket.\"}"
item "$C" WEB-311 query "Write the export query" true
item "$C" WEB-311 cron "Schedule the job" true
item "$C" WEB-311 alert "Alert on failure" true
job "$C" WEB-311 '{"state":"in_progress"}'
job "$C" WEB-311 '{"state":"ready_for_review"}'
job "$C" WEB-311 '{"state":"done"}'

job "$L" image-cdn '{"title":"Serve product images from the CDN","manager":"mgr-local"}'
item "$L" image-cdn rewrite "Rewrite image URLs" true
item "$L" image-cdn cache "Set cache headers" true
job "$L" image-cdn '{"state":"in_progress"}'
job "$L" image-cdn '{"state":"ready_for_review"}'
job "$L" image-cdn '{"state":"done"}'

job "$L" spike-queue '{"title":"Spike: evaluate background queue libraries","manager":"mgr-local"}'
item "$L" spike-queue compare "Compare three libraries" true
item "$L" spike-queue proto "Prototype the winner" false
job "$L" spike-queue '{"state":"in_progress"}'
note "$L" spike-queue decision "Dropped: the hosting plan already includes a managed queue."
job "$L" spike-queue '{"state":"cancelled"}'

# ---- queued
job "$L" docs-setup '{"title":"Rewrite the local setup section of the README","summary":"New starters trip over the Docker steps. Shorten and test on a clean machine."}'
job "$C" WEB-342 "{\"title\":\"Rotate the staging database credentials\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-342\",\"summary\":\"Quarterly rotation. Update the secrets store and redeploy staging.\"}"
job "$L" a11y-forms '{"title":"Accessibility pass on the signup forms","summary":"Labels, error announcements and focus order."}'

# ---- in progress
job "$L" WEB-318 "{\"title\":\"Upgrade the storefront to PHP 8.5\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-318\",\"manager\":\"mgr-local\",\"summary\":\"Upgrade runtime and dependencies; fix deprecations flagged by the test run.\"}"
item "$L" WEB-318 compat "Check extension compatibility" true
item "$L" WEB-318 deps "Update dependencies" true
item "$L" WEB-318 deprec "Fix deprecation warnings" false
item "$L" WEB-318 staging "Deploy to staging" false
job "$L" WEB-318 '{"state":"in_progress"}'
note "$L" WEB-318 progress "Dependencies updated; 14 deprecation warnings left, mostly dynamic properties."

job "$C" WEB-326 "{\"title\":\"Nightly import: retry on HTTP 429 with backoff\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-326\",\"manager\":\"mgr-cloud\"}"
item "$C" WEB-326 backoff "Add exponential backoff" true
item "$C" WEB-326 metrics "Emit retry metrics" true
item "$C" WEB-326 dash "Add a panel to the ops dashboard" false
job "$C" WEB-326 '{"state":"in_progress"}'
note "$C" WEB-326 progress "Backoff and metrics merged into the importer branch."

job "$C" search-index '{"title":"Rebuild the search index with synonyms","manager":"mgr-cloud","summary":"Add a synonym list for product categories and reindex."}'
item "$C" search-index list "Draft synonym list" true
item "$C" search-index reindex "Reindex staging" false
job "$C" search-index '{"state":"in_progress"}'

job "$L" checkout-copy '{"title":"Update checkout error messages","manager":"mgr-local"}'
item "$L" checkout-copy audit "List current messages" true
item "$L" checkout-copy write "Write new copy" false
item "$L" checkout-copy tests "Update snapshot tests" false
job "$L" checkout-copy '{"state":"in_progress"}'

# ---- ready for review
job "$L" newsletter-footer '{"title":"Fix newsletter footer links","manager":"mgr-local","summary":"Footer links pointed to the staging domain. Replaced with production URLs and added a regression test."}'
item "$L" newsletter-footer fix "Replace staging URLs" true
item "$L" newsletter-footer test "Add regression test" true
job "$L" newsletter-footer '{"state":"in_progress"}'
job "$L" newsletter-footer '{"state":"ready_for_review"}'

job "$C" WEB-330 "{\"title\":\"Add rate limiting to the public API\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-330\",\"manager\":\"mgr-cloud\",\"summary\":\"Token bucket per API key, 60 requests/minute, 429 with Retry-After.\"}"
item "$C" WEB-330 impl "Implement token bucket" true
item "$C" WEB-330 headers "Send Retry-After header" true
item "$C" WEB-330 docs "Document limits" true
job "$C" WEB-330 '{"state":"in_progress"}'
job "$C" WEB-330 '{"state":"ready_for_review"}'
note "$C" WEB-330 note "PR is open; load test shows no latency change under the limit."

# ---- blocked (last, so they are the most recently updated)
job "$L" WEB-301 "{\"title\":\"Migrate checkout to the new payment SDK\",\"source\":\"jira\",\"url\":\"$JIRA/WEB-301\",\"manager\":\"mgr-local\"}"
item "$L" WEB-301 audit "Audit current SDK calls" true
item "$L" WEB-301 swap "Swap client library" true
item "$L" WEB-301 tests "Update integration tests" false
job "$L" WEB-301 '{"state":"in_progress"}'
note "$L" WEB-301 decision "Keep the v2 webhook format until the finance team signs off."
job "$L" WEB-301 '{"state":"blocked","blocked_reason":"Need sandbox API keys for the new SDK. Please create them in the payment provider dashboard."}'

job "$C" deploy-pipeline '{"title":"Move deploys to the new CI pipeline","manager":"mgr-cloud"}'
item "$C" deploy-pipeline build "Port build steps" true
item "$C" deploy-pipeline secrets "Add deploy secrets" false
item "$C" deploy-pipeline cutover "Cut over production" false
job "$C" deploy-pipeline '{"state":"in_progress"}'
job "$C" deploy-pipeline '{"state":"blocked","blocked_reason":"Which environment should go first after staging: EU or US? Waiting on your call."}'

# ---- both machines connected
beat "$L" 9f1c2e7a-local-manager manager WEB-318 working
beat "$L" a77d03b1-local-sub subagent checkout-copy working
beat "$C" 4be0c915-cloud-manager manager WEB-326 working

echo "seeded"
