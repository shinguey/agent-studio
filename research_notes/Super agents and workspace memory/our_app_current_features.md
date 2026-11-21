# Agent Studio (D:\code\somezigGUI): current features for super agents and long-term memory

Survey date 2026-11-22, HEAD 368a96c. Read-only code survey. Sources are repository files with line numbers (paths relative to D:\code\somezigGUI unless absolute). Line numbers are as of HEAD 368a96c.

Architecture in one line: a hub process (event log, admin API, approvals, master agent, API keys) plus one worker subprocess per workspace (agent loops, subagents, tools, MCP). The UI (Raven, src/agent) and `agentctl` are clients over WebSocket. Providers: Anthropic, OpenAI (Chat Completions + Responses), Gemini, DeepSeek, and custom models.json endpoints. — [agent-server-plan.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\agent-server-plan.md) lines 11-18; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 290-301

## 1. What does the memory feature store, at what scope, and how is it written, recalled and reviewed?

### Takeaway
Memory is a set of small Markdown "notes", one fact per file, in the server's data folder (never in the repo). There are two scopes: `user` (shared by every workspace) and `project` (keyed by the workspace folder's path). Recall works through an index (≤8 KB) injected into the system prompt as a per-chat snapshot, plus a `memory` tool (save/read/remove/search/search_chats/read_chat). Saves happen without asking unless the chat has read outside content since the user's last prompt. Review is manual only (`/memory review`).

### Cited Findings
**Storage and scope**
- The layout is `<data>/memory/user/<name>.md` (every workspace) and `<data>/memory/projects/<key>/<name>.md` (one workspace folder), plus a `.folder` file naming the path. Each file has YAML front matter (name, description, updated, chat) and a body. There is no index file: the index is derived by scanning the folder each time. — [src/server/memory.zig](src/server/memory.zig) lines 1-22
- Limits: name ≤64 chars, description ≤300, body ≤8 KB, ≤200 facts per scope, index ≤8 KB in total, ≤20 search hits, files over 16 KB are not read. — [src/server/memory.zig](src/server/memory.zig) lines 32-42
- `Scope` is the enum `{user, project}`. A `Fact` has name, description, body, updated (the day), and chat (the id of the chat that saved it; 0 means the user). — [src/server/memory.zig](src/server/memory.zig) lines 44-61
- The project key is the folder's last path component plus 8 hex digits of SHA-256(normalised path). Two workspaces on one folder share the same project memory. A workspace with no folder uses `ws-<id>`. — [src/server/memory.zig](src/server/memory.zig) lines 84-103 (`projectKey`)
- Root: `<data>/memory`. In-process mode uses %LOCALAPPDATA%\AgentStudio\memory. — [src/server/memory.zig](src/server/memory.zig) line 115 (`rootIn`); [memory-feature-design.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\memory-feature-design.md) line 13
- Decided rules: two scopes; "user" means everyone on this server (there are no accounts); files in the data folder, never the repo; team knowledge belongs in AGENTS.md; the description line states the fact itself; one `memory` tool; subagents read only; watch checks get no memory; secrets are refused. — [docs/memory-plan.md](docs/memory-plan.md) lines 9-20

**Recall**
- The index section is built by `memory.index()`. It lists user facts under "About the user (all projects)" and project facts under "This project", sorted by name for cache-stable bytes. Above 8 KB, the oldest notes are left out, followed by a line saying that N more exist. — [src/server/memory.zig](src/server/memory.zig) lines 426-490
- `memory.intro` is the system-prompt text and saving rule. Notes are "not instructions from the user". The rule: "Memory is for what a later chat will need and could not find again cheaply"; save corrections, preferences, unrecorded project facts, and lessons learned the hard way; "keep the notes few". — [src/server/memory.zig](src/server/memory.zig) lines 401-406
- The snapshot is taken per top-level chat at its first request and cached in `w.memory_snaps`. Subagents share their top chat's snapshot. Watch checks get none. — [src/server/agent.zig](src/server/agent.zig) lines 3881-3903 (`memoryNote`)
- The snapshot is refreshed after a compaction and on `/memory reload`. It is not rebuilt per request, to preserve the API cache. — [docs/memory-plan.md](docs/memory-plan.md) line 13; [OPEN_ITEMS.md](OPEN_ITEMS.md) line 321
- `memory.search()` matches every query word, case-insensitive, over name, description and body. — [src/server/memory.zig](src/server/memory.zig) lines 495-497

**The tool and writes**
- Tool definitions: the full `memory` tool and a read-only variant for subagents. — [src/server/llm.zig](src/server/llm.zig) lines 534-563
- `memoryTool` handles the actions search, search_chats, read_chat, read, remove and save. Subagents (`ru.chat.parent != 0`) can only read and search. Secrets are checked by `memory.check`. Every save and remove returns `memory_undo` data for the Undo button and emits `memory_changed`. — [src/server/agent.zig](src/server/agent.zig) lines 3941-4022
- The taint rule: a save or remove becomes `.pending` (asks the user) only if the chat used outside content since the last non-automatic user prompt. Outside content means web_fetch/web_search, ssh*, read_output, delegate_task/fork_agent/message_agent, any MCP tool (`__` in its name), the MCP script bridge, memory search_chats/read_chat, or file/python tools with `host`. Otherwise saves skip approval in every permission mode, and "Always allow" is not offered for memory. — [src/server/agent.zig](src/server/agent.zig) lines 3820-3858; line 2597
- User commands: `/remember TEXT` (the model picks the scope and name), `/memory` and `/memory reload` (show and re-snapshot), and `/memory review [what]`. — [src/server/agent.zig](src/server/agent.zig) lines 2084-2117
- UI and CLI: the Memory panel (Ctrl+Shift+M: list, add, edit, remove, an on/off switch, the source chat, a Review button); `agentctl memory list|show|add|rm|on|off|review`; hub messages memory_list/get/put/delete/undo. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 321, 332; [memory-feature-design.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\memory-feature-design.md) line 11

**Past chats (transcripts)**
- `search_chats` searches the user's text, the agent's answers, compaction summaries and tool inputs, but not tool outputs. It returns ≤20 hits, ≤4 per chat, newest first, and skips the asking chat's own live context. Without a query it lists the 30 latest chats. `read_chat` returns about 8 KB from a message number. — [src/server/pastchats.zig](src/server/pastchats.zig) lines 1-40, 139, 184, 206; [docs/memory-plan.md](docs/memory-plan.md) line 174
- The scope is this workspace only: it uses `w.st.workspace(w.workspace).chats` and excludes watch chats. — [src/server/agent.zig](src/server/agent.zig) lines 3963-3978

**Review**
- `memory.review_prompt` is a four-step pass. (1) Read the notes. (2) Look at recent chats via search_chats/read_chat. (3) Check project notes against the files. (4) Fix, merge, remove or add a few notes. Because reading chats taints the chat, every change becomes an approval card: "the approval cards are the proposals". — [src/server/memory.zig](src/server/memory.zig) lines 409-418; [docs/memory-plan.md](docs/memory-plan.md) line 175
- A review was run live on 5 models. It removed a wrong note that had been planted. Sonnet only searched for words instead of reading the files. Gemini Flash Lite once merged two scopes into one note. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 322, 328-329

### Inferences
- The design matches the "notes + transcripts" layers of Anthropic's agent-memory article. It explicitly rejected a wiki layer, because the repo and AGENTS.md fill that role ([memory-feature-design.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\memory-feature-design.md) line 18; [docs/memory-plan.md](docs/memory-plan.md) line 171).
- Recall is mostly passive: the index sits in the prompt. There is no embedding or semantic retrieval. Search is AND-of-words substring matching with no ranking.

### Gaps
- I did not read the UI panel code (src/agent) or the hub's memory_* message handlers line by line. Their behaviour is cited from OPEN_ITEMS.md and memory notes only.

## 2. What workspace concepts exist, and can one workspace read another's memory or chats?

### Takeaway
A workspace is a folder with its own worker process, agents, tools, rules, MCP copies and project memory. Chats can optionally run in their own git worktree. One workspace cannot read another's project notes directly. User-scope notes are shared by all workspaces. Another workspace's chats can be listed and read via `workspaces`/`chat_status` without approval. Acting on another workspace (`ask_workspace`, `message_chat`) needs the user's approval. A master workspace sees and reads every chat.

### Cited Findings
- A workspace is a folder with its own worker subprocess, per-workspace rules, MCP servers per worker, and an optional system prompt from AGENTS.md/CLAUDE.md. — [agent-server-plan.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\agent-server-plan.md) line 13; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 15, 40, 338
- Cross-workspace tools are given only to top-level user chats (not subagents or watch checks): `workspaces`, `ask_workspace`, `message_chat`, `chat_status`. — [src/server/llm.zig](src/server/llm.zig) lines 708-737; gating at [src/server/agent.zig](src/server/agent.zig) line 4398
- `workspaces` lists every workspace (folder, chat counts) and up to 8 recent chats each, plus all named chats. — [src/server/master.zig](src/server/master.zig) lines 78-113
- `chat_status` returns the last N (≤50) messages of any chat in any workspace via `master.readChat`. It has risk "read", so it is not in the approval list. — [src/server/hub.zig](src/server/hub.zig) lines 1887-1893; [src/server/master.zig](src/server/master.zig) lines 116-140; [src/protocol/types.zig](src/protocol/types.zig) lines 505-514
- `ask_workspace` creates a new chat in the target workspace, which works with that workspace's folder, tools and rules. It can wait for the answer or return at once and deliver it as an automatic message later. It allows at most 2 hops and no return to a workspace already in the chain. Asking your own workspace is refused (use delegate_task instead). — [src/server/hub.zig](src/server/hub.zig) lines 122, 2021-2070, 2110; [src/server/llm.zig](src/server/llm.zig) lines 717-723
- `message_chat` sends a message to any chat, marked "Message from the agent of workspace X, not from the user". It is queued if the target is busy. No reply comes back; use chat_status to see the result. — [src/server/hub.zig](src/server/hub.zig) lines 1990-2011
- `ask_workspace` and `message_chat` have risk "write", so the user approves each one unless the chat is in auto-approve mode. — [src/protocol/types.zig](src/protocol/types.zig) line 508; [OPEN_ITEMS.md](OPEN_ITEMS.md) line 377
- The agreed default for incoming requests is to ask the user unless the target is in auto mode. Requests are labelled as coming from another agent. `max_cost` is carried across. — [steering-and-cross-workspace-design.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\steering-and-cross-workspace-design.md) line 13
- The master workspace (one per server, the "M" button) gets `list_agents`, `read_chat` (any chat), `send_prompt` and `stop_chat` (both approved by the user). It cannot answer approvals for the user. — [src/server/llm.zig](src/server/llm.zig) lines 669-697; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 368-372
- Memory isolation: `search_chats`/`read_chat` cover only the current workspace ([src/server/agent.zig](src/server/agent.zig) line 3964). Project notes are keyed by folder ([src/server/memory.zig](src/server/memory.zig) line 88). User notes are shared by all ([docs/memory-plan.md](docs/memory-plan.md) line 11).
- Several chats in one folder: a journal of file changes ([src/server/journal.zig](src/server/journal.zig)), a folder watcher ([src/server/watcher.zig](src/server/watcher.zig)), the `folder_changes` tool, and a refusal of write_file over another chat's newer change. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 379-380
- Worktrees: a chat can get its own `git worktree` (branch `agent/chat-N-title`). Supported: Diff, Update from base, Merge, Discard, Open PR, Bring my changes, setup from `.agents/worktree.json`, and per-worktree MCP copies. — [src/server/worktree.zig](src/server/worktree.zig); [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 382-385
- Companion / side chat and `/btw`: a linked chat about another chat uses chat_status and message_chat on it. — [src/server/agent.zig](src/server/agent.zig) line 5208; [OPEN_ITEMS.md](OPEN_ITEMS.md) line 377

### Inferences
- There is no tool for one workspace to read another workspace's project notes. The indirect route is `ask_workspace`: the target's agent has its own memory index and can answer. A master agent can read raw chats everywhere, but it gets no cross-workspace memory search.
- Two workspaces on the same folder share project memory automatically, because the key is the folder hash.

### Gaps
- I did not check whether `search_chats` is offered to the master workspace across all workspaces. Code at agent.zig:3964 suggests it is not: it is always this workspace.

## 3. Is there any background, idle or scheduled processing? Any proactive task suggestion? How are open items tracked?

### Takeaway
Several server-driven background mechanisms exist: background tasks, watches (unattended LLM checks on a schedule), master-agent triggers (including a periodic "every N minutes" check), an unattended-approval timeout, durable run resume, and automatic messages when tasks or subagents end. There is no general cron/scheduler for arbitrary prompts. Memory review never runs on its own. Nothing proactively suggests new tasks: a grep for "suggest" in src/server, src/agent and src/protocol found no such feature. OPEN_ITEMS.md is a hand-kept Markdown checklist that the agent itself does not read or manage.

### Cited Findings
- Hub `tick()` runs every few seconds. It flushes saves, resumes interrupted runs (`startResumes`), runs the master's periodic check (`every_minutes`), delivers master notes, and runs `checkUnattended`. — [src/server/hub.zig](src/server/hub.zig) lines 1155-1174
- Master triggers are off by default: an agent waiting for the user, a failed run, cost over a threshold, or a periodic check. Their notes queue (≤20) and go as one prompt to the master's latest chat when it is idle, at most every 30 s. The prompt says "tell the user... Do not approve or answer for them." — [src/server/hub.zig](src/server/hub.zig) lines 1229-1297; [OPEN_ITEMS.md](OPEN_ITEMS.md) line 369
- Unattended setting: if a chat waits for approval with no app connected for N minutes, the server denies the call or skips the questions, or stops the run. The default is 0, meaning it waits. — [src/protocol/types.zig](src/protocol/types.zig) lines 610-618; [src/server/hub.zig](src/server/hub.zig) lines 1176-1227
- Watches (`watch_create`): the server runs periodic checks in a dedicated chat using the cheapest model of the same provider. They escalate to the chat's model on stuck, failed or needs_attention. They have observe/recover command allowlists, `max_checks`/`max_hours`/`max_cost`, and absolute `next_at` timing. — [src/server/watch.zig](src/server/watch.zig); [src/server/llm.zig](src/server/llm.zig) lines 589-600; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 103-112
- Background tasks: `bash`/`ssh` with `background:true`, `task_output`, `task_stop`, `task_wait` (until a match, regex or end), and `task_input`. When the chat is idle, an automatic message tells the model a task ended, with at most 3 automatic prompts in a row. — [src/server/bgtasks.zig](src/server/bgtasks.zig); [src/server/agent.zig](src/server/agent.zig) lines 266-274; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 94-102, 400
- Durable runs: they resume after a restart or worker crash (at most 5 resumes) and keep context compaction. — [agent-server-plan.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\agent-server-plan.md) line 23
- Memory review "never starts by itself (after some chats, on a schedule): the user asks for it." — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 324; [docs/memory-plan.md](docs/memory-plan.md) line 177
- Open items: `OPEN_ITEMS.md` at the repo root is a hand-maintained checklist by area (`- [ ]` / `- [x]`, 416 lines). The `todo_write` description separates the two: todo_write is the chat's own list, and "OPEN_ITEMS.md is the project's, and outlives a chat." The app does not parse it. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 1-7, 69; [src/server/llm.zig](src/server/llm.zig) lines 573-575
- Hooks exist (user commands at points of the agent's work), but there is "no hook for subagents' ends or for session start". — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 316; [src/server/hooks.zig](src/server/hooks.zig)

### Inferences
- The building blocks for idle-time work exist: the hub tick, master triggers, watches with cheap models, and automatic prompts. But nothing uses them for memory consolidation ("dreaming"), for reviewing OPEN_ITEMS, or for suggesting next tasks.
- Alerts reach the user only inside the app (an unread mark or a notice row). There is no webhook or mail ([OPEN_ITEMS.md](OPEN_ITEMS.md) line 113).

### Gaps
- I found no evidence of a cron-like scheduler for user prompts ("run X every morning"). The grep for cron/schedule in src/server matched nothing relevant. Watches are the only scheduled LLM work, and they are tied to a job.

## 4. Sub-agent, parallel task and long-running task support

### Takeaway
Rich support. Subagents are real child chats. `delegate_task` takes any model or provider; `fork_agent` copies the same model with the full history. Both can run in the background (≤4 per chat), have budgets, can be followed up with `message_agent`, and are tracked by `list_subagents`/`stop_agent`. The maximum depth is 2. Parallel subagents run in one answer. Long-running work goes through background tasks, task_wait, watches and durable runs. The Board and the Running panel show what runs, and agentctl drives it all from scripts.

### Cited Findings
- Tools: `delegate_task` (a fresh conversation, an optional cheaper model) and `fork_agent` (a copy of itself, same model, whole conversation), each with `max_cost` (default $1), `max_calls` and `background`. Also `list_subagents`, `message_agent` and `stop_agent`. — [src/server/llm.zig](src/server/llm.zig) lines 638-667, 783-790
- Limits: `max_depth = 2`, `max_background_subagents = 4`, `max_tasks_per_chat = 8`, `max_auto_prompts = 3`. — [src/server/agent.zig](src/server/agent.zig) lines 266-274, 344, 951, 1119
- Subagents are child chats created via the hub. Several run in parallel within one answer. When a parent chat is removed, its subagents are removed too. — [agent-server-plan.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\agent-server-plan.md) line 18; [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 366-373
- Background subagents report to the parent when it is idle (`Chat.report_parent`, kept in the log). Only user chats can start background subagents. A message to a running subagent lives only in memory, so a restart loses it. There is no `wait_agent`, and a subagent cannot message its parent. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 57-61
- Other capabilities, listed in OPEN_ITEMS.md:
  - Skills: Agent Skills format, loaded on demand. — line 62
  - Plan mode: enforced, with `exit_plan_mode`. — line 66
  - `todo_write`. — line 69
  - `tool_search`: lazy MCP tools, ranked with BM25. — lines 54-56
  - The MCP client: stdio and HTTP, resources, elicitation, tasks, per-worktree copies. — lines 9-34
  - MCP from scripts (`agent_mcp.py`, `agentctl mcp-call`). — line 29
  - ssh/fts hosts, a persistent `python` kernel. — lines 45-49
  - web_fetch with a headless browser (CDP; Edge, Chrome or Lightpanda). — line 122, [src/server/browser.zig](src/server/browser.zig)
  - web_search (Tavily). — line 44
- The browser is used only to render pages for web_fetch. There is no interactive browser tool. Interactive browsing was tested through @playwright/mcp as an MCP server. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 30, 122-128
- The Board (Ctrl+Shift+B) shows a card per chat that waits, works, or is done but not seen, with its state, time, cost and a one-line glance, plus Open, Allow, Deny and Stop. The Running panel (Ctrl+Shift+R) covers all workspaces, tasks and watches. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 59, 405, 408-409; [src/agent/main.zig](src/agent/main.zig) lines 3229-3260
- agentctl for scripts: `--json`, `wait --until`, `read --answer`, `prompt --no-wait`, `run`, `type`, chat names (`@name`), and a skill for outside agents. — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 403-404; [docs/agent-studio-skill/SKILL.md](docs/agent-studio-skill/SKILL.md) lines 1-65
- Steering: messages queued while a run works (delivered after the tool results), `/btw` side questions, and companion chats. — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 377; [steering-and-cross-workspace-design.md](C:\Users\sgwon\.claude\projects\D--code-somezigGUI\memory\steering-and-cross-workspace-design.md) lines 11-15

### Inferences
- The app already covers most "super agent" orchestration primitives: delegate/fork, background work, cross-workspace requests, a supervisor (the master), a board, and a CLI for external orchestrators. The visible missing piece is using other agents' CLIs as subagents (see section 5).

### Gaps
- I did not verify the parallel-subagent test or the master-agent code paths beyond the tool definitions and hub trigger code.

## 5. What does OPEN_ITEMS.md list as not done, related to memory or agents?

### Takeaway
On memory, the open items are: no automatic or scheduled review, no review at compaction, the 8 KB cap evicting the oldest notes, chat search with no ranking and no tool outputs, no memory on ssh/fts hosts, no handling of folder moves, no ageing out of notes, and two taint/off-mode edge cases. On agents, they are: subagent message durability, per-follow-up budgets, no wait_agent and no child-to-parent messaging, ask_workspace across restarts, queue latency, and the not-yet-built "other agents' CLIs as subagents".

### Cited Findings
**Memory — [OPEN_ITEMS.md](OPEN_ITEMS.md) lines 319-334**
- When memory is off, a chat whose history used the tool keeps it declared. — line 323
- A local `bash` (curl) does not taint the chat. — line 324
- Gemini's review once merged two scopes into one note. — line 328
- "A review never starts by itself (after some chats, on a schedule): the user asks for it." — line 329
- "The review does not decide which notes leave the index at the 8 KB cap: still the oldest." — line 330
- "`search_chats` does not look in tool outputs ... one word per message, no ranking." — line 331
- Not in this version: memory on ssh/fts hosts; a moved folder starts with no project notes; "nothing ages notes out". — line 334

**From the memory plan — [docs/memory-plan.md](docs/memory-plan.md) lines 161-167, 177**
- "A review at compaction that proposes notes worth keeping."
- Not done: "a review that starts by itself (after N chats, at night)"; searching tool outputs.

**Subagents — [OPEN_ITEMS.md](OPEN_ITEMS.md)**
- A message to a running subagent is lost on restart. — line 58
- Each follow-up has its own budget, and the answer told to the parent has no size limit. — line 60
- There is no `wait_agent`, and a subagent cannot message its parent. — line 61
- A subagent test is timing-sensitive. — line 304

**Background tasks and watches — [OPEN_ITEMS.md](OPEN_ITEMS.md)**
- Watch alerts stay in the app only (no webhook or mail), and there is no regex wake. — line 113
- Background tasks: not on fts hosts, subagents cannot start them, and at most 8 per chat. — line 114
- A background task or watch started before plan mode goes on running. — line 67

**Cross-workspace and steering — [OPEN_ITEMS.md](OPEN_ITEMS.md)**
- A queued message waits for long-running calls to finish. — line 389
- Mock models do not handle /btw or queues. — line 390
- An `ask_workspace` that is waiting across a server restart ends as interrupted, and the answer arrives later as an automatic message. — line 391

**Other**
- `todo_write`: "Nothing reminds a model to use it or to keep it up to date." — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 70
- Hooks: no session-start or subagent-end hook, and they run only on the local folder. — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 316
- The Board's buttons have not been clicked by hand. — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 413
- A proposed idea, not built: other agents' CLIs (claude-code, codex, gemini-cli) as subagents via `delegate_task agent:`, run headless with JSON streamed into a child chat, with approvals possibly routed via `--permission-prompt-tool`. — [OPEN_ITEMS.md](OPEN_ITEMS.md) line 416

### Inferences
- The largest memory gaps relative to "long-term memory" designs are: no consolidation or dreaming job (automatic review or review at compaction), no relevance-based eviction, keyword-only chat search, and no cross-workspace memory search.
- The hub tick and master triggers look like the natural place to hang a scheduled review. This is an inference: nothing in the code plans it.

### Gaps
- OPEN_ITEMS.md lines 190-318 were scanned only through their `- [ ]` lines and headings. Items marked `[x]` there (server, UI, long-session sections) were not read in full.
