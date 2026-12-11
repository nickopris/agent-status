# agent-status client

Claude Code integration for the Agent Status Board. Install it on every machine that runs Claude Code sessions. It never contains tokens.

```
skills/agent-status/SKILL.md          skill: mechanics (commands, states, examples)
skills/agent-status/bin/agent-status  CLI (bash 3.2+, curl, jq)
claude/agent-status-rules.md          rules imported into ~/.claude/CLAUDE.md (the WHEN)
install.sh                            idempotent installer / uninstaller
tests/                                CLI and installer tests (need the server's local stack)
```

## Install (each machine)

Either clone the repository and run the installer from its `client/` folder:

```bash
git clone https://github.com/nickopris/agent-status.git ~/agent-status
```

```bash
~/agent-status/client/install.sh --configure
```

or unzip `agent-status-client.zip` into `~` and run `~/agent-status-client/install.sh --configure`.

`--configure` asks for the API base URL (e.g. `https://status.example.com/api`) and this machine's token, generated on the dashboard's admin page. The token is read
without echo into `~/.config/agent-status/token` with mode 600, so it never reaches shell history or argv.
After a `git pull`, run `./install.sh` again (no flags needed). Start a new Claude Code session to pick up changes.

What the installer does:

| Where | Change |
|---|---|
| `~/.claude/skills/agent-status` | symlink to `skills/agent-status` (user-level skill) |
| `~/.local/bin/agent-status` | symlink to the CLI |
| `~/.claude/CLAUDE.md` | appends one marked block containing `@<repo>/claude/agent-status-rules.md`. The rest of the file is untouched. |
| `~/.claude/settings.json` | adds an async `agent-status heartbeat --from-hook` hook to `SessionStart`, `Stop` and `SubagentStop`, and a foreground `agent-status inbox --from-hook` hook to `Stop` (timeout 15 s). Other settings and hooks are kept, and a backup goes to `settings.json.bak.agent-status`. |

The installer refuses to overwrite a real (non-symlink) `~/.claude/skills/agent-status`.
`./install.sh --uninstall` reverses all of it and leaves `~/.config/agent-status` in place.

### Hook behaviour

- Each hook's command ends in `|| true`. If the server is down it never exits 2, because exit 2 from a `Stop` hook would stop Claude from stopping. Errors are appended to `~/.config/agent-status/hook-errors.log`.
- Heartbeats are `async: true`, so a slow server never delays a turn.
- The `Stop` inbox hook runs in the foreground, because only then can it hand comments to Claude. It waits at most 5 s for the board. When there are dashboard comments on this machine's jobs that this session hasn't been shown, it prints `{"decision":"block","reason":…}`, so Claude keeps going and acts on them. Otherwise it prints nothing. Each comment is shown once per session; the ids shown are kept in `~/.config/agent-status/inbox-shown/` (pruned after 7 days).
- `heartbeat` prints nothing on success. A SessionStart hook's stdout would otherwise land in Claude's context.
- The session comes from the hook's `session_id`. The status is the event name, plus the source or agent type when the hook input includes it, e.g. `SessionStart:resume`. Claude Code 2.1.333 sends a plain `SubagentStop`. A subagent stop refreshes its parent session's row.

## CLI

| Command | Purpose |
|---|---|
| `upsert KEY --title T [--state S] [--source jira\|adhoc] [--url U] [--jira ABC-1,ABC-2] [--summary S] [--reason R] [--manager M]` | Create or partially update a job. Repeating the same call changes nothing. `--jira` sets the Jira tickets the job covers (replaces the list; `''` clears). |
| `get KEY [--events N]` | Job, checklist, recent events and dashboard comments (reloads state after a restart). |
| `list [--state open\|all\|STATE] [--mine]` | Jobs with checklist counts. `--mine` shows jobs last updated by this machine. |
| `item KEY ITEM_KEY [--title T] [--done\|--undone] [--position N]` | Create or update a checklist item. |
| `note KEY [--kind note\|progress\|blocker\|decision\|error] TEXT…` | Append an event. `-` reads the text from stdin. |
| `heartbeat [--session ID] [--role R] [--job KEY] [--status S] [--from-hook]` | Liveness ping. Silent on success. |
| `inbox [--from-hook]` | Unacknowledged dashboard comments on this machine's open jobs. |
| `ack COMMENT_ID…` | Mark comments as acted on. |
| `report [--since TIME] [--if-requested\|--auto] [--dry-run] [--model M]` | Writes the daily report for a PM from today's board activity (all machines) with Claude Code, then uploads it to the dashboard. It runs `claude -p --safe-mode --tools ''`, so no tools, hooks or CLAUDE.md, using this machine's Claude login. `--dry-run` prints it without uploading. `--auto` (for the schedule) writes only when the dashboard asked for one, or once each weekday after the report time. |

### Daily report schedule

`./install.sh --report-at 17:00` saves the time to `~/.config/agent-status/report_at` and runs `agent-status report --auto` every 5 minutes: a LaunchAgent on macOS (`~/Library/LaunchAgents/com.agent-status.report.plist`), a crontab line it prints on Linux. Install it on one machine only. Output goes to `~/.config/agent-status/report.log`. `./install.sh --no-report` removes it, and so does `--uninstall`.

`--json` gives the raw API response. `--opt=value` also works, and `--url ''` clears a field.
Config: `AGENT_STATUS_TOKEN` and `AGENT_STATUS_URL` override the files in `~/.config/agent-status/`.
The token file must be mode 600. Plain `http://` is refused except to localhost.
Exit codes: `0` ok, `1` API error, `2` usage, `3` config, `4` network.

## Tests

From the server repo root, with the local Docker stack up:

```bash
bash client/tests/cli-test.sh
```

```bash
bash client/tests/install-test.sh
```

`install-test.sh` installs into `scratch/it/`, never into `~/.claude`.
