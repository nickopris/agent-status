#!/usr/bin/env bash
# Tests client/install.sh in a scratch Claude home (never touches ~/.claude).
# Run from the repo root with the local stack up: bash client/tests/install-test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

T=scratch/it
PASS=0
FAIL=0
OUT=''

ok()  { PASS=$((PASS + 1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '      %s\n' "$2"; }
check() { if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-}"; fi; }
jqtrue() { jq -e "$1" "$2" | grep -q '^true$' && echo 0 || echo 1; }

rm -rf "$T"
mkdir -p "$T/claude" "$T/config" "$T/bin"
chmod 700 "$T/config"
cp scratch/cli-config/token scratch/cli-config/url "$T/config/"
chmod 600 "$T/config/token"
ABS_T="$PWD/$T"

cat > "$T/claude/settings.json" <<'JSON'
{
  "permissions": { "allow": ["Bash(git status)"] },
  "hooks": {
    "PreToolUse": [ { "matcher": "Bash", "hooks": [ { "type": "command", "command": "rtk-rewrite" } ] } ],
    "Stop": [ { "hooks": [ { "type": "command", "command": "say done" } ] } ]
  }
}
JSON
printf '@RTK.md\n\nNo sycophantic behavior.\n' > "$T/claude/CLAUDE.md"
cp "$T/claude/CLAUDE.md" "$T/CLAUDE.md.orig"

install() { bash client/install.sh --claude-dir "$T/claude" --config-dir "$ABS_T/config" --bin-dir "$T/bin" "$@"; }

OUT=$(install 2>&1); check 'install runs' $? "$OUT"
printf '%s\n' "$OUT" | grep -q 'connected as machine: local'; check 'install verifies connection' $? "$OUT"
OUT=$(install 2>&1); check 'second install runs (idempotent)' $? "$OUT"

GOOD_URL=$(cat "$T/config/url")
OUT=$(printf 'https://status.example.com/app/dashboard/api\n%s\n\n' "$GOOD_URL" | install --configure 2>&1)
check 'configure: dashboard URL re-prompts' "$(printf '%s' "$OUT" | grep -qF 'try https://status.example.com/app/api' && echo 0 || echo 1)" "$OUT"
check 'configure: keeps the corrected URL' "$([ "$(cat "$T/config/url")" = "$GOOD_URL" ] && echo 0 || echo 1)" "$(cat "$T/config/url")"
printf '%s\n' "$OUT" | grep -q 'connected as machine: local'; check 'configure: connects after the correction' $? "$OUT"
OUT=$(printf 'https://x.example/dashboard\nhttps://x.example/dashboard/\nhttps://x.example/dashboard/api\n' | install --configure 2>&1); RC=$?
check 'configure: gives up after three dashboard URLs' "$([ "$RC" -ne 0 ] && [ "$(cat "$T/config/url")" = "$GOOD_URL" ] && echo 0 || echo 1)" "$OUT"

S="$T/claude/settings.json"
check 'settings: permissions preserved' "$(jqtrue '.permissions.allow == ["Bash(git status)"]' "$S")"
check 'settings: other PreToolUse hook untouched' "$(jqtrue '.hooks.PreToolUse[0].hooks[0].command == "rtk-rewrite"' "$S")"
check 'settings: existing Stop hook kept' "$(jqtrue '[.hooks.Stop[].hooks[].command] | index("say done") != null' "$S")"
for ev in SessionStart Stop SubagentStop; do
    check "settings: exactly one agent-status hook on $ev" \
        "$(jqtrue "[.hooks.$ev[].hooks[] | select(.command | contains(\"heartbeat --from-hook\"))] | length == 1" "$S")"
done
HB='[.hooks.Stop[].hooks[] | select(.command | contains("heartbeat --from-hook"))][0]'
IB='[.hooks.Stop[].hooks[] | select(.command | contains("inbox --from-hook"))]'
check 'settings: hook is async with timeout' "$(jqtrue "$HB | .async == true and .timeout == 30 and .type == \"command\"" "$S")"
check 'settings: hook can never exit non-zero' "$(jqtrue "$HB.command | endswith(\"|| true\")" "$S")"
check 'settings: hook uses the custom config dir' "$(jqtrue "$HB.command | contains(\"AGENT_STATUS_CONFIG_DIR=\")" "$S")"
check 'settings: exactly one inbox hook, on Stop only' "$(jqtrue "($IB | length == 1) and ([.hooks.SessionStart[], .hooks.SubagentStop[] | .hooks[] | select(.command | contains(\"inbox --from-hook\"))] | length == 0)" "$S")"
check 'settings: inbox hook runs in the foreground, short timeout, never fails' "$(jqtrue "$IB[0] | (.async // false) == false and .timeout == 15 and (.command | endswith(\"|| true\"))" "$S")"
[ -f "$S.bak.agent-status" ]; check 'settings: backup written' $?

C="$T/claude/CLAUDE.md"
head -3 "$C" | cmp -s - "$T/CLAUDE.md.orig"; check 'CLAUDE.md: existing content kept at top' $?
[ "$(grep -c 'agent-status:begin' "$C")" = 1 ]; check 'CLAUDE.md: exactly one managed block' $?
IMPORT=$(sed -n 's/^@\(.*agent-status-rules\.md\)$/\1/p' "$C")
[ -f "$IMPORT" ]; check 'CLAUDE.md: import points at the rules file' $? "$IMPORT"
[ "$(wc -l < "$IMPORT")" -le 13 ]; check 'rules file stays short' $?

[ -f "$T/claude/skills/agent-status/SKILL.md" ]; check 'skill link resolves to SKILL.md' $?
head -1 "$T/claude/skills/agent-status/SKILL.md" | grep -qx -- '---'; check 'SKILL.md starts with frontmatter' $?
[ -x "$T/bin/agent-status" ]; check 'PATH link is executable' $?

# Feed each hook event's documented stdin shape to the installed CLI path.
SESSION="install-test-$(date +%s)"
hb() { printf '%s' "$1" | AGENT_STATUS_CONFIG_DIR="$ABS_T/config" "$T/claude/skills/agent-status/bin/agent-status" heartbeat --from-hook; }
last_status() {
    curl -sS -H @scratch/local.header http://127.0.0.1:8080/api/heartbeats |
        jq -r --arg s "$SESSION" '.heartbeats[] | select(.session == $s) | "\(.role)|\(.status)"'
}
OUT=$(hb "{\"session_id\":\"$SESSION\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"/x\"}" 2>&1)
check 'SessionStart hook is silent (stdout would enter context)' "$([ -z "$OUT" ] && echo 0 || echo 1)" "$OUT"
[ "$(last_status)" = 'manager|SessionStart:startup' ]; check 'SessionStart recorded' $? "$(last_status)"
hb "{\"session_id\":\"$SESSION\",\"hook_event_name\":\"SubagentStop\",\"agent_id\":\"def456\",\"agent_type\":\"Explore\",\"stop_hook_active\":false}"
[ "$(last_status)" = 'manager|SubagentStop:Explore' ]; check 'SubagentStop refreshes the parent session row' $? "$(last_status)"
hb "{\"session_id\":\"$SESSION\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false,\"last_assistant_message\":\"done\"}"
[ "$(last_status)" = 'manager|Stop' ]; check 'Stop recorded' $? "$(last_status)"

# Daily report schedule, written to a scratch LaunchAgents folder (launchctl is not called then).
L="$ABS_T/launch"
P="$L/com.agent-status.report.plist"
OUT=$(install --report-at 7pm 2>&1); [ $? -ne 0 ] && printf '%s' "$OUT" | grep -q 'HH:MM'; check 'report: bad time refused' $? "$OUT"
OUT=$(install --report-at 17:30 --launch-agents-dir "$L" 2>&1); check 'report: --report-at installs' $? "$OUT"
[ "$(cat "$T/config/report_at")" = 17:30 ]; check 'report: time saved in the config dir' $?
plutil -lint "$P" >"$T/plutil.txt" 2>&1; check 'report: LaunchAgent plist is valid' $? "$(cat "$T/plutil.txt")"
grep -q '<string>report</string><string>--auto</string>' "$P" && grep -q '<integer>300</integer>' "$P" && grep -q 'AGENT_STATUS_REPORT_CMD' "$P" && grep -q "<string>$ABS_T/config</string>" "$P"
check 'report: runs report --auto every 5 min with claude path and config dir' $?
OUT=$(install --no-report --launch-agents-dir "$L" 2>&1); check 'report: --no-report runs' $? "$OUT"
[ ! -e "$P" ] && [ ! -e "$T/config/report_at" ]; check 'report: --no-report removes the schedule and time' $?
OUT=$(install --report-at 17:30 --launch-agents-dir "$L" 2>&1)

OUT=$(install --uninstall --launch-agents-dir "$L" 2>&1); check 'uninstall runs' $? "$OUT"
[ ! -e "$P" ]; check 'uninstall: report schedule removed' $?
cmp -s "$C" "$T/CLAUDE.md.orig"; check 'uninstall: CLAUDE.md restored exactly' $?
check 'uninstall: no agent-status hooks left' "$(jqtrue '[.. | .command? // empty | select(contains("agent-status"))] | length == 0' "$S")"
check 'uninstall: other hooks kept' "$(jqtrue '.hooks.PreToolUse[0].hooks[0].command == "rtk-rewrite" and .hooks.Stop[0].hooks[0].command == "say done"' "$S")"
[ ! -e "$T/claude/skills/agent-status" ] && [ ! -e "$T/bin/agent-status" ]; check 'uninstall: links removed' $?

mkdir -p "$T/claude/skills/agent-status"
OUT=$(install 2>&1); [ $? -ne 0 ] && printf '%s' "$OUT" | grep -q 'not a symlink'; check 'refuses to replace a real skill directory' $? "$OUT"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
