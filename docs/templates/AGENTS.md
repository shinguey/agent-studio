# How this workspace works

This folder is the base for work on remote Linux hosts. Scripts, notes, tasks
and results live here. The work itself runs on the hosts over SSH. Keep this
file short and true; the agent reads it at every turn.

## Layout

- `scripts/` - analysis and helper scripts. Run them on a host with
  `ssh_run_script` (it copies, checks, runs and removes them), never by
  copying them there by hand.
- `results/<host>/<YYYY-MM-DD>/` - what comes back from the hosts
  (`ssh_download`). Keep the host's file names. Large raw data stays on the
  host: download what you need to read or keep.
- `notes/` - what we learned: findings, host quirks, commands that worked.
  One file per topic; update it instead of starting a new one.
- `tasks/open.md` - the tasks to do, one `- ` line each, newest last.
- `tasks/done.md` - finished tasks: the line moved here with the date and the
  outcome in a few words (counts, file names, what changed).

## Hosts

The hosts are set up in Agent Studio's SSH panel, by name. Each one has a
folder where commands start. Describe here what is on each one:

- `lab1` - (what it is, where the data is, what runs there)
- `lab2` - (...)

## Python

Each place has its own Python; use these, never a bare `python`:

- here (local): `.venv\Scripts\python.exe` (or `.venv/bin/python`)
- `lab1`: the Python set for it in the SSH panel (the ssh tool's host list
  shows it), e.g. `/opt/venvs/analysis/bin/python`
- `lab2`: ...

- Exploring data: the `python` tool (here, or with `host`). Its variables
  stay between calls: load a big file once into a variable, then ask many
  questions of it in the following calls; do not load it again. `reset`
  starts afresh; `session` keeps two datasets apart.
- A script of `scripts/`: `ssh_run_script` (a `.py` runs with the host's
  Python by itself). Locally: `bash` with the local Python.
- A short snippet on a host: `ssh` with a heredoc, so quotes need no care:

  ```
  /opt/venvs/analysis/bin/python - <<'EOF'
  import pandas as pd
  print(pd.read_csv("app.csv").describe())
  EOF
  ```
- A snippet worth keeping: save it in `scripts/` instead, and run it from there.
- Missing package: say so and ask; do not `pip install` into a shared venv
  unless the task says so.

## How to work

- Look before acting: `list_dir`, `glob` and `grep` with `host` to find
  things, `read_file` with `host` and `lines` to read part of a big file.
- Prefer `grep` with `host` over downloading a log to search it.
- Long jobs: `timeout_minutes` on `ssh` or `ssh_run_script` (up to 60). For
  longer ones, start them with `nohup ... &` and check on them later.
- Archives: `tar czf name-YYYY-MM-DD.tgz ...` on the host, then download the
  archive.
- After a task: update `tasks/`, and add to `notes/` what will help next time.
- Do not delete data on a host unless the task says so.

## Notes across chats

- Facts the whole team needs go in this file (it is in the repository).
  The agent's own memory (the memory tool) is for this server only: what
  the user prefers, and facts about the project that no file records.
- When a note contradicts this file, this file wins: fix or remove the note.
