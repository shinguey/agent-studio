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
