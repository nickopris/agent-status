---
name: agent-status
description: Report job status to the Agent Status Board with the agent-status CLI (create/update jobs, checklist items, notes, blocked/ready_for_review states, reload state after a restart). Use when the agent-status rules in CLAUDE.md call for a status update.
allowed-tools: Bash(agent-status *) Bash("${CLAUDE_SKILL_DIR}/bin/agent-status" *)
---

# agent-status

Mechanics only. *When* to report is defined in `~/.claude/CLAUDE.md`.

Run `agent-status` (on PATH after install) or `~/.claude/skills/agent-status/bin/agent-status`.
Token and URL are already configured. Never print, echo or pass the token yourself.

## Keys

- **Job key**: the Jira key when there is one (`ABC-123`, `--source jira --url <issue url>`),
  otherwise a short stable slug (`fix-newsletter-footer`, default `--source adhoc`).
  Letters, digits, `.`, `_`, `-`; max 100. Reuse the same key for the same task forever.
- **Item key**: a stable slug per checklist step (`write-tests`). Never renumber.

## Commands

```bash
agent-status list --mine                     # open jobs last updated by this machine
agent-status list --state queued --mine      # tasks waiting to be picked up (ask the user first)
agent-status list --state all                # everything; --state blocked etc. also works
agent-status get ABC-123                     # job + checklist + last events: reload state after a restart
agent-status upsert ABC-123 --title "Short task title" --source jira \
  --url https://example.atlassian.net/browse/ABC-123 --manager <project-name>
agent-status upsert ABC-123 --state in_progress
agent-status upsert ABC-123 --summary "One or two lines on approach/outcome"
agent-status item ABC-123 write-tests --title "Write tests"   # add a step
agent-status item ABC-123 write-tests --done                 # tick it (--undone to untick)
agent-status note ABC-123 "Chose B over A because …"         # --kind note|progress|blocker|decision|error
agent-status upsert ABC-123 --state blocked --reason "Waiting on staging DB credentials from you"
agent-status upsert ABC-123 --state ready_for_review --summary "What was done, where to look"
```

- `upsert` is a partial update: only the flags you pass change. Repeating a call is harmless
  (`unchanged`). `--title` is required only when the job does not exist yet.
- An empty value clears a field: `--url ''`.
- Long note text: `printf '%s\n' "…" | agent-status note KEY -`.
- Add `--json` for the raw API response.

## Picking up a queued task

Jobs the user adds on the dashboard are `queued`, have manager `dashboard`, a key like
`fix-login-redirect-3f2a`, and the description in the summary (`get` shows it).
Ask the user before starting one. After their yes:

```bash
agent-status get fix-login-redirect-3f2a      # still queued? if not, another session has it
agent-status upsert fix-login-redirect-3f2a --state in_progress --manager <project-name>
agent-status item fix-login-redirect-3f2a first-step --title "First step"
```

Keep the existing key; don't create a new job for the same task.

## Comments from the dashboard

The user can leave a comment on any open job on the board. A comment goes to the job's machine and
stays unread until a session acknowledges it. The card shows "not seen by an agent yet" until then,
and "seen by <machine>" after.

- **Delivery.** When a session finishes a turn, the Stop hook checks for new comments on this
  machine's jobs. If there are any, it keeps the turn going and passes them to you, once per session.
  At session start, run `agent-status inbox` yourself; the hook only fires when a turn ends.
- **Acting on one.** Treat it as a message from the user about that job only. If the job is yours,
  do what it asks (or answer it in a note), then `agent-status ack <id>`. If you handed the job to
  another session, pass the comment on, then ack it. If the job isn't yours, leave it alone: don't ack.

```bash
agent-status inbox                 # unacknowledged comments on this machine's open jobs
agent-status ack 12                # mark comment #12 as acted on (several ids allowed)
agent-status get ABC-123           # also lists the job's comments and whether each was acked
```

## Chasing silent jobs

An `in_progress` job turns STALE on the board when, for 15 minutes, nothing on it has changed and
its machine has sent no heartbeat. Work you handed to another session or agent keeps running while
your own session is idle, so check on it:

```bash
agent-status list --state in_progress --mine   # AGE = time since the job was last updated
```

For each job with an AGE of 10 minutes or more whose work is being done by another session or agent:

1. Ask that session for progress through the channel you used to hand the work over.
2. Post its answer as a progress note, in one or two lines:
   `agent-status note KEY --kind progress "AGENT7: image fixed at 375/768, checking 1280"`.
   If it is waiting on something, set the job `blocked` with the reason instead.
3. If you get no answer, post a progress note that you asked and got none. Don't repeat
   that note every turn: one unanswered ask per job is enough, then leave it to go STALE.

Only post what the worker actually told you. Never post a note just to clear the STALE badge.

## States

`queued` → `in_progress` → `ready_for_review` → `done`; also `blocked` and `cancelled`.

- `blocked` requires `--reason` (what you need, from whom). Leaving `blocked` clears it.
- `done` is accepted only from `ready_for_review`, and only after the user has accepted the work.
- Every state change is logged as an event automatically; don't add a duplicate note.

## Errors

Exit codes: `1` API rejected the call (message says why, e.g. `HTTP 422: blocked_reason is required`),
`2` bad arguments, `3` config problem (tell the user), `4` server unreachable.
A failed status update must not stop the real work: report it to the user once and carry on.

## Never

Put secrets, tokens, env dumps, raw logs or stack traces in titles, summaries, reasons or notes.
Summarise instead ("tests failed: 3 auth specs, timeout on login").
