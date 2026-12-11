#!/usr/bin/env bash
# Tests client/skills/agent-status/bin/agent-status against a running local stack, under macOS /bin/bash (3.2).
# Run from the repo root: bash client/tests/cli-test.sh
# Needs scratch/local.header and scratch/cloud.header ("X-Agent-Token: <token>").
set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
unset AGENT_STATUS_TOKEN AGENT_STATUS_URL
export AGENT_STATUS_CONFIG_DIR=scratch/cli-config

LOCAL_TOKEN=$(sed -n 's/^X-Agent-Token: //p' scratch/local.header)
CLOUD_TOKEN=$(sed -n 's/^X-Agent-Token: //p' scratch/cloud.header)
KEY="CLI-$(date +%s)"
ALL=scratch/cli-all-output.txt
PASS=0
FAIL=0
OUT=''
ERR=''
RC=0

mkdir -p scratch/cli-config scratch/cli-empty
umask 077
printf '%s\n' "$LOCAL_TOKEN" > scratch/cli-config/token
chmod 600 scratch/cli-config/token
printf '%s\n' 'http://127.0.0.1:8080/api' > scratch/cli-config/url
: > "$ALL"

cli() { /bin/bash client/skills/agent-status/bin/agent-status "$@"; }

run() { # args... (stdin passes through)
    OUT=$(cli "$@" 2>scratch/cli-err.txt)
    RC=$?
    ERR=$(cat scratch/cli-err.txt)
    printf '%s\n%s\n' "$OUT" "$ERR" >> "$ALL"
}

check() { # description condition-result(0/1)
    if [ "$2" -eq 0 ]; then
        PASS=$((PASS + 1))
        printf 'ok    %s\n' "$1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s (rc=%s)\n      out: %s\n      err: %s\n' "$1" "$RC" "$(printf '%s' "$OUT" | head -c 300)" "$(printf '%s' "$ERR" | head -c 300)"
    fi
}

expect() { # description want-rc [fixed string expected in stdout+stderr]
    local ok=1
    if [ "$RC" -eq "$2" ]; then
        if [ $# -lt 3 ] || printf '%s\n%s' "$OUT" "$ERR" | grep -qF -- "$3"; then ok=0; fi
    fi
    check "$1" "$ok"
}

echo "Testing CLI with job $KEY ($(/bin/bash -c 'echo $BASH_VERSION'))"

run help;                       expect 'help' 0 'Usage:'
run;                            expect 'no args -> usage exit 2' 2
run frobnicate;                 expect 'unknown command -> 2' 2 "unknown command"

AGENT_STATUS_CONFIG_DIR=scratch/cli-empty run list; expect 'no token -> 3' 3 'no token'
chmod 644 scratch/cli-config/token
run list;                       expect 'token readable by others -> 3' 3 'chmod 600'
chmod 600 scratch/cli-config/token
AGENT_STATUS_URL=http://example.com/api run list;   expect 'plain http to remote host -> 3' 3 'https://'
AGENT_STATUS_URL=http://127.0.0.1:1/api run list;   expect 'unreachable server -> 4' 4 'could not reach'
AGENT_STATUS_TOKEN=nope-nope-nope-nope run list;    expect 'rejected token -> 1' 1 'HTTP 401'
AGENT_STATUS_URL=https://status.example.com/app/dashboard/api run list
expect 'dashboard URL -> 3 with the API URL to use' 3 'probably https://status.example.com/app/api'
AGENT_STATUS_URL=https://status.example.com/dashboard run list
expect 'bare dashboard URL -> 3' 3 'probably https://status.example.com/api'

run upsert "$KEY";              expect 'upsert without fields -> 2' 2
run upsert 'bad key';           expect 'invalid key -> 2' 2 'invalid job key'
run upsert "$KEY" --state nope; expect 'invalid state -> 2' 2 '--state must be one of'
run upsert "$KEY" --title 'CLI test job' --source adhoc --manager mgr-test
expect 'create' 0 "$KEY: created (queued)"
run upsert "$KEY" --title 'CLI test job' --source adhoc --manager mgr-test
expect 'repeat is unchanged' 0 "$KEY: unchanged (queued)"

TRICKY='He said "hi" $(whoami) `id` \n {"x":1} & <b>'
run upsert "$KEY" --title "$TRICKY"
run get "$KEY" --json
check 'title with quotes/$()/backticks round-trips exactly' "$([ "$(jq -r .job.title <<<"$OUT")" = "$TRICKY" ] && echo 0 || echo 1)"

run upsert "$KEY" --state blocked;                  expect 'blocked without reason -> 1 with server message' 1 'HTTP 422'
run upsert "$KEY" --state=blocked --reason='Need staging DB creds'
expect '--opt=value form, blocked' 0 'updated (blocked)'
run upsert "$KEY" --state in_progress;              expect 'unblock' 0 'updated (in_progress)'
run upsert "$KEY" --url 'ftp://x';                  expect 'bad url -> 1' 1 'url must be'
run upsert "$KEY" --url 'https://example.com/x';    expect 'set url' 0 'updated'
run upsert "$KEY" --url '';                         expect 'clear url' 0 'updated'
run upsert "$KEY" --jira 'abc-1';                   expect 'bad jira key -> 2' 2 'not a Jira key'
run upsert "$KEY" --jira 'ABC-1, ABC-2';            expect 'set jira tickets' 0 'updated'
run upsert "$KEY" --jira 'ABC-1,ABC-2';             expect 'same jira tickets unchanged' 0 'unchanged'

run item "$KEY" step-1 --title 'First step';        expect 'item create' 0 "$KEY/step-1: created [ ] First step"
run item "$KEY" step-2 --title 'Second step';       expect 'second item' 0 'created'
run item "$KEY" step-1 --done;                      expect 'tick' 0 'updated [x]'
run item "$KEY" step-1 --done;                      expect 'tick again unchanged' 0 'unchanged [x]'
run item "$KEY" step-3 --done;                      expect 'new item without title -> 1' 1 'title is required'
run item "$KEY" step-1;                             expect 'item without fields -> 2' 2
run item "$KEY" step-1 --position x;                expect 'bad position -> 2' 2

run note "$KEY" Chose option B over A;              expect 'note from args' 0 "$KEY: note #"
OUT=$(printf 'line one\nline two\n' | cli note "$KEY" --kind decision - 2>scratch/cli-err.txt); RC=$?; ERR=$(cat scratch/cli-err.txt)
expect 'note from stdin' 0 'decision #'
run note "$KEY" --kind shout hi;                    expect 'bad kind -> 2' 2
run note "$KEY";                                    expect 'note without text -> 2' 2

run get "$KEY"
expect 'get shows checklist' 0 '[x] step-1  First step'
expect 'get shows events' 0 'line one'
expect 'get shows jira tickets' 0 'jira: ABC-1, ABC-2'
run get "$KEY" --events 1 --json
check 'get --events limits' "$([ "$(jq '.events | length' <<<"$OUT")" = 1 ] && echo 0 || echo 1)"
run get NOPE-404;                                   expect 'missing job -> 1' 1 'HTTP 404'

run list --mine;                                    expect 'list --mine has job with counts' 0 "$KEY"
expect 'list shows machine' 0 'you are: local'
check 'list row shows 1/2' "$(printf '%s' "$OUT" | grep -F "$KEY" | grep -qF '1/2' && echo 0 || echo 1)"
check 'list row shows jira tickets' "$(printf '%s' "$OUT" | grep -F "$KEY" | grep -qF '[ABC-1, ABC-2]' && echo 0 || echo 1)"
run list --state bogus;                             expect 'bad list state -> 2' 2
run list --state all --json
check 'list --json is JSON' "$(jq -e '.jobs | type == "array"' <<<"$OUT" | grep -q true && echo 0 || echo 1)"

AGENT_STATUS_TOKEN="$CLOUD_TOKEN" run upsert "$KEY" --state ready_for_review --json
check 'env token overrides file (machine=cloud)' "$([ "$(jq -r .job.machine <<<"$OUT")" = cloud ] && echo 0 || echo 1)"

SESSION="cli-test-$KEY"
OUT=$(printf '{"session_id":"%s","hook_event_name":"Stop"}' "$SESSION" | cli heartbeat --from-hook --role manager 2>scratch/cli-err.txt); RC=$?; ERR=$(cat scratch/cli-err.txt)
check 'heartbeat --from-hook is silent and succeeds' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"
HB=$(curl -sS -H @scratch/local.header http://127.0.0.1:8080/api/heartbeats)
check 'heartbeat recorded with hook status' "$(jq -e --arg s "$SESSION" '.heartbeats | map(select(.session == $s)) | .[0] | .status == "Stop" and .role == "manager"' <<<"$HB" | grep -q true && echo 0 || echo 1)"
run heartbeat --role manager;                       expect 'heartbeat without session -> 2' 2
OUT=$(printf 'not json' | cli heartbeat --from-hook 2>scratch/cli-err.txt); RC=$?; ERR=$(cat scratch/cli-err.txt)
expect 'heartbeat --from-hook with junk stdin -> 2' 2

check 'token never printed' "$(grep -qF -e "$LOCAL_TOKEN" -e "$CLOUD_TOKEN" "$ALL" && echo 1 || echo 0)"
# Fake curl records its argv and the --config contents, proving the token travels only via the fd.
mkdir -p scratch/fakebin
cat > scratch/fakebin/curl <<'FAKE'
#!/bin/bash
printf '%s\n' "$@" > scratch/fake-curl-argv.txt
prev=''
for a in "$@"; do
    [ "$prev" = --config ] && cat "$a" > scratch/fake-curl-config.txt
    prev=$a
done
exit 7
FAKE
chmod 700 scratch/fakebin/curl
PATH="$PWD/scratch/fakebin:$PATH" run upsert "$KEY" --title x
expect 'fake curl: network error path' 4
check 'token absent from curl argv' "$(grep -qF "$LOCAL_TOKEN" scratch/fake-curl-argv.txt && echo 1 || echo 0)"
check 'token sent via --config header' "$(grep -qF "X-Agent-Token: $LOCAL_TOKEN" scratch/fake-curl-config.txt && echo 0 || echo 1)"

# A web server's own HTML 401 page (basic auth on the wrong folder) gets an explanation, not raw HTML.
mkdir -p scratch/fakebin-html
cat > scratch/fakebin-html/curl <<'FAKE'
#!/bin/bash
printf '<!DOCTYPE html>\n<html><head><title>401 Unauthorized</title></head><body>Login</body></html>\n%s' "${FAKE_STATUS:-401}"
FAKE
chmod 700 scratch/fakebin-html/curl
PATH="$PWD/scratch/fakebin-html:$PATH" run list
expect 'HTML 401 -> explains the login came from the web server' 1 'asked for a login before the request reached the API'
check 'HTML 401 -> raw HTML not shown' "$(printf '%s' "$ERR" | grep -qF '<html' && echo 1 || echo 0)"
FAKE_STATUS=404 PATH="$PWD/scratch/fakebin-html:$PATH" run list
expect 'HTML 404 -> says it is not the API' 1 'got an HTML page instead of the API'

# Comments: inbox, ack and the Stop-hook delivery (fake board answers with one comment).
run inbox;                                          expect 'inbox on the real board' 0
run ack abc;                                        expect 'ack bad id -> 2' 2 'invalid comment id'
run ack;                                            expect 'ack without id -> 2' 2
run ack 999999999;                                  expect 'ack missing comment -> 1' 1 'HTTP 404'
mkdir -p scratch/fakebin-inbox
cat > scratch/fakebin-inbox/curl <<'FAKE'
#!/bin/bash
cat scratch/fake-inbox.json
printf '\n200'
FAKE
chmod 700 scratch/fakebin-inbox/curl
printf '%s' '{"machine":"local","comments":[{"id":41,"job_key":"WEB-9","job_title":"Hero video","author":"nick","note":"Use the UK layout","age_seconds":30,"acked_at":null,"acked_by":null}]}' > scratch/fake-inbox.json
rm -rf scratch/cli-config/inbox-shown
hook_inbox() { printf '{"session_id":"%s","hook_event_name":"Stop"}' "$1" | PATH="$PWD/scratch/fakebin-inbox:$PATH" cli inbox --from-hook 2>scratch/cli-err.txt; }
OUT=$(hook_inbox sess-a); RC=$?; ERR=$(cat scratch/cli-err.txt)
check 'hook: new comment blocks the stop with it' "$(jq -e '.decision == "block" and (.reason | contains("Comment #41 on WEB-9") and contains("Use the UK layout") and contains("agent-status ack"))' <<<"$OUT" | grep -q true && echo 0 || echo 1)"
OUT=$(hook_inbox sess-a); RC=$?; ERR=$(cat scratch/cli-err.txt)
check 'hook: same session is not shown it twice' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"
OUT=$(hook_inbox sess-b); RC=$?; ERR=$(cat scratch/cli-err.txt)
check 'hook: another session is shown it once' "$(jq -e '.decision == "block"' <<<"$OUT" | grep -q true && echo 0 || echo 1)"
printf '%s' '{"machine":"local","comments":[]}' > scratch/fake-inbox.json
OUT=$(hook_inbox sess-c); RC=$?; ERR=$(cat scratch/cli-err.txt)
check 'hook: no comments -> silent' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"
OUT=$(printf '{"session_id":"x/../../evil","hook_event_name":"Stop"}' | PATH="$PWD/scratch/fakebin-inbox:$PATH" cli inbox --from-hook 2>scratch/cli-err.txt); RC=$?
check 'hook: session id cannot escape the shown folder' "$([ "$RC" -eq 0 ] && [ -z "$(find scratch/cli-config/inbox-shown -name '*evil*' ! -name 'x....evil')" ] && [ ! -e scratch/evil ] && echo 0 || echo 1)"
OUT=$(printf '{"session_id":"s","hook_event_name":"Stop"}' | PATH="$PWD/scratch/fakebin:$PATH" cli inbox --from-hook 2>scratch/cli-err.txt); RC=$?
check 'hook: board unreachable -> no output (wrapper ignores the exit code)' "$([ "$RC" -ne 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"

# Daily report: a fake `claude` stands in for Claude Code (records its args and input).
mkdir -p scratch/fakebin-claude
cat > scratch/fakebin-claude/claude <<'FAKE'
#!/bin/bash
printf '%s\n' "$@" > scratch/fake-claude-args.txt
cat > scratch/fake-claude-in.json
[ -z "${FAKE_CLAUDE_FAIL:-}" ] || exit 7
printf 'Update for test\n- Shipped the thing\n'
FAKE
chmod 700 scratch/fakebin-claude/claude
REPORT_CMD="$PWD/scratch/fakebin-claude/claude"
AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --dry-run
expect 'report --dry-run prints the written report' 0 'Shipped the thing'
check 'report: claude gets the activity JSON on stdin' "$(jq -e '.day and (.jobs | type == "array")' scratch/fake-claude-in.json | grep -q true && echo 0 || echo 1)"
check 'report: claude runs headless, no tools, no hooks or CLAUDE.md' "$(grep -qx -- '-p' scratch/fake-claude-args.txt && grep -qx -- '--safe-mode' scratch/fake-claude-args.txt && grep -qx -- '--tools' scratch/fake-claude-args.txt && grep -qx -- '--system-prompt' scratch/fake-claude-args.txt && echo 0 || echo 1)"
AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --model sonnet
expect 'report uploads it' 0 'uploaded'
check 'report: --model is passed on' "$(grep -qx -- 'sonnet' scratch/fake-claude-args.txt && echo 0 || echo 1)"
LATEST=$(curl -sS -H @scratch/local.header http://127.0.0.1:8080/api/reports/latest)
check 'report: board has it as the latest' "$(jq -e '.report.body == "Update for test\n- Shipped the thing" and .report.machine == "local" and .requested == false' <<<"$LATEST" | grep -q true && echo 0 || echo 1)"
rm -f scratch/fake-claude-args.txt
AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --if-requested
check 'report --if-requested with no request: silent, claude not run' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -e scratch/fake-claude-args.txt ] && echo 0 || echo 1)"
AGENT_STATUS_REPORT_AT=00:00 AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --auto
check 'report --auto: already written since the report time -> silent, claude not run' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -e scratch/fake-claude-args.txt ] && echo 0 || echo 1)"
AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --auto
check 'report --auto: no report time set -> silent' "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -e scratch/fake-claude-args.txt ] && echo 0 || echo 1)"
AGENT_STATUS_REPORT_AT=5pm AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --auto
expect 'report --auto: bad report time -> 3' 3 'HH:MM'
FAKE_CLAUDE_FAIL=1 AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report
expect 'report: claude failing -> 1, nothing uploaded' 1 'exited with 7'
AGENT_STATUS_REPORT_CMD=/nonexistent/claude run report
expect 'report: claude missing -> 3' 3 'not found'
AGENT_STATUS_REPORT_CMD=$REPORT_CMD run report --since 1
expect 'report: --since too long ago -> 1' 1 'last 31 days'

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
