# Agent Status Board

A self-hosted status board for Claude Code manager sessions running on one or more machines.
Managers push job status to a small PHP + SQLite JSON API. You read it on the dashboard, where you can also add queued jobs for the agents and accept finished work.
Liveness comes from Claude Code hooks that send heartbeats.

Runs on any PHP 8.1+ server with `pdo_sqlite`. No database server, framework or build step. See [deploy/DEPLOY.md](deploy/DEPLOY.md).

## Layout

```
public/                  web root
  .htaccess              /api/* routing, HTTPS redirect, security headers (Apache)
  api.php                JSON API router
  dashboard/             board (index.php), machines & tokens page (admin.php), style.css, copy.js, favicons
private/                 never served (outside the web root, or denied by its own .htaccess)
  lib.php                DB, validation, all endpoint logic
  schema.sql             SQLite schema (applied automatically via PRAGMA user_version)
  config.example.php     template; config.php is the real one (gitignored)
  data/                  SQLite database (WAL)
client/                  CLI, Claude Code skill, CLAUDE.md rules, installer
deploy/                  release build, deploy guide, helper scripts
docker/, Dockerfile, docker-compose.yml   local Apache + PHP stack
tests/                   API smoke suite, dashboard and admin tests, routing unit test, demo seed
```

## API

All endpoints are JSON and require `X-Agent-Token`. The machine name is taken from the token, never from the request body.

| Method & path | Purpose |
|---|---|
| `PUT /jobs/{key}` | Upsert (partial, idempotent; `title` required on create). `jira`: list of Jira keys the job covers, replaces the list (`[]` clears) |
| `GET /jobs?state=open\|all\|<state>&mine=1` | List with checklist done/total |
| `GET /jobs/{key}?events=N` | Job, checklist, recent events and dashboard comments |
| `PUT /jobs/{key}/items/{item_key}` | Upsert checklist item (`title`, `done`, `position`) |
| `POST /jobs/{key}/events` | Append a note (`kind`: note, progress, blocker, decision, error) |
| `POST /heartbeat` | Upsert by machine + session |
| `GET /heartbeats` | List with age in seconds |
| `GET /inbox` | Unacknowledged dashboard comments on open jobs whose machine is the caller's |
| `POST /comments/{id}/ack` | Mark a comment as acted on (idempotent; the first machine to ack is kept) |
| `GET /report/activity?since=` | What a daily report covers: jobs updated or noted since then (default: midnight in `display_timezone`) plus every job in progress or blocked, with checklist and notes |
| `GET /reports/latest` | Latest daily report, and whether the dashboard asked for a new one |
| `POST /reports` | Store a daily report (`body`, optional `since`); clears a pending request |

States are `queued`, `in_progress`, `blocked`, `ready_for_review`, `done` and `cancelled`.
- `blocked` needs a `blocked_reason`; leaving `blocked` clears it.
- `done` is accepted only from `ready_for_review`.
- Every state change is logged as an event, and events are append-only (enforced by database triggers).

## Dashboard

Server-rendered, behind web-server basic auth. Jobs are ordered blocked first, then ready_for_review, in_progress and queued. An in-progress job is flagged **STALE** when, for `stale_after_seconds` (900 by default), nothing on the job has changed and its machine has sent no heartbeat. Any note, checklist tick or state change keeps it alive, so a manager can keep delegated work fresh by posting progress. The page refreshes every 60 seconds and shows times in `display_timezone`.

- **Machines** (top bar) lists machines that have sent a heartbeat. A configured but never-connected machine stays hidden.
- **New job** opens a form with title, description and machine. The job is created as `queued` with manager `dashboard`. Agents list queued jobs for their machine at session start and ask you before picking one up (see the client rules).
- **Cards** other than blocked ones are collapsed to a fixed height; click to open. Every card shows its job key, which copies on click, so you can name the job to an agent. Each Jira ticket the job covers gets a chip: **JIRA** opens the issue, and the ID copies the issue URL (`copy.js`, the page's only script). Links use `jira_browse_url` from the config, or the base of any job URL that is a Jira issue link. The footer shows how long the job has taken (hourglass: open jobs count to now, finished ones to their last update) and when it was last updated (clock); a speech bubble counts unseen comments. Only the **JIRA** label links to the issue.
- **Report** (top bar) opens the latest daily report for your PM, with **Copy report**. A machine writes it: `agent-status report` reads today's activity from the API, has Claude Code (`claude -p`, the machine's own login, no tools, no hooks) turn it into a plain-text update, and uploads it. The server needs no API key. **Ask for a new report** flags a request; the machine with the report schedule (`install.sh --report-at 17:00`) picks it up within 5 minutes and also writes one each weekday after that time. The page keeps refreshing while the popup is open, so the new report appears on its own.
- The status filter chips are the last row of the sticky top bar, so they stay in view while you scroll.
- **Search** (`?q=`) matches any text on a card: key, title, description, blocked reason, manager, machine, URL, checklist items and every note, including done and cancelled jobs.
- **✓ Mark done** on a Ready for review card moves the job to `done` and records who accepted it. Telling the agent still works too.
- **+ Comment for the agent** on an open card sends a message about that job to the agent working on it (auto-refresh pauses while you type). The comment goes to the job's machine. A Stop hook hands it to a session there when that session next finishes a turn, and the agent acknowledges it once it has acted on it. The card shows "not seen by an agent yet" until then, then "✓ seen by <machine>". A collapsed card shows how many comments are unseen ("1 unseen"). Comments don't change the job's updated time, so they never hide a STALE job.
- **Closed jobs** show their checklist progress; expand a row for its summary, checklist and notes.

Because the browser sends the basic-auth login with any request, every dashboard POST must be same-origin (`Sec-Fetch-Site` or `Origin`) and carry a signed form token. The signing key is `dashboard_form_secret` if set, otherwise a random secret generated once and stored in the database.

## Machine tokens

Generate tokens on **Machines → Manage machines & tokens** (`dashboard/admin.php`). Each token (`ags-` + 64 hex) is shown once; only its SHA-256 hash is stored, with the last four characters as a hint. Revoking takes effect immediately.
Tokens listed in `config.php` (`token => machine`) still work, for setups that prefer config files.

## Local development

```bash
cp private/config.example.php private/config.php
```

Set `require_https => false` and two test tokens in `private/config.php`, and `DASHBOARD_USER` / `DASHBOARD_PASS` in `.env`. Then:

```bash
docker compose up -d --build
```

- API at `http://127.0.0.1:8080/api`, dashboard at `http://127.0.0.1:8080/dashboard/`.
- After changing `.env`, recreate the container with `docker compose up -d --force-recreate`.
- The tests read tokens from `scratch/local.header` and `scratch/cloud.header` (one `X-Agent-Token: <token>` line each, two different machines).
- `bash tests/seed-demo.sh` fills in demo jobs. DEMO-204 turns STALE 15 minutes later on purpose, because only the local machine sends heartbeats.
- `docker compose down -v` wipes the local database.

## Tests

With the local stack running:

```bash
bash tests/api-smoke.sh
```

```bash
php tests/request-path-test.php
```

```bash
bash tests/dashboard-form-test.sh
```

```bash
bash tests/admin-test.sh
```

```bash
bash client/tests/cli-test.sh
```

```bash
bash client/tests/install-test.sh
```

Expected results:
- API smoke suite: 64 checks (63 against a deployed site, where it does not store a test report). Leaves one `SMOKE-*` job behind.
- `request_path` routing (PATH_INFO and REQUEST_URI fallback): 10 checks
- dashboard: New job, Mark done, search, card details, Jira chips, comments and the report popup: 87 checks. Leaves a few `*-test-*` jobs and test reports behind.
- admin: token generation, API auth, revoke, closed-job details: 29 checks
- CLI under macOS `/bin/bash` 3.2, with a fake `claude` for reports: 82 checks
- installer, using a scratch Claude home and LaunchAgents folder: 44 checks

The smoke suite can also run against a deployed site:

```bash
bash tests/api-smoke.sh https://status.example.com/api scratch/live/local.header scratch/live/cloud.header
```

## Deploy helpers

| Script | Does |
|---|---|
| `deploy/build-zips.sh` | Builds `dist/agent-status-server.zip` and `dist/agent-status-client.zip` from an allow-list. Refuses if anything secret-shaped is staged. |
| `deploy/make-live-config.sh` | Optional: generates a production `config.php` with two config tokens into `scratch/live/`. Not needed if you use the admin page. |
| `deploy/make-htpasswd.sh` | Builds the dashboard `.htpasswd` line (apr1) from the `.env` password into `scratch/live/htpasswd`. |
| `deploy/check-auth.sh <url>` | Tries the `.env` dashboard login against a URL without exposing the password. |

## Clients (Claude Code integration)

See [client/README.md](client/README.md). On each machine, clone this repository and run the installer:

```bash
git clone https://github.com/nickopris/agent-status.git ~/agent-status
```

```bash
~/agent-status/client/install.sh --configure
```

or unzip `dist/agent-status-client.zip` into `~` and run `~/agent-status-client/install.sh --configure`.

It installs the `agent-status` skill, imports the rules into `~/.claude/CLAUDE.md`, adds async heartbeat hooks for `SessionStart`, `Stop` and `SubagentStop`, and adds a `Stop` hook that hands dashboard comments to the session.

On one machine, add the daily report schedule. On macOS this is a LaunchAgent that runs `agent-status report --auto` every 5 minutes; on Linux the installer prints the crontab line:

```bash
~/agent-status/client/install.sh --report-at 17:00
```

`--no-report` removes it. Its output goes to `~/.config/agent-status/report.log`.

## Secrets (all gitignored, never in a zip)

| File | Holds |
|---|---|
| `.env` | Dashboard basic-auth login (local stack and `make-htpasswd.sh`) |
| `private/config.php` | Server config, including any config tokens |
| `private/data/` | The database, including token hashes and the form secret |
| `scratch/` | Test header files, generated configs, tokens and htpasswd lines |
