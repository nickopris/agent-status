-- Agent Status Board schema (SQLite). Timestamps are Unix seconds (UTC).
-- Applied by lib.php migrate() when PRAGMA user_version is behind.

CREATE TABLE IF NOT EXISTS jobs (
    id             INTEGER PRIMARY KEY,
    job_key        TEXT    NOT NULL UNIQUE,
    title          TEXT    NOT NULL,
    state          TEXT    NOT NULL DEFAULT 'queued'
                   CHECK (state IN ('queued','in_progress','blocked','ready_for_review','done','cancelled')),
    source         TEXT    NOT NULL DEFAULT 'adhoc' CHECK (source IN ('jira','adhoc')),
    url            TEXT,
    summary        TEXT,
    blocked_reason TEXT,
    machine        TEXT    NOT NULL,
    manager        TEXT,
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL,
    CHECK (state <> 'blocked' OR (blocked_reason IS NOT NULL AND blocked_reason <> '')),
    CHECK (state = 'blocked' OR blocked_reason IS NULL)
);
CREATE INDEX IF NOT EXISTS jobs_state_idx ON jobs (state, updated_at);

CREATE TABLE IF NOT EXISTS checklist_items (
    id         INTEGER PRIMARY KEY,
    job_id     INTEGER NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    item_key   TEXT    NOT NULL,
    title      TEXT    NOT NULL,
    done       INTEGER NOT NULL DEFAULT 0 CHECK (done IN (0, 1)),
    position   INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL,
    UNIQUE (job_id, item_key)
);

CREATE TABLE IF NOT EXISTS events (
    id         INTEGER PRIMARY KEY,
    job_id     INTEGER NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    machine    TEXT    NOT NULL,
    kind       TEXT    NOT NULL CHECK (kind IN ('note','progress','blocker','decision','error')),
    note       TEXT    NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS events_job_idx ON events (job_id, id);

-- Append-only: forbid edits and deletes at the database level.
CREATE TRIGGER IF NOT EXISTS events_no_update BEFORE UPDATE ON events
BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
CREATE TRIGGER IF NOT EXISTS events_no_delete BEFORE DELETE ON events
BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;

CREATE TABLE IF NOT EXISTS heartbeats (
    machine   TEXT    NOT NULL,
    session   TEXT    NOT NULL,
    role      TEXT,
    job_key   TEXT,
    status    TEXT,
    last_seen INTEGER NOT NULL,
    PRIMARY KEY (machine, session)
);
CREATE INDEX IF NOT EXISTS heartbeats_seen_idx ON heartbeats (last_seen);

-- v2: machine tokens created on the admin page. Only a SHA-256 hash is stored; the token
-- itself is shown once when generated. Tokens in config.php keep working alongside these.
CREATE TABLE IF NOT EXISTS api_tokens (
    id           INTEGER PRIMARY KEY,
    machine      TEXT    NOT NULL CHECK (length(machine) BETWEEN 1 AND 50),
    token_hash   TEXT    NOT NULL UNIQUE,
    hint         TEXT    NOT NULL,          -- last 4 characters, to tell tokens apart
    created_at   INTEGER NOT NULL,
    created_by   TEXT,
    last_used_at INTEGER,
    revoked_at   INTEGER
);
CREATE INDEX IF NOT EXISTS api_tokens_machine_idx ON api_tokens (machine);

-- v2: server-side settings (e.g. the generated dashboard form secret).
CREATE TABLE IF NOT EXISTS settings (
    name  TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

-- v3: comments the user adds to a job on the dashboard, for the agent working on it.
-- An agent acknowledges a comment once it has acted on it; acked_by is the machine.
CREATE TABLE IF NOT EXISTS comments (
    id         INTEGER PRIMARY KEY,
    job_id     INTEGER NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    author     TEXT    NOT NULL,
    note       TEXT    NOT NULL,
    created_at INTEGER NOT NULL,
    acked_at   INTEGER,
    acked_by   TEXT,
    CHECK ((acked_at IS NULL) = (acked_by IS NULL))
);
CREATE INDEX IF NOT EXISTS comments_job_idx ON comments (job_id, id);
CREATE INDEX IF NOT EXISTS comments_unacked_idx ON comments (acked_at, job_id);

-- v4: Jira tickets a job works on. The job keeps its own key; it can reference several tickets.
CREATE TABLE IF NOT EXISTS job_jira (
    job_id   INTEGER NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    jira_key TEXT    NOT NULL,
    position INTEGER NOT NULL,
    PRIMARY KEY (job_id, jira_key)
);
CREATE INDEX IF NOT EXISTS job_jira_key_idx ON job_jira (jira_key);

-- v5: daily reports for a PM, written by a machine (agent-status report, using its own Claude
-- login) and uploaded through the API. The dashboard shows the latest one.
CREATE TABLE IF NOT EXISTS reports (
    id           INTEGER PRIMARY KEY,
    report_day   TEXT    NOT NULL,          -- YYYY-MM-DD in display_timezone
    period_start INTEGER NOT NULL,          -- activity covered from this time to created_at
    body         TEXT    NOT NULL,
    machine      TEXT    NOT NULL,
    created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS reports_created_idx ON reports (created_at);
