#!/usr/bin/env bash
# Installs (or removes) the agent-status Claude Code integration for the current user.
# Idempotent: run it again after every `git pull`.
#
#   ./install.sh                 install / update
#   ./install.sh --uninstall     remove skill link, CLAUDE.md import, hooks and PATH link
#   ./install.sh --configure     also prompt for the API URL and token
#   ./install.sh --report-at 17:00   write the daily PM report on weekdays after 17:00 (and when
#                                asked on the dashboard), checking every 5 minutes. One machine only.
#   ./install.sh --no-report     remove that schedule
#
# Testing overrides: --claude-dir DIR  --config-dir DIR  --bin-dir DIR  --launch-agents-dir DIR
set -euo pipefail

REPO=$(cd "$(dirname "$0")" && pwd -P)
CLAUDE_DIR="$HOME/.claude"
CONFIG_DIR="$HOME/.config/agent-status"
BIN_DIR="$HOME/.local/bin"
MODE=install
CONFIGURE=0
REPORT_AT=''          # HH:MM: install the report schedule; 'off': remove it
LAUNCH_DIR="$HOME/Library/LaunchAgents"
LAUNCH_DIR_SET=0      # tests point it elsewhere; then launchctl is not called
REPORT_LABEL=com.agent-status.report

BEGIN_MARK='<!-- agent-status:begin (managed by agent-status install.sh) -->'
END_MARK='<!-- agent-status:end -->'
HOOK_TAG="/skills/agent-status/bin/agent-status' "   # matches every hook command we write (heartbeat and inbox)

die() { printf 'install: %s\n' "$*" >&2; exit 1; }
say() { printf '  %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case $1 in
        --uninstall)  MODE=uninstall; shift ;;
        --configure)  CONFIGURE=1; shift ;;
        --claude-dir) [ $# -ge 2 ] || die "--claude-dir needs a value"; CLAUDE_DIR=$2; shift 2 ;;
        --config-dir) [ $# -ge 2 ] || die "--config-dir needs a value"; CONFIG_DIR=$2; shift 2 ;;
        --bin-dir)    [ $# -ge 2 ] || die "--bin-dir needs a value"; BIN_DIR=$2; shift 2 ;;
        --report-at)  [ $# -ge 2 ] || die "--report-at needs a time (HH:MM)"; REPORT_AT=$2; shift 2
                      [[ $REPORT_AT =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--report-at must be HH:MM (24-hour), e.g. 17:00" ;;
        --no-report)  REPORT_AT=off; shift ;;
        --launch-agents-dir) [ $# -ge 2 ] || die "--launch-agents-dir needs a value"; LAUNCH_DIR=$2; LAUNCH_DIR_SET=1; shift 2 ;;
        -h | --help)  sed -n '2,13p' "$0"; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
done

[ -n "$(type -P jq || true)" ] || die "jq is required"
[ -n "$(type -P curl || true)" ] || die "curl is required"
for p in "$REPO" "$CLAUDE_DIR" "$CONFIG_DIR"; do
    case $p in
        *[[:space:]\'\"\\]*) die "path must not contain spaces, quotes or backslashes (used in @imports and hook commands): $p" ;;
    esac
done

mkdir -p "$CLAUDE_DIR"
CLAUDE_DIR=$(cd "$CLAUDE_DIR" && pwd -P)
SKILL_SRC="$REPO/skills/agent-status"
SKILL_LINK="$CLAUDE_DIR/skills/agent-status"
CLI="$SKILL_LINK/bin/agent-status"
RULES="$REPO/claude/agent-status-rules.md"
CLAUDE_MD="$CLAUDE_DIR/CLAUDE.md"
SETTINGS="$CLAUDE_DIR/settings.json"
BIN_LINK="$BIN_DIR/agent-status"

# ---------------------------------------------------------------- symlinks

# link TARGET LINK — creates/refreshes LINK, refusing to replace anything that isn't our symlink.
link() {
    local target=$1 linkpath=$2
    if [ -L "$linkpath" ]; then
        rm "$linkpath"
    elif [ -e "$linkpath" ]; then
        die "$linkpath exists and is not a symlink; move it away first"
    fi
    mkdir -p "$(dirname "$linkpath")"
    ln -s "$target" "$linkpath"
    say "linked $linkpath -> $target"
}

unlink_ours() { # LINK EXPECTED_TARGET
    if [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]; then
        rm "$1"
        say "removed $1"
    fi
}

# ---------------------------------------------------------------- CLAUDE.md block

file_mode() {
    case "$(uname -s)" in
        Darwin | *BSD) stat -f %Lp "$1" ;;
        *) stat -c %a "$1" ;;
    esac
}

# Rewrites CLAUDE.md without the managed block (trailing blank lines trimmed), then appends a
# fresh block when asked. Everything outside the markers is left untouched.
rewrite_claude_md() { # with_block(0/1)
    local tmp
    tmp=$(mktemp "$CLAUDE_DIR/.CLAUDE.md.XXXXXX")
    if [ -f "$CLAUDE_MD" ]; then
        awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
            $0 == b { skip = 1; next }
            $0 == e { skip = 0; next }
            skip { next }
            { lines[++n] = $0; if ($0 ~ /[^[:space:]]/) last = n }
            END { for (i = 1; i <= last; i++) print lines[i] }
        ' "$CLAUDE_MD" > "$tmp"
        chmod "$(file_mode "$CLAUDE_MD")" "$tmp"
    fi
    if [ "$1" -eq 1 ]; then
        if [ -s "$tmp" ]; then printf '\n' >> "$tmp"; fi
        printf '%s\n@%s\n%s\n' "$BEGIN_MARK" "$RULES" "$END_MARK" >> "$tmp"
    fi
    mv "$tmp" "$CLAUDE_MD"
}

# ---------------------------------------------------------------- settings.json hooks

hook_command() { # subcommand
    local env=''
    [ "$CONFIG_DIR" = "$HOME/.config/agent-status" ] || env="AGENT_STATUS_CONFIG_DIR='$CONFIG_DIR' "
    # Never let a failure block Claude: exit 2 from a Stop hook would stop Claude from stopping.
    printf "%s'%s' %s --from-hook 2>>'%s/hook-errors.log' || true" "$env" "$CLI" "$1" "$CONFIG_DIR"
}

rewrite_settings() { # with_hooks(0/1)
    local current tmp cmd inbox
    if [ -f "$SETTINGS" ]; then
        current=$(cat "$SETTINGS")
        [ -n "$(tr -d '[:space:]' <<<"$current")" ] || current='{}'
        jq -e 'type == "object"' <<<"$current" | grep -q true || die "$SETTINGS is not a JSON object; fix it first"
        cp -p "$SETTINGS" "$SETTINGS.bak.agent-status"
    else
        current='{}'
    fi
    cmd=$(hook_command heartbeat)
    inbox=$(hook_command inbox)
    tmp=$(mktemp "$CLAUDE_DIR/.settings.json.XXXXXX")
    # Heartbeats run in the background. The Stop inbox check runs in the foreground, because only a
    # foreground Stop hook can hand dashboard comments to Claude before the turn ends.
    jq --arg tag "$HOOK_TAG" --arg cmd "$cmd" --arg inbox "$inbox" --argjson add "$1" '
        def ours: (.hooks // []) | any(.command? // "" | contains($tag));
        def strip: map(select(ours | not));
        .hooks = (.hooks // {})
        | .hooks |= with_entries(.value |= strip)
        | if $add == 1 then
            reduce ("SessionStart", "Stop", "SubagentStop") as $ev (.;
              .hooks[$ev] = ((.hooks[$ev] // []) + [{hooks: [{type: "command", command: $cmd, async: true, timeout: 30}]}]))
            | .hooks.Stop += [{hooks: [{type: "command", command: $inbox, timeout: 15}]}]
          else . end
        | .hooks |= with_entries(select(.value | length > 0))
        | if (.hooks | length) == 0 then del(.hooks) else . end
    ' <<<"$current" > "$tmp"
    if [ -f "$SETTINGS" ]; then chmod "$(file_mode "$SETTINGS")" "$tmp"; fi
    mv "$tmp" "$SETTINGS"
}

# ---------------------------------------------------------------- configure

configure() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    local url token tries=0
    while :; do
        read -r -p "  API base URL (e.g. https://status.example.com/api, blank to keep current): " url \
            || die "no input for the API base URL"
        url=${url//[[:space:]]/}
        url=${url%/}
        case $url in
            */dashboard | */dashboard/*)
                say "That is the dashboard address, which is behind the browser password. The API sits beside it: try ${url%%/dashboard*}/api"
                tries=$((tries + 1))
                [ "$tries" -lt 3 ] || die "API base URL still points at the dashboard"
                ;;
            *) break ;;
        esac
    done
    [ -z "$url" ] || printf '%s\n' "$url" > "$CONFIG_DIR/url"
    read -r -s -p "  Token (input hidden, blank to keep current): " token
    printf '\n'
    if [ -n "$token" ]; then
        ( umask 077; printf '%s\n' "$token" > "$CONFIG_DIR/token" )
        chmod 600 "$CONFIG_DIR/token"
    fi
}

# ---------------------------------------------------------------- daily report schedule

xml_escape() { local s=${1//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}; printf '%s' "$s"; }

remove_report_schedule() {
    local plist="$LAUNCH_DIR/$REPORT_LABEL.plist"
    [ -f "$plist" ] || return 0
    [ "$LAUNCH_DIR_SET" -eq 1 ] || launchctl bootout "gui/$(id -u)" "$plist" 2>>"$CONFIG_DIR/report.log" || true
    rm "$plist"
    say "removed the daily report schedule ($plist)"
}

# Every 5 minutes: agent-status report --auto (writes the report after the time, or when asked).
install_report_schedule() {
    local claude path plist env='' d
    claude=$(type -P claude || true)
    [ -n "$claude" ] || die "--report-at needs Claude Code (claude) on PATH; it writes the report"
    printf '%s\n' "$REPORT_AT" > "$CONFIG_DIR/report_at"
    path=/usr/bin:/bin:/usr/sbin:/sbin
    for d in "$(dirname "$claude")" "$(dirname "$(type -P jq)")" "$(dirname "$(type -P curl)")"; do
        case ":$path:" in *":$d:"*) ;; *) path="$d:$path" ;; esac
    done
    if [ "$(uname -s)" != Darwin ]; then
        say "daily report at $REPORT_AT: add this line with crontab -e:"
        [ "$CONFIG_DIR" = "$HOME/.config/agent-status" ] || env="AGENT_STATUS_CONFIG_DIR=$CONFIG_DIR "
        say "*/5 * * * * PATH=$path AGENT_STATUS_REPORT_CMD=$claude $env$CLI report --auto 2>>$CONFIG_DIR/report.log"
        return
    fi
    mkdir -p "$LAUNCH_DIR"
    plist="$LAUNCH_DIR/$REPORT_LABEL.plist"
    [ "$CONFIG_DIR" = "$HOME/.config/agent-status" ] || env="<key>AGENT_STATUS_CONFIG_DIR</key><string>$(xml_escape "$CONFIG_DIR")</string>"
    [ "$LAUNCH_DIR_SET" -eq 1 ] || [ ! -f "$plist" ] || launchctl bootout "gui/$(id -u)" "$plist" 2>>"$CONFIG_DIR/report.log" || true
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$REPORT_LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$(xml_escape "$CLI")</string><string>report</string><string>--auto</string></array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$(xml_escape "$path")</string><key>AGENT_STATUS_REPORT_CMD</key><string>$(xml_escape "$claude")</string>$env</dict>
  <key>StartInterval</key><integer>300</integer>
  <key>StandardErrorPath</key><string>$(xml_escape "$CONFIG_DIR/report.log")</string>
  <key>StandardOutPath</key><string>$(xml_escape "$CONFIG_DIR/report.log")</string>
</dict>
</plist>
PLIST
    [ "$LAUNCH_DIR_SET" -eq 1 ] || launchctl bootstrap "gui/$(id -u)" "$plist"
    say "daily report: weekdays after $REPORT_AT and when asked on the dashboard (checks every 5 min; log: $CONFIG_DIR/report.log)"
}

# ---------------------------------------------------------------- main

if [ "$MODE" = uninstall ]; then
    echo "Removing agent-status integration from $CLAUDE_DIR"
    unlink_ours "$SKILL_LINK" "$SKILL_SRC"
    unlink_ours "$BIN_LINK" "$SKILL_SRC/bin/agent-status"
    [ -f "$CLAUDE_MD" ] && rewrite_claude_md 0 && say "removed import from $CLAUDE_MD"
    [ -f "$SETTINGS" ] && rewrite_settings 0 && say "removed hooks from $SETTINGS"
    remove_report_schedule
    say "left $CONFIG_DIR (token/url) in place"
    exit 0
fi

echo "Installing agent-status integration into $CLAUDE_DIR"
chmod 755 "$SKILL_SRC/bin/agent-status"
link "$SKILL_SRC" "$SKILL_LINK"
link "$SKILL_SRC/bin/agent-status" "$BIN_LINK"
rewrite_claude_md 1 && say "CLAUDE.md imports $RULES"
rewrite_settings 1 && say "hooks: heartbeat on SessionStart, Stop, SubagentStop (async); comment inbox on Stop, in $SETTINGS"
mkdir -p "$CONFIG_DIR" && chmod 700 "$CONFIG_DIR"

[ "$CONFIGURE" -eq 0 ] || configure
case $REPORT_AT in
    '')  ;;
    off) remove_report_schedule; rm -f "$CONFIG_DIR/report_at" ;;
    *)   install_report_schedule ;;
esac

case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) say "note: $BIN_DIR is not on PATH; the skill falls back to $CLI" ;;
esac
if [ -f "$CONFIG_DIR/token" ] && [ -f "$CONFIG_DIR/url" ]; then
    if AGENT_STATUS_CONFIG_DIR="$CONFIG_DIR" "$CLI" list --mine --json | jq -r '"  connected as machine: \(.machine)"'; then :; else
        say "warning: connection check failed (see message above)"
    fi
else
    say "not configured yet: run ./install.sh --configure (needs the URL and this machine's token)"
fi
echo "Done. Start a new Claude Code session to load the skill, rules and hooks."
