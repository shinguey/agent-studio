# WorkBuddy & Personal Agent: Architecture and Roadmap

Status 2026-12-01: agreed design across all 5 phases (interviewed and locked in). **Phases 1–4 built & verified**; Phase 5 (Personal Toolbox, Scheduled Routines & Outbound Alerts) in progress and tracked in `OPEN_ITEMS.md`.

## Goal

Evolve Agent Studio from a folder/repo-centric coding workstation into a **WorkBuddy & Personal Agent** that manages long-term goals, post-meeting task routing, async workspace inboxes with read receipts, workspace context migration (move/split/archive), reusable personal scripts/tools, and work/personal boundaries — while keeping Agent Studio's core invariants intact:

- Hub + per-workspace worker subprocess architecture; `link.zig` stays the only transport-aware file in the UI; all synced state flows through `State.apply`.
- Zero unrequested token burn by default (passive queues, opt-in trust ramp: `off -> observe -> ask -> auto`, `max_cost` caps).
- Prompt-cache preservation (immutable history prefix, no live clock in the system prompt, on-demand `tool_search` for large tool sets).
- Taint rule for memory poisoning: reading outside or cross-workspace content forces approval on memory saves (no "Always allow").

## Decided Architecture (Summary)

1. **Global Layer ("HQ / Buddy")**: Evolve the existing `master` workspace into HQ / Buddy. It already receives every workspace's events, runs hub triggers, and enforces "never approves/answers for the user". Meeting triage chats and per-Goal discussion chats live inside HQ, backed by hub-level Goals and Inbox stores.
2. **Time Sensing**: Stamp every user, automatic, and queued message in LLM history from its immutable local creation time (`Message.user.created`). Full date + weekday + UTC offset on first message or day change, elapsed gap when >= 30 minutes, compact `HH:MM` on rapid turns. Never put a live clock in the system prompt (100% cache-safe).
3. **Workspace & Global Inbox (with Read Receipts)**: Persistent queue per workspace plus a global HQ inbox. Passive by default (zero tokens until started), with explicit Start / per-dispatch start-now and a per-workspace opt-in auto-pickup policy (`off` / `observe` / `ask` / `auto`, default `off`). Passive `inbox_send` runs without blocking (card + Undo, respects isolation boundaries) because nothing executes yet; starting execution asks the user, and reading another agent's inbox item taints memory saves.
4. **Long-Term Goals & Closed-Loop Roll-Up**: Hub-tracked Goals (synced via protocol + human-readable Markdown brief at `<data>/goals/<slug>.md`), each with a linked HQ discussion chat and task items linked to workspace Inbox items/chats. When a linked workspace task finishes or blocks, the hub auto-posts a zero-token outcome roll-up to the Goal's inbox and marks it unread so you can discuss and re-plan (opt-in auto-review).
5. **Workspace Context Lifecycle**: Auto-managed folder (`<data>/workspaces/<slug>/`) for non-repo "Topic" workspaces. Support both **whole-chat moves** (re-assigning a chat + selected memory notes/inbox items to another workspace with an explicit context-shift notice) and **partial spin-offs** (seeded handoff chat + moved notes/files into a new or existing workspace), plus **Archive** with a final exit distillation dream.
6. **Personal Toolbox**: First-class managed tools at `<data>/toolbox/<name>/` (global) and `.agents/tools/<name>/` (workspace-local), each with a tiny `tool.json` manifest (name, description, JSON-Schema parameters, runtime, secret names from `secret_store.zig`, risk level, provenance `{workspace, chat, version}`) + script(s). Runnable by you via an auto-generated UI form (zero LLM tokens) AND discoverable by agents via on-demand `tool_search`, with one-click Promote to Global and Export as `.agents/skills/<name>/`.
7. **Work vs. Personal Isolation**: Workspace isolation groups (`default`, `work`, `personal`, or custom) with optional per-group provider/model allowlists. Cross-workspace memory reads, inbox routing, dreams, and Goal links stay inside the same group unless explicitly bridged by the user.
8. **Capture, Routines & Remote Reach**: Desktop UI + `agentctl` + Scheduled Routines first (in-app Meeting/Quick-Capture bar, Board Inbox/Goals/Toolbox panels, Morning Briefing & Weekly Goal Roll-up routines), plus an optional generic webhook / Telegram outbound alert hook. Full two-way mobile/chat bot deferred to a later phase.

---

## System Overview

```text
  [ HQ / Buddy (evolved master workspace) ]
    • Meeting / Quick-Capture Triage chats
    • Goal discussion chats (<data>/goals/<slug>.md + hub Goal state)
    • Global Inbox + Scheduled Routines (Morning Briefing / Weekly Roll-up)
    • Global Personal Toolbox (<data>/toolbox/)
          │                                       ▲
          │ dispatch inbox items (group-checked)  │ read receipts + zero-token
          ▼                                       │ completion/blocker roll-ups
  ┌──────────────────────────┐           ┌──────────────────────────┐
  │ Workspace A (repo)       │           │ Workspace B (Topic)      │
  │ • Isolation group        │◄─ move / ─►│ • Managed folder         │
  │ • Workspace Inbox        │  spin off │ • Workspace Inbox        │
  │ • Time-aware chats       │           │ • Time-aware chats       │
  │ • Memory + Dreams        │           │ • Memory + Dreams        │
  │ • .agents/tools/ ────────┼─ promote ─┼─► Global Toolbox         │
  └──────────────────────────┘           └──────────────────────────┘
```

---

## Phase 1: Cache-Safe Time Sensing

**Goal:** Give every LLM call accurate local date, weekday, timezone offset, and elapsed-time awareness across turns and multi-day chats without breaking prompt caching.

### Design
- **Source of truth**: `Message.user.created` (Unix ms, already recorded in the event log for user prompts, automatic messages, and queued steering messages; `0` in legacy logs / synthetic unit tests -> emit nothing).
- **Local timezone helper** (`src/server/memory.zig`):
  - Reuse `memory.localOffset(ms)` (Windows `SystemTimeToTzSpecificLocalTime`, Linux `/etc/localtime` via `std.Tz`, deterministic UTC `0` in tests).
  - Add `memory.LocalTime` + `memory.localTime(ms, offset_secs)` computing `year, month, day, weekday (Sun..Sat), hour, minute, offset_mins`, and `memory.formatStamp(a, ms, prev_ms)` + `memory.formatGap(buf, delta_ms)`.
- **Formatting rules** (in `src/server/llm.zig` `historyCleared()`):
  - First stamped message in the post-compaction window, or whenever the local calendar day differs from the previous stamped user message:
    - `[YYYY-MM-DD Dow HH:MM +HH:MM]` (e.g. `[2026-12-01 Tue 22:11 +08:00]`)
    - If `prev_ms > 0` and elapsed gap >= 30 min: `[YYYY-MM-DD Dow HH:MM +HH:MM · <gap> later]` (e.g. `11h later`, `2d 3h later`)
  - Same local calendar day as the previous stamped user message:
    - If elapsed gap >= 30 min: `[HH:MM · <gap> later]` (e.g. `[22:48 · 37m later]`)
    - Otherwise (< 30 min, or negative/clock-skew): `[HH:MM]`
  - Placed as a text block **after** any prompt images (respecting Anthropic's images-first guidance) and **before** `u.context` / `u.text`.
  - Side questions (`/btw` in `src/server/agent.zig` `startSide`) reuse `llm.history()` for the cached prefix and prepend the current timestamp to the appended side question block.
- **Why 100% cache-safe**: Every message's stamp depends solely on its own `u.created` and the preceding message's `created`. Neither ever mutates after creation, so all prior turns remain byte-for-byte identical across requests.

### Verification
- Unit tests in `memory.zig` (weekday math, positive/negative UTC offsets, DST/day boundaries, gap formatting).
- Unit tests in `llm.zig` (legacy `created == 0` untouched, first message full stamp, rapid follow-up compact `HH:MM`, >= 30m gap, cross-day gap, post-compaction resets to full stamp, prefix byte-stability across appended turns, images stay before timestamp).
- Fake-API test in `inproc.zig` verifying the serialized request sent to the provider carries the expected immutable timestamp and preserves prefix bytes across turns.

---

## Phase 2: Workspace & Global Inbox (with Read Receipts)

**Goal:** Replace fire-and-forget wakeups with a persistent, inspectable, zero-token-by-default queue per workspace (and global HQ) with explicit read/completion receipts.

### Data Model & Storage
- **Event-logged in hub** (`types.InboxItem`, compacted into snapshots; protocol version bump):
  - `id: u64`, `target_workspace: u32` (`0` = global HQ inbox)
  - `from_kind: enum { user, agent, goal, dream, routine }`, `from_workspace: u32`, `from_chat: u32`
  - `subject: []const u8`, `body: []const u8`, `priority: enum { low, normal, high }`
  - `goal_id: u64` (0 if none), `created_at: i64`, `due_at: i64` (0 if none), `expires_at: i64` (e.g., 7 days for dream proposals; 0 = no expiry)
  - `state: enum { unread, read, in_progress, done, dismissed, rerouted }`
  - **Receipts**: `read_at: i64`, `read_by_chat: u32`, `claimed_chat: u32`, `done_at: i64`, `outcome: []const u8`, `rerouted_to: u32`
  - `payload_kind: enum { note, task, dream_note, dream_task, dream_split, rollup }` (unifies agent messages, goal dispatches, completion roll-ups, and non-blocking dream proposals)
- **Workspace Inbox policy** (`Workspace.inbox_mode: enum { off, observe, ask, auto }`, default `off`, plus `inbox_max_cost`):
  - `off`: purely passive until user clicks Start or a chat calls `inbox_list` / `inbox_read`.
  - `observe` / `ask` / `auto`: opt-in hub tick pickup when workspace is idle, matching the trust ramp used by dreaming.

### Tools, Security & UI
- **Tools** (`inbox_send`, `inbox_list`, `inbox_read`, `inbox_update`, `inbox_reroute`):
  - Passive `inbox_send` runs without blocking (card + Undo; enforces isolation group boundaries) because no target LLM runs yet.
  - Starting execution from an inbox item asks the user unless the workspace's `inbox_mode == .auto` or the user clicked Start directly.
  - Reading any inbox item where `from_kind != .user` **taints** the chat for memory saves (same rule as `search_chats` / `web_fetch`).
  - `inbox_update(state="done", outcome="...")` automatically posts a zero-token roll-up item if `goal_id != 0` or notifies the originating chat/workspace.
- **Dreaming upgrade**: Dreams emit `dream_note` / `dream_task` / `dream_split` inbox items with 7-day expiry instead of holding a dream chat open on blocking approval cards; track accept/dismiss counts.
- **UI & CLI**:
  - Board tab / Inbox view + per-workspace unread count badge. Actions per item: *Start chat* (or *Start in worktree*), *Mark read*, *Move to workspace…*, *Dismiss*, *View source chat*.
  - `agentctl inbox list|send|read|start|done|move|dismiss`.

---

## Phase 3: Global Goals / Visions & Meeting Triage Loop

**Goal:** Manage multi-week, multi-workspace visions above individual repos, capture/route post-meeting tasks, and close the feedback loop when workspace work finishes or blocks.

### Data Model & Storage
- **Hub state + Markdown brief**:
  - Hub tracks `types.Goal`: `id`, `slug`, `title`, `group` (isolation group), `status` (`active` / `paused` / `done` / `archived`), `hq_chat_id` (dedicated discussion chat in HQ/master), `created_at`, `updated_at`, `target_at`, `auto_review: bool` (default false), `linked_workspaces: []u32`, and `tasks: []GoalTask` (`id`, `title`, `status`, `workspace_id`, `inbox_item_id`, `chat_id`, `due_at`, `outcome`).
  - Human-readable narrative brief (vision, constraints, decisions, history) stored at `<data>/goals/<slug>.md` (editable by user or HQ chat, never silently overwritten without diff/Undo).
- **Meeting / Quick-Capture Flow**:
  - In-app **Capture / Meeting Triage** button/shortcut (opens a fresh HQ chat or modal seeded with meeting notes/transcript/files + summary of workspaces, isolation group, and active Goals).
  - HQ agent proposes a structured breakdown: which items attach to an existing Goal vs. create a new Goal, and which target workspace (existing, new Topic workspace, or HQ personal) each task fits.
  - Accepted tasks dispatch as `InboxItem`s (`goal_id` set) — either queued passively or started immediately.
- **Closed-Loop Roll-Up**:
  - Whenever a chat linked to a `GoalTask` ends its run (completed, errored, or stalled), the hub updates the task state and appends a zero-token `rollup` item to the Goal's inbox (`hq_chat_id` marked unread + Board card).
  - You open the Goal thread whenever ready to discuss what changed, alter/reorder/drop downstream tasks, or dispatch follow-ups to another workspace.
  - Periodic dreams in HQ check active Goals for overdue tasks, stale inbox items, or unrecorded completions across workspaces in the same isolation group.

---

## Phase 4: Workspace Context Lifecycle & Isolation Boundaries

**Goal:** Let contexts evolve cleanly as work grows, splits, or ends, while keeping Work and Personal data strictly separated.

### Managed Topic Workspaces
- Creating a workspace without an existing repo/folder offers a **Managed Topic folder** (`<data>/workspaces/<slug>/`, git-optional), giving non-coding workspaces full file tools (`read_file`, `write_file`, `edit_file`, `bash`, `python`, `memory`, local `.agents/tools/`).
- Optional **Documents drop** conventions inside a Topic folder (PDF/Office/notes extraction via Python/tools).

### Context Migration (Move, Spin-Off, Archive)
- **Whole-chat Move** (`Command.chat_move { chat, to_workspace, move_notes: []name, move_inbox: []id }`):
  - Re-assigns `chat.workspace`, moves selected project memory notes (with Undo) and unread inbox items, cancels any stale worktree association cleanly (or warns if active worktree has uncommitted edits), and appends an explicit context-shift notice into the chat so the model knows its folder and project memory changed.
- **Partial Spin-Off** (`Command.workspace_spinoff`):
  - Creates a new workspace (Topic or chosen folder) or targets an existing one, moves selected memory notes + optional files/scripts, and seeds a new chat with a structured handoff summary + backlink to the source chat (leaving the source chat intact).
- **Batch Memory UI**: Multi-select in the Memory panel to Move / Promote to User / Demote to Project / Merge, with Undo.
- **Workspace Archive**: Hides finished workspaces from the sidebar (toggleable), runs an optional final "exit dream" to distill reusable notes into User/Group memory, and keeps transcripts/notes searchable on demand.

### Isolation Groups & Provider Allowlists
- `Workspace.group: []const u8` (default `"default"`; e.g. `"work"`, `"personal"`, `"client-a"`).
- Hub config (`groups.json` in `<data>/` or event-logged settings): per-group `allowed_providers` / `allowed_models`, optional group-scoped user memory (`memory/groups/<group>/` alongside `memory/user/`), and explicit bridge rules.
- Enforced centrally in hub & worker: `memory` cross-project search, `search_chats`/`read_chat`, `inbox_send`, `ask_workspace`, `message_chat`, `Goal` links, and HQ dreams cannot cross isolation groups unless explicitly bridged by the user.

---

## Phase 5: Personal Toolbox, Scheduled Routines & External Alerts

**Goal:** Turn one-off workspace scripts into compounding personal tools, and add scheduled briefings and remote notifications.

### Personal Toolbox
- **Storage**:
  - Global: `<data>/toolbox/<name>/` (`tool.json` + script/assets).
  - Workspace-local: `<workspace>/.agents/tools/<name>/` (project-trusted like `.agents/skills/`).
- **Manifest (`tool.json`)**:
  - `name`, `description`, `runtime` (`python` / `bash` / `node` / `exe`), `entry`, `parameters` (JSON Schema), `secrets` (names resolved from `secret_store.zig`, never exposed to general bash), `risk` (`read` / `write` / `exec` / `network`), `provenance` (`{ workspace, chat, created_at, version }`).
- **Dual Execution**:
  - **Human UI runner (zero tokens)**: Toolbox panel renders a dynamic input form from `parameters` (reusing the MCP elicitation form widget), runs the script directly, logs output/exit status, and offers *Edit/Fix in chat*, *Promote to Global*, and *Export as Skill* (`.agents/skills/<name>/`).
  - **Agent execution (zero prompt bloat)**: Registered tools are indexed by existing BM25 `tool_search` (`toolbox__<name>` or `<name>`), inheriting standard approval cards, per-workspace rules, taint checks, and output offloading.
- **Dream integration**: Dreams can suggest promoting repeatedly used workspace scripts into Toolbox items.

### Scheduled Routines & Outbound Alerts
- **Routines** (generalizing `watch.zig` + `checkDreams` in `hub.zig` tick):
  - Cron/interval schedules (e.g., weekday Morning Briefing at 08:30, Friday Weekly Roll-up at 17:00, stale Goal/Inbox check), scoped to an isolation group, capped by `max_cost`, starting in `observe` mode.
  - Posts results to HQ Inbox / Board rather than interrupting active chats.
- **Outbound Alert Hook** (optional, off by default):
  - Generic HTTP webhook / Telegram bot notify-only adapter configured with secrets in `secret_store.zig` (fires on waiting approvals, failed/completed long jobs, Goal roll-ups, Morning Briefings). Two-way remote reply/approval bot remains a follow-up phase.

---

## Implementation Status (2026-12-01)

All 5 phases are implemented, protocol-versioned (v7 -> v10), CLI-wired (`agentctl`), Board/UI-integrated, and test-verified:
- **Phase 1**: Cache-safe local timestamps & elapsed gaps in `memory.zig`, `llm.zig`, `agent.zig`.
- **Phase 2**: Persistent workspace & global Inbox with read receipts, passive `inbox` tool, taint on non-user read, 7-day proposal expiry, opt-in auto-pickup, and zero-token roll-ups.
- **Phase 3**: Hub-tracked Goals & GoalTasks, `<data>/goals/<slug>.md` briefs, Meeting Triage capture, `goal` tool, and closed-loop roll-up sync to HQ.
- **Phase 4**: Managed Topic workspaces, whole-chat move, partial spin-off, batch memory move, archive + exit dream, and isolation groups (`GroupPolicy` provider allowlists + cross-group barriers).
- **Phase 5**: Personal Toolbox (`toolbox.zig`, global + workspace-local, secrets, zero-token run, promote, export skill, `toolbox` tool), Scheduled Routines (`briefing`/`weekly_rollup`/`stale_check`/`custom`), and Outbound Webhook / Telegram Alerts.

See `OPEN_ITEMS.md` under `## WorkBuddy & personal agent` for detailed verification logs and remaining UI-only polish items.
