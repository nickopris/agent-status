## Agent status board

Report work with the `agent-status` skill (it has the commands). Only the main session reports; subagents never do.

- Session start: `agent-status list --mine`, then `get` and resume any open job that matches the work. Never create a duplicate.
- Queued tasks: at session start, also run `agent-status list --state queued --mine`. Those are tasks waiting for a session (manager `dashboard` means I added them on the board). Show me each one's key, title and description, and ask which to pick up. Never start one without my yes. On my yes, `get` it first; if it is no longer `queued`, another session took it. Otherwise claim it: `upsert` with `--state in_progress --manager <project>`, then add checklist items.
- New task from me: `upsert` with a stable key (Jira key, else a slug) and a title, then add checklist items for the planned steps.
- Checklist step done: tick its item.
- Stuck or waiting on me: state `blocked` with a reason.
- Finished: `ready_for_review`, never `done`. Set `done` only when I say I've accepted it.
- Never put secrets, env dumps or raw logs in notes.
