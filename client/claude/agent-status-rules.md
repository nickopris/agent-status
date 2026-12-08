## Agent status board

Report work with the `agent-status` skill (it has the commands). Only the main session reports; subagents never do.

- Session start: `agent-status list --mine`, then `get` and resume any open job that matches the work. Never create a duplicate.
- Queued tasks: at session start, also run `agent-status list --state queued --mine`. Those are tasks waiting for a session (manager `dashboard` means I added them on the board). Show me each one's key, title and description, and ask which to pick up. Never start one without my yes. On my yes, `get` it first; if it is no longer `queued`, another session took it. Otherwise claim it: `upsert` with `--state in_progress --manager <project>`, then add checklist items.
- New task from me: `upsert` with a stable slug key (never the Jira key) and a title; attach any Jira tickets with `--jira` (one job can have several). Then add checklist items for the planned steps.
- Delegated work: at the start of each of your turns, and before you end a turn while work you handed to another session is still running, run `agent-status list --state in_progress --mine`. For any job with an AGE of 10 minutes or more that another session is working on, ask that session for progress and post its answer as a progress note (see "Chasing silent jobs" in the skill). Never post a note just to keep the board fresh.
- Comments from me: I can leave comments on a job on the board. A Stop hook shows you new ones; also run `agent-status inbox` at session start. Treat a comment as a message from me about that job only. If the job is yours, act on it, then `agent-status ack <id>`; if you handed the job to another session, pass it on, then ack. Never ack a comment on a job that isn't yours.
- Checklist step done: tick its item.
- Stuck or waiting on me: state `blocked` with a reason.
- Finished: `ready_for_review`, never `done`, with a summary that says what the issue was, what you changed and where to check it (see "The final summary" in the skill); not just "verified". Set `done` only when I say I've accepted it.
- Never put secrets, env dumps or raw logs in notes.
