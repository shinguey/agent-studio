# WorkBuddy v2: Entrance, Daily Assistant, M365 & Knowledge Roadmap

Status 2026-12-03: interviewed and locked in across all 4 phases (Phases 6–9, continuing `docs/workbuddy-plan.md`). **All 4 phases (Phases 6–9) built & verified.**

## Goal

Remove daily workspace-selection friction with a smart **Entrance** lobby inside HQ, unify reminders/deadlines/human commitments into a morning **Today** workflow, extend our existing Microsoft Graph integration to Calendar/Email/Meeting Transcripts, and enable non-code knowledge work (PDF/Office docs + voice/audio capture) — while upholding Agent Studio's core invariants:

- Hub + per-workspace worker architecture; `link.zig` stays the only transport-aware file in the UI; synced state flows through `State.apply`.
- Zero unrequested token burn by default (passive queues, cache-safe model tiers, soft spend guardrails).
- Prompt-cache preservation (immutable history prefix, no live clock in system prompt, 32 KB tool-schema budget).
- Taint rule for memory poisoning (external emails, transcripts, Teams messages, and cross-workspace inbox items force approval on memory saves) and strict isolation group boundaries (`work` vs. `personal`).

---

## Locked Design Decisions

1. **Entrance = Default Lobby Inside HQ (master)**: New chats open in HQ/Entrance by default so you can start typing immediately without pre-selecting a workspace. Typing directly inside a specific workspace bypasses routing completely.
2. **In-Loop `propose_move` Card + Auto-Continue**: Discuss freely in Entrance; when the agent recognizes the right workspace (or that a new Managed Topic should be created), it calls `propose_move`. You get an inline confirmation card (`Move & Continue` / `Stay Here` / `Pick Another` via feedback). Accepting executes `chat_move` (or creates a new Topic + moves) and automatically resumes work in the target workspace with its folder, tools, and memory. Multi-workspace tasks stay in HQ and fan out via workspace Inboxes.
3. **Neutral Entrance + Isolation Safety**: Entrance starts neutral with an optional `All / Work / Personal` scope pill on the Entrance bar. Every `propose_move` card shows the target workspace's isolation group badge and automatically switches to an allowed model if the target group restricts providers.
4. **`Ctrl+K` Command Palette + System Tray Global Hotkey**: In-app `Ctrl+K` searches across workspaces, `@chats`, Goals, Inbox items, Reminders, Memory notes, Personal Toolbox tools (zero-token run), Templates, and Topic documents — plus an optional Windows system tray icon + configurable global hotkey (e.g., `Alt+Shift+Space`) to summon Entrance from any app.
5. **Reusable Prompt / Workflow Templates**: Markdown files in `<data>/templates/` (plus workspace `.agents/templates/`) with optional `{{placeholder}}` variables, pinned as quick-start chips in Entrance and runnable from `Ctrl+K`, pre-seeded with 4 starters (*1:1 Prep*, *Weekly Status*, *Meeting Follow-Up*, *Postmortem*).
6. **Unified Reminders, Deadlines & "Waiting On Others"**: Single hub-tracked `FollowUp` model (`reminder`, `waiting_on`, `promised`) plus Goal/Inbox `due_at` deadlines, surfaced in a **Today** strip on the Board and firing Windows desktop toasts + Teams Self-Chat pings (respecting isolation groups) with Snooze (`15m` / `1h` / `Tomorrow`) and Done actions.
7. **Cache-Safe Role Model Tiers + Soft Spend Guardrails + Dream -> Toolbox**: Configure `fast` (Entrance, Triage, Routines, Prep, Dreams) and `strong` (coding/deep workspaces) tiers without breaking mid-chat prompt caching; daily/monthly spend caps warn on Board/Teams and ask before starting new runs past the cap. Memory Dreams propose promoting repeated scripts via passive `dream_tool` Inbox items, and Toolbox tools join BM25 `tool_search`.
8. **Microsoft 365 Calendar, Email (Read + Draft-Only) & Transcripts**: Opt-in Graph toggles (`calendar`, `mail_read`, `mail_draft`, `transcripts`) extending `src/server/teams.zig` OAuth; strictly respects `allowed_groups` and memory tainting; never auto-sends email (drafts require approval); optional auto Meeting Prep brief 10 min before meetings into Board / Teams Self-Chat.
9. **Transparent PDF / Office Extraction + Local BM25 Search**: `read_file` transparently extracts text/tables from `.docx`, `.xlsx`, `.pptx` (pure Zig over ZIP/XML, zero external dependencies) and `.pdf` (pure Zig + optional `pdftotext`/Python fallback) with zero extra tool schema overhead, backed by a lightweight local BM25 search index for Topic `documents/` and `Ctrl+K`.
10. **Pluggable Voice / Audio Capture & STT**: Supports local offline `whisper.cpp` CLI (zero cloud upload for sensitive `work` audio) AND optional cloud STT (OpenAI Whisper / Gemini audio, respecting isolation groups), with both Windows push-to-talk mic capture in the prompt bar and drag-and-drop audio files -> Meeting Triage / chat.
11. **External CLI Subagents Deferred**: Stick with Agent Studio's native multi-provider engine for now.

---

## Phased Rollout

### Phase 6 — Entrance Workspace, Smart Routing (`propose_move`), Templates, `Ctrl+K` Palette & Tray Hotkey *(Built & Verified)*
- **Protocol v12 (`types.zig`, `protocol.zig`, `state.zig`)**:
  - `TemplateInfo` (slug, title, description, scope, pinned, variables, body) + `templates_list` / `template_save` / `template_delete` commands.
  - `chat_move` extended with optional `continue_prompt: []const u8 = ""` and `model: ?u8 = null` so accepted `propose_move` cards move the chat, switch to an allowed model if needed, and auto-continue in one atomic hub operation.
  - `propose_move` hub-worker action (`worker.zig` `propose_move_exec` -> `hub.zig` resolves/creates Topic workspace, enforces group policy & model compatibility, executes `moveChat`, and kicks off continuation prompt in the target workspace).
  - Global search command (`global_search { query }`) returning ranked matches across workspaces, chats, goals, inbox, templates, toolbox tools, and memory notes.
- **Templates Engine (`src/server/templates.zig`)**:
  - Reads `<data>/templates/*.md` (and `<ws>/.agents/templates/*.md`), parses YAML frontmatter (`title`, `description`, `pinned`, `group`), auto-detects `{{variable}}` placeholders, seeds 4 default templates on first load, renders substituted prompts.
- **Entrance Smart Routing (`src/server/llm.zig`, `src/server/agent.zig`, `src/server/master.zig`)**:
  - Enriched `workspacesView` / Entrance catalog in HQ system prompt (workspace name, folder, isolation group, 1-line `AGENTS.md` / Topic summary, active chat count).
  - Compact `propose_move` tool offered in HQ (master) chats (within 32 KB schema budget): `{ workspace, new_topic_name, group, reason, next_step }`.
  - Always waits for user approval (like `exit_plan_mode` — never auto-approved in any permission mode, no "Always allow" rule). Approval card shows target workspace (or `+ New Topic`), `[group]` badge, provider-switch notice if applicable, reason, and planned next step with **Move & Continue** / **Stay in Entrance** buttons.
  - Upon approval: worker sends `move_chat` request to hub -> hub creates Topic if requested, calls `moveChat` with context-shift notice, selects a group-allowed model if the current model is disallowed by the target group, and automatically starts the target workspace worker with `next_step`.
- **Raven UI (`src/agent/ui.xml`, `src/agent/main.zig`, `src/agent/tray.zig`)**:
  - **Entrance default landing**: On startup (when no specific chat is restored) and via a dedicated **Entrance** button in the header/sidebar, open or start a fresh Entrance chat in HQ. Optional `Scope: All | Work | Personal` pill + clickable pinned **Template chips** bar above the Entrance prompt (clicking a template with `{{vars}}` opens a quick variable fill row).
  - **Inline `propose_move` card**: Custom header/buttons (`Move & Continue`, `Stay Here`) + target workspace & `[group]` badge; automatically switches the active UI view to the target workspace/chat when `Event.chat_moved` arrives for the active chat!
  - **`Ctrl+K` Command Palette & Global Search**: Instant modal/panel filtering workspaces, `@chats`, Goals, Inbox items, Toolbox tools (zero-token run!), Templates, and Memory notes with keyboard Up/Down/Enter.
  - **Windows System Tray & Global Hotkey (`src/agent/tray.zig`)**: Optional tray icon + `RegisterHotKey` (default `Alt+Shift+Space`, configurable in prefs) that restores/focuses Agent Studio directly onto Entrance from any Windows app.
- **CLI & Tests**:
  - `agentctl entrance`, `agentctl templates list|show|save|delete|run`, `agentctl search QUERY`.
  - Unit tests (`templates.zig`), fake-API `inproc.zig` end-to-end tests (`propose_move` to existing workspace + auto-continue, `propose_move` creating a new Managed Topic + isolation group model switch, `propose_move` denial staying in Entrance, `templates` + `global_search`), 32 KB tool-schema budget test, Windows + WSL Alpine Linux builds.

---

### Phase 7 — Reminders, "Waiting On Others", Board "Today" View, Role Tiers, Spend Guardrails & Dream->Toolbox *(Built & Verified)*
- Hub-tracked `types.FollowUp` (`reminder`, `waiting_on`, `promised`, `person`, `due_at`, `snoozed_until`, `state`, `group`, `workspace_id`, `goal_id`, `chat_id`) + compact `reminder` agent tool + hub due-time ticker.
- Board **Today** top strip (due/overdue reminders, Waiting-On-Others, Goal/Inbox due dates, Snooze `15m`/`1h`/`Tomorrow` + Done).
- Windows toast notifications (native Win32 Shell balloon / toast) + Teams Self-Chat pings (with remote `done <code>` / `snooze <code> 1h` replies, respecting `allowed_groups`).
- Role-based Model Tiers (`ModelPolicy`: `fast_model`, `strong_model`, `daily_budget_usd`, `monthly_budget_usd`) with soft spend guardrails & spend meter.
- Memory Dreams emitting `dream_tool` passive Inbox items for repeated scripts + BM25 `tool_search` indexing for Personal Toolbox tools.

---

### Phase 8 — Microsoft 365 Calendar, Email (Read + Draft-Only) & Meeting Transcripts *(Built & Verified)*
- Extend `src/server/teams.zig` OAuth with opt-in Graph scopes (`Calendars.Read`, `Mail.Read`, `Mail.ReadWrite` draft-only, `OnlineMeetingTranscript.Read.All`).
- Read-only + draft-only `m365` agent tool (`calendar_today`, `calendar_range`, `mail_list`, `mail_read`, `mail_draft` behind approval, `transcripts_list`, `transcript_read`) strictly gated by `allowed_groups` and tainting memory saves.
- Optional **Auto Meeting Prep**: hub watches upcoming calendar events and posts a concise prep brief (attendees, related chats/notes/Goals/Waiting-On items) 10 minutes prior to Board + Teams Self-Chat; one-click **Triage Transcript** sends meeting transcripts straight into HQ Meeting Triage.

---

### Phase 9 — PDF/Office Document Extraction, Local BM25 Search & Voice / Audio STT *(Built & Verified)*
- Pure-Zig `.docx`, `.xlsx`, `.pptx` extractor (`src/server/docs.zig`, over ZIP/XML) + `.pdf` extractor (pure Zig text stream + optional `pdftotext`/Python fallback) wired transparently into `read_file` and indexed into a lightweight local BM25 search index for Topic `documents/` and `Ctrl+K`.
- Pluggable Voice / Audio STT (`src/server/stt.zig`): local `whisper.cpp` CLI (offline, safe for `work`) + optional cloud STT (OpenAI Whisper / Gemini audio, respecting isolation groups).
- Native Windows push-to-talk mic button in the prompt bar + drag-and-drop audio file (`.wav`/`.mp3`/`.m4a`) -> transcript -> Chat or Meeting Triage.
