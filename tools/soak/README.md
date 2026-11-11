# Soak test

Keeps a real `agent_server` busy for hours, with no real API and no tokens spent, and shows whether
memory grows. It found four bugs that no unit test had: see "What it has found".

## Pieces

| File | What it does |
|---|---|
| `fake_api.py` | Stands in for the Anthropic and Tavily APIs: rounds of every tool, background tasks, watches and their checks, some faults. `/stats` counts results per tool. |
| `drive.py` | The load: chats that are deleted again and again, one chat that is kept, the Files page's routes, clients that connect and leave. |
| `sample.py` | Every minute: memory, threads and handles of the hub, worker, children, fts, app. |
| `leakdiff.py` | Reads the census of a `-Dleak-check=true` build: which call stacks kept growing. |
| `pipe_deadlock.py` | Regression test: fills both pipes between the hub and a worker. A broken build freezes in seconds. |
| `image_live.py` | `read_file` on an image with real models: does each see it, and does a corrupt image leave the chat working? **Spends real tokens** (little); the others do not. |
| `edit_live.py` | `edit_file` with real models: is the schema accepted, and does the file end up right? **Spends real tokens** (little). |
| `plan_live.py` | Plan mode and `todo_write` with real models: nothing changes while planning, the plan is presented, the change happens once approved. **Spends real tokens** (little). |
| `skill_live.py` | Skills with real models: is the tool accepted, does the model load a skill that matches, and follow `/name`? **Spends real tokens** (little). |
| `subagent_live.py` | Follow-ups to subagents with real models: does one remember its work when asked more, and does the parent hear from one that ran on its own? **Spends real tokens** (little). |
| `mcp_live.py` | MCP tools when needed, with real models and `mcp_echo`: does the model search, is what it finds accepted, does the call work, and how much smaller are its requests? **Spends real tokens** (little). |
| `models_live.py` | models.json through a gateway (OpenRouter): each API style, a key by `key_env` and by headers written out; for each model `agentctl models test` and a real prompt with tools. `--effort LEVEL` for the test. Needs `OPENROUTER_API_KEY`. **Spends real tokens** (a few cents). |
| `hooks_live.py` | Hooks with real models: a prompt hook's rule, a pre_tool hook refusing `rm -rf`, a post_tool lint, and a stop hook running a check the model cannot see, which must send it back once (fail, then pass). `hooks_live.py BIN_DIR MODEL...`. **Spends real tokens** (a few cents). |
| `memory_live.py` | Memory across chats with real models: a preference and a fact the repo does not record, the preference corrected; a new chat must know both without reading files, no note may repeat the README, none saved twice, at most 4 notes. Then a third chat must find a ticket number that only an earlier chat has (search_chats), and `/memory review` in a fourth must remove or fix a wrong note planted as the user and keep the real ones. `memory_live.py BIN_DIR MODEL...`. **Spends real tokens** (a few cents). |
| `long_output.py` | A command prints 1 GB on a real server: what the model read, the file and its limit, the worker's memory, the file gone with the chat. Needs psutil. |

## How to run it

1. Build scratch copies, leak-check and normal, never over a running copy (Windows keeps the `.exe`
   locked):
   `zig build -Dleak-check=true -p <scratch>/out_lk` and `zig build -p <scratch>/out_plain`.
2. Start `fake_api.py`, then the server with `ANTHROPIC_API_KEY=fake-key` and
   `ANTHROPIC_BASE_URL=http://127.0.0.1:<port>` (the same for `TAVILY_*`), `AGENT_MAX_CALLS=200`, and
   with a leak-check build `AGENT_LEAK_DIR=<dir>`. Use a data folder of its own.
3. `agentctl perm-mode auto_all`, `create-workspace soak <folder>`, and any ssh and fts hosts, then
   `drive.py --port P --ctl agentctl --out DIR --seconds N --file-hosts ...` and `sample.py`.
4. At the end: delete the kept chat, wait a few minutes idle, write a new number to `DIR/symbolize`,
   wait, then `touch DIR/quit`. The leak-check server writes `exit-<pid>-0.txt` and ends.
5. `leakdiff.py DIR`. Set `AGENT_LEAK_CANARY=1` on fts: it leaks on purpose, and the report must name
   `canaryLeak`, or the method is not working.

## Reading the results

- The debug allocator's report at exit cannot see growth during a run, nor what sits in an arena until
  the arena is freed. Use the census for that: a leak lifts the floor of a call stack over the whole
  run, while arenas rise and fall.
- A single block that jumps in steps ("1 live of 145 made") is a buffer kept at its largest size, not a
  leak. It is still memory: see the open items.
- Hub memory follows the size of the log times the clients that ask for all of it. Compare runs of
  similar traffic only.
- Check that the load is still running before trusting a flat line: a frozen server has flat memory.
  Look at rounds, and the time of the last write to `events.jsonl`.
- Windows private bytes include committed thread stacks: compare with the working set, or Linux RSS.

## What it has found

- **Deadlock between the hub and a worker** (2026-11-09): each wrote to the other with its lock held and
  both pipes full. Seen after 48 min of load on Linux, and at once at a restart on Windows, when the whole
  log goes down the pipe.
- **Clients locked out** once the log passed 64 MB: asking for the whole log counted as being "too slow".
- **A worker acting on a half-loaded state** after a restart: watches started in chats only half replayed,
  and the worker and hub then disagreed about that chat for good.
- **Two servers on one data folder**: on Windows a second server also listens on the same port, with the
  same log open. A folder now takes one server (`<data>/lock`).

## Traps in the harness itself

- After stopping a run, make sure its script is gone: its closing steps otherwise quit the next server.
- Kill by process ID, or by exact arguments: a match on command-line text also finds your own shell.
- With `MSYS_NO_PATHCONV=1` exported, give Python a `cygpath -m` path.
- A message that says a step happened is not proof: check for the new process ID.
