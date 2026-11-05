# Open items

Things left for later, by area. Check one off (or delete it) when it is done.

Status 2026-11-04: everything that could be done from here is done or decided (decisions are noted on the item).
The 3 still open need the user or another machine: the Linux MCP test spawn, real mouse clicks in the UI, and a paid
Gemini key (gemini-4-argon).

## MCP client (src/server/mcp.zig)

- [x] Streamable HTTP transport (2026-11-04): `mcp-add NAME https://host/mcp ["Header: value"...]`; POST per message, JSON or SSE answers, session id, a GET stream for the server's own messages when it has one (tested against `mcp_echo --http`). Not done: OAuth for servers that require it (give a token as a header), resuming an SSE stream (Last-Event-ID).
- [x] `notifications/tools/list_changed` (2026-11-04): the tools are listed again (all pages) and reported anew to the hub.
- [x] Requests from the server (2026-11-04): `ping` and `roots/list` (the workspace folder as a file:// root) are answered. Decision: sampling (the server asking our model) and elicitation (asking the user through a form) stay refused ("method not found"): both would spend the user's tokens or attention without an approval UI for them.
- [x] Resources (2026-11-04): a server with resources gets two read-only tools, `<server>__list_resources` and `<server>__read_resource`. Decision: prompts are not used (they are templates for the user to pick, not for the model).
- [x] Each workspace's worker runs its own copy (2026-11-04): the hub keeps one report per workspace; the panel shows the tools of the latest copy that works, "Running (failed in <workspace>: <why>)" when some copies fail.
- [x] The reference server `@modelcontextprotocol/server-everything` (2026-11-04, `agentctl mcp-add everything npx -y @modelcontextprotocol/server-everything`): every tool called. What it showed was missing, now done:
  - images in tool results reach the model (Claude: image blocks in tool_result; OpenAI Responses: input_image; Gemini: functionResponse parts; probed live, each saw a test image; DeepSeek and Chat Completions get a note: text only). Up to 8 images / 3 MB per result, kept in the event log. Gemini described the server's MCP logo live.
  - resource links are written out (URI, name, type) so the model can read them with read_resource; embedded and binary resources are described.
  - progress (`notifications/progress`, a progressToken on each call) shows on the tool card ("Progress 2/5").
  - forms (elicitation, form mode): a question card in the chat whose call of that server runs; every field kind (text with formats, number / integer with ranges, boolean, single and multi choices from enum / enumNames / oneOf / anyOf, defaults as the draft, required); the answer goes to the server (accept / decline; Stop cancels); not in the model's history. The server's 13-field form and a form from inside a task were answered live.
  - MCP tasks (taskSupport "required"): called with `task`, then tasks/result (forms and progress meanwhile); Stop sends tasks/cancel. The research-query tool ran live.
  - tools announced right after the handshake (list_changed) were lost: fixed (the newer listing wins; no empty list in between).
  - after a restart the panel said "ready" for servers that do not run: the known tools stay, the status is cleared.
  - the worker's commands and MCP servers no longer get the API keys and the server token in their environment (`get-env` of the server showed them before).
  - agentctl: `approve`, `answer`, `perm-mode` (to drive approvals and forms from scripts).
- [ ] MCP, decisions and leftovers (2026-11-04): sampling (a server asking our model) stays refused; URL-mode elicitation is not declared (form mode only); log messages (`notifications/message`), resource subscriptions and prompts are not used; images are described in the UI, not drawn.
- [x] A bare `npx` command finds `npx.cmd` on Windows (2026-11-04: spawned `npx --version` the way the MCP client does: 11.7.0).
- [x] An MCP server added (or enabled) while no worker runs: the hub starts a workspace's worker (one with a folder first), which starts the server: its tools show up (2026-11-04).

## Tools and permissions

- [x] "Always allow" for bash (2026-11-04): the rule is still the first two words (`bash(zig build *)`, shown on the button), but now matches only on a word boundary and refuses anything chained, piped, substituted or redirected after it (`; & | < > ` $ ^ % ( )`, newlines): `zig build && curl ... | sh` asks again. Possible later: a rule for the exact command only.
- [x] Per-workspace rules (2026-11-04): "Always allow ... here" makes a rule for that workspace; the Rules panel says where each applies. Decision: no expiry (the server has no session; a rule lasts until it is removed in the panel).
- [x] Isolation, decision (2026-11-04): a worker is a plain subprocess, as the server's user, with the workspace folder as its working directory and a job object / process group to kill what it starts. Stronger isolation (a container, a restricted user) is the deployment's: run `agent_server` itself in one. Not planned in the server.
- [x] The tool card said "auto-approved" while the model was still writing the call: it now says "being written" (2026-11-04).
- [x] Tool risk, decision (2026-11-04): MCP tools get theirs from their definitions (readOnlyHint); the built-in and simulated tools keep a table in types.zig (one place, used by the UI and the server). Not moved.

## Server (hub, workers)

- [x] Hub memory (2026-11-04): the state and the log live in an arena that log compaction replaces; requests and worker lines are decoded in a scratch arena freed at the next one; each client's outbox has its own arena. Log compaction: at 20,000 events (and twice the size after the last one) the log is rewritten as the events that make the state (no deltas), under a new log id (clients start over), on disk too (`events.jsonl`, crash-safe order). Test "compaction: ...". Decision: a worker's memory still grows with its chats (about twice their text: the decoded events); it is freed when the worker stops (workers restart on demand).
- [x] One lock for the hub and every write (2026-11-04): each client has a writer task and a queue; the hub's lock only covers the queuing. A client with 64 MB unsent is cut off (it reconnects and catches up).
- [x] TLS, decision (2026-11-04): the server speaks plain WebSocket; Zig's std has no TLS server. To reach it from another machine: an SSH tunnel, or a TLS proxy (Caddy, nginx, stunnel) in front, with `--token`. The server warns when it listens beyond loopback without a token.
- [x] Windows-only parts (2026-11-04): the seed data's time of day is UTC on other systems; the POSIX branch of KillHandle (process groups) passes the tools tests on Linux (cross-compiled, run in WSL Alpine).
- [ ] Linux: the MCP client's tests could not spawn mcp_echo inside the test runner (FileNotFound, while a minimal test with the same spawn works, and the tools tests spawn fine). To look at on a Linux machine (`zig build test` there).
- [x] The text and thinking deltas were joined by copying (O(n²)): a streamed text now grows in a buffer with room to spare (State.appendText, 2026-11-04).
- [x] A remote server's folders (2026-11-04): when the UI talks to a server that is not on this computer, "Browse..." is hidden and "+" makes a workspace without a folder whose edit bar opens to type the server's path.

## UI (src/agent)

- [ ] Git (2026-11-06): the repo has Raven and Vulkan-Headers as submodules; Raven points at commit 3c8c3a2 of its local branch `agent-studio` (Ctrl+Enter fix, notification clicks), which exists only on this machine. To clone elsewhere: push that branch to a fork of Raven and point `.gitmodules` at it (or send the two commits upstream).
- [x] Rename / delete of workspaces and chats, and the folder of a workspace, in the UI (2026-11-04): the Edit button of the header opens a bar (delete asks for a second click).
- [x] While offline, the status bar's turn clock kept counting: it stops when the link goes offline (2026-11-04).
- [x] The folder shown in the header was cut by bytes: now on a character boundary (2026-11-04).
- [ ] Never clicked by hand with a real mouse. 2026-11-04: synthetic mouse clicks (SetCursorPos + mouse_event) were not delivered while the user was away (locked session), so `AGENT_DEMO=clicks` runs the same handlers the buttons and rows call, in order (panels, prompt navigator, fold / unfold a workspace, a thinking block, the permission mode, the edit bar, another chat): no error, the screen as expected. Still to do by hand: the hit areas themselves, the question card's Back/Next/tabs, replying in the prompt box while the agent waits, Stop during an approval, Remove of a rule, the MCP panel's Add / Remove, the edit bar's Rename / Delete / Save, the master triggers' Save, "Open subagent". (`scratchpad/click.ps1` style automation works once the session is unlocked.)
- [x] Enter sends, Shift+Enter is a new line (2026-11-06, as Claude Desktop and ChatGPT/Codex; `onPromptKey`, an event callback on the prompt box); Ctrl+Enter still sends; key repeat sends once; IME keys arrive as another key, so Enter that ends a composition does not send. `"enter_sends": false` in ui.json brings back Enter = new line (the hints and placeholder follow). Checked: Shift+Enter made a second line, Enter sent both lines as one prompt. No switch in the UI yet (only ui.json).
- [x] Ctrl+Enter sends (2026-11-05): Raven's TextEditor ate it as a newline; Ctrl/Alt+Enter now go to the window shortcuts (local change in `Raven/src/widgets/text_editor.c`, not upstream yet).
- [x] Each chat restores its model and effort when opened (2026-11-05): from its running prompt, else its last LLM call (`restorePickers`).
- [x] Desktop notifications (2026-11-05, Raven 0.2.1 `Rnotification_show`): a chat finished / stopped (not subagents), needs approval, or has a question, unless its window is active and showing that chat; the taskbar button flashes when the window is in the background. Not seen on screen yet (built and tested only).
- [x] Notifications can be turned off (2026-11-05): the tray menu's "Notifications" check, kept in `%LOCALAPPDATA%\AgentStudio\ui.json` (`src/agent/prefs.zig`). The taskbar button still flashes when they are off.
- [x] Clicking a notification opens its chat (2026-11-06): new Raven API `Rnotification_set_clicked_callback` (Windows: the balloon's icon now has a callback message, `NIN_BALLOONUSERCLICK`; header, notify.c, win32_platform.c, bindings regenerated, reference.html and README); the app remembers the chat of the last notification and brings the window to the front (joined input, else an Alt press: Windows refuses the focus otherwise). Notifications now read "<chat title>" / "Has a question for you · <workspace>" with the info sign (critical showed a red X). Checked with a real click on the notification: the minimized window came back in front with that chat. Local Raven change, not upstream yet (as the Ctrl+Enter one); Linux / macOS clicks not done (the callback is never called there).
- [x] Per-chat draft of the prompt box (2026-11-05, `swapDraft`): switching chats puts the box's text aside for its chat and brings back the other's.
- [x] Drafts survive a restart (2026-11-05, `src/agent/drafts.zig`): `%LOCALAPPDATA%\AgentStudio\drafts.json`, filed by the server's log id (another server or a new log never gets them); saved on a chat switch, on close and every 5 s when changed (written to a .new file, then renamed); drafts of deleted chats are dropped once caught up. The in-process server (log id "memory", ids start over each run) keeps them in memory only. Checked: typed into the box, closed, started again: the text was back.
- [x] Closing with chats at work asks first (2026-11-05, `onCloseWindow`): a Yes/No box lists the chats that are not idle (running or waiting for the user) and says what closing does (inproc: they stop; a server: they go on). Checked: the `ask` demo keeps the window and shows the box; with all idle it closes at once.
- [x] Taskbar (2026-11-05, `updateTaskbar`): a badge with the number of chats waiting for the user (approval or question, subagents included); the button's bar moves (indeterminate) while chats work, turns yellow (paused) while any waits, and goes away when all are idle. Not seen on screen yet (built and tested only).
- [x] agent_studio.exe is a Windows GUI app in every build (2026-11-05): no console window; `zig build -Dconsole=true` brings it back to read std.log. Icon and version info from `assets/agent_studio.rc` (Zig's own resource compiler); `python -I assets/make_icon.py` redraws `assets/agent_studio.ico` (16-256 px, a simpler drawing at 24 px and below).
- [x] Closing the window left agent_studio.exe running (2026-11-05): returning from main waited for the WebSocket reader task, blocked in a socket read. main now ends the process itself after Rshutdown (`std.process.exit`); checked with a server, with no server and inproc.
- [x] Log file (2026-11-05, `src/agent/logfile.zig`): std.log of the UI (and of the in-process server) goes to `%LOCALAPPDATA%\AgentStudio\agent_studio.log` (or `AGENT_LOG`), with local time and level; each run starts a new one, the run before is kept as `agent_studio.old.log`. Still to stderr too. Tested by running the app twice.
- [x] Tray icon (2026-11-05): a left click brings the window to the front; its menu lists the chats waiting for the user, then the running ones (up to 12; a click opens the chat), the Notifications switch, Show and Quit (Quit asks like the close button); the tooltip counts them. Icon pixels: `assets/tray32.rgba` (make_icon.py). Checked with `AGENT_DEMO=clicks` (each menu action) and the log; the icon itself sits in the taskbar's hidden icons (^) until pinned, not seen on screen. Bug found on the way: with a tray icon Raven keeps running after the window closes, so closing now removes the icon and calls Rquit.
- [x] Selectable text (2026-11-05): messages, thinking, tool input / output and previews already were; now also the tool note, the approval text, question texts and the MCP descriptions and status (errors).
- [x] Toast (2026-11-06, `toast()`, top centre of the window): a request the server refused (was only logged), a prompt that could not be sent (offline; the text stays), the connection lost / never made and back again, the notifications switch. Checked on screen: "Cannot reach the server", then "Connected to the server again" once the server started. Not done: "Copied" (Raven's selectable labels copy without telling the app).
- [ ] Two notification-area icons (2026-11-06): the tray icon, and the one Raven adds for its notifications (balloons) after the first notification. Raven could show the balloons on the application's tray icon when there is one (a Raven change).
- [ ] Raven 0.2.1 Table for the usage / MCP / permission panels (they are hand-made grids and lists; works as is, a look and sorting improvement only).

## Real models (src/server/anthropic.zig, llm.zig, agent.zig)

- [x] Run with a real key (2026-11-04): claude-opus-5-5, 4 calls, 5 read-only tools (3 asked at once), reasoning summary with signature, prompt caching hits, about $0.02. Not tried live yet: an approval, ask_user, edit_file / bash, Stop mid-stream, a refusal fallback, the other Claude models.
- [x] Usage panel for real models (2026-11-04): the total is the API's; the system prompt and tool definitions are estimated from the request's text (/4), the conversation is the rest (marked "~").
- [x] Keys (2026-11-04): ANTHROPIC_API_KEY, or ANTHROPIC_AUTH_TOKEN (sent as a Bearer token). Decision: no key entry in the UI (keys would travel through the event protocol and could end up in its log); keys stay in the server's environment.
- [x] The model list and prices come from the server (2026-11-04: in its hello; the UI uses them). Prices that change on a date (Gemini's introductory ones) and DeepSeek's off-peak hours are applied at each turn's time. Decision: Claude Haiku 5.5's long-prompt price and the cache-read assumption stay as they are (not published in a form to check); a fallback model not in the table is priced as the run's model.
- [x] Effort (2026-11-04): the picker is "Effort" with off, low, medium, high, xhigh, max; each provider gets its nearest level (Claude: off = low; OpenAI: none ... xhigh; DeepSeek: low / high / max; Gemini: minimal (Flash Lite) / low / medium / high).
- [x] The calls of one answer run at the same time (2026-11-04), except one that changes things (not read-only, not a subagent): it runs alone, after those running. Approvals and questions are still asked one at a time, while the others run.
- [x] A tool call's input shows while the model writes it (updated 4 times a second) (2026-11-04).
- [x] Context management (2026-11-04): context editing: when the last call used over 60% of the window, the tool outputs older than the last 12 are left out of what the model reads (a note says it can run the tools again; the point is kept per chat, so the prompt cache breaks once). An answer cut at the output limit is continued automatically (twice at most; a cut tool call is not run). The call limit per prompt is AGENT_MAX_CALLS (default 40), a subagent's its max_calls. Decision: no summarizing compaction (it would rewrite the user's history; context editing covers tool-heavy runs).
- [x] `pause_turn` (2026-11-04): the request is sent again and the model goes on. Decision: no server tools (web search, code execution) for now: the agent's own tools and MCP cover them, and their results would be billed and stored by the provider.
- [x] MCP tool names follow the APIs' rules (2026-11-04, mcp.apiName): other characters become _, cut at 64, a clash gets _2; the server's own name is used for the call. Server names must start with a letter.
- [x] Rate limits (2026-11-04): five retries (retry-after, else 1, 2, 4, 8, 16 s); at most 4 requests at once per provider from one worker (the other chats wait: "Waiting for a free request slot").
- [x] Timeouts (2026-11-04): a request silent for 10 minutes, or longer than 30 minutes in all, is given up.

## Agent (the plan)

- [x] System prompt from a file, AGENTS.md (2026-11-06, `llm.systemPrompt`): the built-in prompt is replaced by `system_prompt.md` in the server's data folder (or `AGENT_SYSTEM_PROMPT_FILE`; inproc: `%LOCALAPPDATA%\AgentStudio\system_prompt.md`); the server writes the built-in one as `system_prompt.example.md` and logs which it uses; workers get the path as `--system-prompt`. Always added after it: the workspace folder line (the tools need it), then `AGENTS.md` of the folder, else `CLAUDE.md` (32 KB at most, cut with a note). Read at every call (no restart). Tests: llm (built-in, file, empty file, fallback, cap) and inproc (the request body to a fake API). Not done: nested AGENTS.md of subfolders, editing the prompt from the UI.
- [ ] One run of `zig build test` failed (2026-11-06) and passed on the four runs after it and since: an intermittent test somewhere (not seen which).
- [x] Step 4, Anthropic: streaming, adaptive thinking (summarized), effort, tools (built-in, ask_user, MCP), approvals, prompt caching, refusal fallbacks, usage and cost.
- [x] Step 4, OpenAI-style APIs (src/server/openai.zig): Chat Completions and Responses, run live with DeepSeek (2026-11-04: tools, parallel calls, approval, reasoning passed back, cache hits).
- [x] OpenAI, run live (2026-11-04): gpt-6.1-terra over Responses and Chat Completions; tools, an edit and a command approved, encrypted reasoning sent back (OpenAI refuses reasoning `content`, DeepSeek requires it: handled per provider).
- [x] OpenAI's Chat Completions refuse reasoning with function tools, decision (2026-11-04): an API rule; `*/chat` models run with effort "none", the Responses models reason. Nothing to do.
- [x] OpenAI's models, decision (2026-11-04): the table lists those tried live (gpt-6.1-sol, gpt-6.1-terra, gpt-6-luna, gpt-6.1-terra/chat). Others are added (with their prices) when someone uses them; the server sends the list.
- [x] OpenAI reasoning summaries (2026-11-04): probed live: with "auto" they come when the model reasons enough (not for short tool steps); now "detailed", which has one more often. A step without one: its empty thinking row is hidden.
- [x] DeepSeek (2026-11-04): off-peak prices (UTC 16:30-00:30, half) are applied at each turn's time; effort max is used for xhigh / max.
- [x] Gemini (2026-11-04, src/server/gemini.zig): streamGenerateContent over SSE, thought summaries, function calls with their thought signatures sent back (required: 400 without), usage, run live with gemini-3.5-flash-lite and gemini-3.8-flash (parallel reads, an approved edit and commands in the UI).
- [x] Switching a chat between providers mid-way, run live (2026-11-04): one chat went Gemini → DeepSeek → Claude Haiku → OpenAI → Gemini, each continuing with tool calls. Claude's signed thinking only goes back to Claude, OpenAI's encrypted reasoning only to OpenAI, Gemini's signatures only to Gemini (other models' calls get Gemini's documented dummy signature); DeepSeek's reasoning goes everywhere as text.
- [x] One key per provider, decision (2026-11-04): from the server's environment (ANTHROPIC_API_KEY / ANTHROPIC_AUTH_TOKEN, DEEPSEEK_API_KEY, OPENAI_API_KEY, GEMINI_API_KEY; *_BASE_URL). Per-workspace keys would need a secret store (the event log is plain text): run another server for another account.

## Gemini (src/server/gemini.zig)

- [ ] The key used was a free-tier one: gemini-4-argon refused (quota 0), gemini-3.8-flash often answers 503 "high demand" (retried 3 times, then the run fails). gemini-4-argon never ran. Needs a paid-tier Gemini key (the user's account).
- [x] A finished thinking block with no text (only a signature: Gemini, OpenAI without a summary) is hidden in the UI (2026-11-04).
- [x] The signature of a plain answer is kept (2026-11-04): in an empty (hidden) thinking block after the text, sent back as Gemini sent it (an empty text part with the signature).
- [x] Thinking tokens (2026-11-04): the API's count (Gemini thoughtsTokenCount, OpenAI reasoning_tokens) goes onto the call's thinking rows and the turn; Claude does not count them apart (the summary's length / 4 stays).
- [x] Caching (2026-11-04): probed live: a 5.5k-token prompt sent again read 2,034 tokens from the implicit cache (cachedContentTokenCount, parsed and priced); the earlier prompts were too short for it. Decision: no explicit cachedContents (implicit caching is free and automatic).
- [x] Prices (2026-11-04): Gemini 4 Argon's double from 2026-12-01, 3.8 Flash's from 2027-01-01, by the table's dates (each turn is priced at its time). Gemini 3.1 Pro is not in the table (its >200k tier is not modelled).
- [x] Effort (2026-11-04): off = "minimal" on Flash Lite, low elsewhere. Decision: the 2.5 models (thinkingBudget) are not in the table (deprecated, moved by Google on 2026-12-01).
- [x] MCP tool schemas with Gemini (2026-11-04): run live with gemini-3.5-flash-lite and mcp_echo's tools (echo, add, list_resources, read_resource: parallel calls, all ok).
- [x] Long retry delays, decision (2026-11-04): a 429 / 5xx whose RetryInfo or retry-after says more than 120 s fails at once with the server's message (a daily quota is not worth a hung run).
- [x] Step 5 (2026-11-04): delegate_task (any model), fork_agent (same model, the parent's history: its prefix is read from the cache), the master agent (list_agents, read_chat, send_prompt and stop_chat with approval; it cannot answer approvals). Run live: DeepSeek delegating to OpenAI, a DeepSeek fork, the master summarizing.

## Subagents and the master agent

- [x] A subagent's card in its parent's chat (2026-11-04): "Open subagent" goes to its chat, and the card says when it waits for the user (an approval or answers).
- [x] Subagents of one answer run at the same time (2026-11-04, test "parallel: two subagents...").
- [x] Subagent budgets (2026-11-04): delegate_task / fork_agent take max_cost (default $1: it stops with a note when spent) and max_calls; depth still 2.
- [x] A fork's history (2026-11-04): it now includes the text the parent wrote in the call that forked (its thinking and other calls of that call stay out: they belong to the parent's request).
- [x] The master workspace from the UI (2026-11-04): the "M" button next to WORKSPACES makes it (or opens it). Still one per server (by design: it sees every workspace).
- [x] Master agent triggers (2026-11-04): off by default; set in the edit bar of its workspace (or `agentctl master-triggers WS --waiting --errors --cost 5 --every 30`): an agent waiting for an approval or answers, a failed run, a chat's cost over a threshold, a periodic check. The notes go as one prompt to its latest chat when it is idle, at most every 30 s (the hub ticks every 5 s). It still cannot approve or answer for the user.
- [x] list_agents takes optional filters and paging: workspace, state (busy / waiting / idle), offset, limit (default 50) (2026-11-04).
- [x] Removing a parent chat removes its subagent chats too (2026-11-04).
