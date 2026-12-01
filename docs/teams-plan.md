# Enterprise Microsoft Teams Integration Plan (Agent Studio)

*Agreed via `/grill-me` on 2026-12-02.*

## Goals
1. **Two-way personal remote control inside Enterprise Microsoft Teams**: Talk to Agent Studio from your own Teams account (desktop or mobile), receive alerts (waiting approvals, Goal roll-ups, Routines, finished jobs), send quick prompts or Meeting Triage captures, and approve/deny tool calls safely.
2. **Read-only enterprise context ingestion**: Allow agents in approved work workspaces to list and read your Teams chats and channels (e.g., summarize discussions, pull action items into Meeting Triage), treated as external tainted content and never allowed to post to external colleagues.
3. **Enterprise-safe by default**: Works behind corporate firewalls/VPNs (no inbound webhook port), strictly enforces Work/Personal isolation groups so personal workspaces/secrets/memories never leak into corporate Teams, and provides a clear fallback if IT locks down Entra ID consent.

---

## Architecture & Decisions

### 1. Authentication & Transport (Primary + Enterprise Fallback)
- **Primary: Delegated Microsoft Graph API (`src/server/teams.zig`)**
  - Uses OAuth 2.0 **Device Code Flow** (or local loopback PKCE) with `offline_access` so no inbound public URL is needed and it works cleanly behind enterprise firewalls/VPNs.
  - Refresh token + client/tenant config stored exclusively in `secret_store.zig` (DPAPI-encrypted on Windows, `0600` on Linux, under `teams:refresh_token`, `teams:client_id`, `teams:tenant_id`); never written to the event log or exposed to worker commands/MCP servers.
  - **Minimal scopes first (zero admin consent in most tenants)**:
    - `User.Read` (identify own `user_id` and self-chat)
    - `Chat.ReadWrite` (read/write your self-chat & read other 1:1/group chats)
  - **Optional elevated scopes (when IT admin consent is available)**:
    - `Team.ReadBasic.All`, `Channel.ReadBasic.All`, `ChannelMessage.Read.All`, `ChannelMessage.Send` (enables 1-channel-per-workspace mapping and reading work channels).
  - **Polling with Graph Delta queries**: Hub background worker polls `/me/chats/{id}/messages/delta` (and mapped channel delta endpoints if consented) with adaptive backoff (`3s` while a chat/approval is active -> `15s` when idle -> automatic `Retry-After` respect on HTTP 429).
- **Enterprise Fallback (when IT blocks Entra ID app registration/consent)**:
  - **Teams Workflows (Power Automate)** adapter:
    - Outbound: POST styled Adaptive Card / HTML payload to a user-created Power Automate "Post to a chat/channel when a webhook request is received" Workflow URL (zero Azure AD app required, already compatible with `AlertConfig` webhook support).
    - Inbound (optional): Power Automate trigger ("When a new message is posted in a channel/chat") forwarding filtered non-agent messages to a local relay or polling mailbox/OneDrive drop, clearly documented as fallback mode.

### 2. Hybrid Workspace & Channel Mapping
- **Zero-admin-consent default: Self-Chat ("Chat with yourself") as HQ Bridge**
  - Auto-discovered via `GET /me/chats?$filter=chatType eq 'oneOnOne'` where the sole member is `/me` (or explicitly configured by chat ID).
  - Default routing:
    - **Quote-reply** to any Agent Studio message -> routes directly back to that message's exact `chat_id` or pending approval/question.
    - **Prefix routing** for new top-level messages:
      - `@<workspace> <text>` or `#<workspace> <text>` -> sends to that workspace (or its latest chat / creates inbox item).
      - `/capture <notes>` -> triggers `meeting_capture` in HQ.
      - `/goals`, `/inbox`, `/status` -> zero-token hub replies with active Goals, unread Inbox items, or running chats.
      - Plain message (no prefix, no quote-reply) -> routes to the HQ chat (or last active Teams-linked chat in the allowed group).
- **Optional Channel Mapping (when channel scopes are granted)**:
  - Map a private Team's channels 1-to-1 to workspaces (e.g., `#hq` -> HQ, `#backend` -> Backend, `#ops` -> Ops).
  - Each top-level thread in a mapped channel corresponds to a chat in that workspace; replying inside the thread continues that exact chat.

### 3. Differentiating Agent vs. Human Messages (Same Account) & Zero Echo Loops
Because both Agent Studio and the user send through the same enterprise Microsoft account (`from.user.id` is identical), two independent layers prevent loops and keep conversations readable:
1. **Human-visible styling (HTML `contentType: "html"`)**:
   - Every agent message starts with a consistent visual badge & context header, e.g.:
     ```html
     <p><b>🤖 Agent Studio · Backend (#12)</b></p>
     <p>Found the root cause in <code>api_client.py</code>...</p>
     ```
   - Waiting approvals display a clear callout with tool name, risk level, preview, and a 3-char confirmation token:
     ```html
     <p><b>🤖 Agent Studio · Approval Required [code: a3f]</b></p>
     <p>Workspace: <b>Backend</b> · Tool: <code>bash</code> (exec)</p>
     <pre>pytest tests/test_timeout.py</pre>
     <p><i>Quote-reply <code>allow a3f</code>, <code>always a3f</code>, or <code>deny a3f &lt;reason&gt;</code>.</i></p>
     ```
2. **Machine-reliable loop prevention (belt + suspenders)**:
   - **Primary**: Hub records every Graph `message.id` returned by `POST .../messages` in a persistent `teams_sent_ids` ring/set (`<data>/teams_state.json`) and ignores any delta message whose `id` is in `teams_sent_ids`.
   - **Secondary**: Hub also embeds a correlation marker (e.g. `data-as-cid="12"` / `[as:12]`) and ignores any message whose body starts with the `🤖 Agent Studio ·` header prefix, guaranteeing zero echo loops even across restarts or synced devices.
   - **Quote-reply correlation**: When the user quote-replies in Teams, Graph populates `replyToId` (in channels) or includes the quoted message's `id` inside `<blockquote itemtype="http://schema.skype.com/Reply" itemid="<graph_msg_id>">`. Hub looks up `<graph_msg_id>` in its `teams_msg_map` (`graph_msg_id -> { chat_id, approval_code, kind }`) to route deterministically.

### 4. Enterprise Security, Approvals & Work/Personal Isolation
- **Strict Isolation Group Allowlist (`TeamsConfig.allowed_groups`)**:
  - Defaults to `["work"]` (or user-selected group list; explicitly excludes `"personal"` unless added).
  - Outbound alerts, Goal roll-ups, Routine summaries, inbox items, and chat replies from workspaces **outside** `allowed_groups` are **never sent to enterprise Microsoft Teams**.
  - Inbound Teams commands referencing a workspace outside `allowed_groups` are refused with a generic `"Workspace not accessible from Teams"` reply (never leaking workspace names/notes).
- **Safe Remote Approvals (`allow <3-char-code>`)**:
  - Each pending approval pushed to Teams gets a short random 3-char token (`a3f`, bound to `{ chat_id, msg_index }` and invalidated once decided or stopped).
  - Casual messages like `"ok"`, `"sure"`, or `"thanks"` **never** accidentally approve a command.
  - Only an explicit `allow <code>`, `always <code>`, or `deny <code> [feedback]` (ideally quote-replying to the approval card) executes `Command.approve`.
  - Optional `TeamsConfig.allow_remote_approve` toggle (default `true` for read/write, configurable to require local UI approval for `exec`/`network` tools).

### 5. Read-Only Teams Context Tools (Layer 2)
Sharing the exact same delegated Graph auth token (in workspaces belonging to `TeamsConfig.allowed_groups`), expose a compact read-only `teams` tool (or built-in tool gated on Teams being configured, respecting the 32 KB schema budget):
- `teams(action="list_chats")` — lists recent 1:1 / group chats (id, topic, participants, last updated).
- `teams(action="list_channels")` — lists joined Teams & channels (when `Team.ReadBasic.All` / `Channel.ReadBasic.All` is granted; returns a clear permission note if not consented).
- `teams(action="read_messages", target_id, kind="chat|channel", limit=20)` — reads recent messages (HTML stripped to clean Markdown/text with sender names and local timestamps).
- **Safety rules**:
  - Strictly **read-only** — agents can NEVER send messages to external colleagues or external channels via this tool.
  - Reading Teams messages marks the chat **tainted** (same memory-save rule as `web_fetch` and non-user `inbox` reads) to defend against prompt injection from colleagues' messages.

---

## Phased Implementation Roadmap

### Step T1 — Auth, Self-Chat Bridge & Outbound Notifications
- `src/server/teams.zig`: OAuth Device Code flow + token refresh (`secret_store`), Graph HTTP client, self-chat auto-discovery, HTML formatter (`🤖 Agent Studio · ...`), persistent `teams_sent_ids` + `teams_msg_map`, adaptive delta poller.
- Protocol + Hub (`types.TeamsConfig`, `teams_set`, `teams_auth_start`, `teams_auth_poll`, `teams_test`), strict `allowed_groups` enforcement.
- Outbound notifications for waiting approvals (with 3-char token), Goal roll-ups, Routine completions, and long task completions.
- Inbound self-chat routing: quote-reply -> chat/approval (`allow <code>` / `deny <code>`), `@workspace`, `/capture`, `/goals`, `/inbox`, `/status`.
- CLI (`agentctl teams ...`) + Raven UI settings section.

### Step T2 — Read-Only Teams Context Tool & Channel Mapping
- Read-only `teams` tool (`list_chats`, `list_channels`, `read_messages`) for allowed-group workspaces with memory tainting.
- Optional 1-channel-per-workspace mapping (`TeamsConfig.channel_map`) + thread-to-chat correlation when `ChannelMessage.Read.All` / `ChannelMessage.Send` is consented.
- Power Automate / Teams Workflows fallback adapter documentation & preset inside Alert/Teams settings.

### Step T3 — Verification
- Fake Graph API unit & `inproc.zig` integration tests (echo-loop prevention, quote-reply `itemid` correlation, approval token validation, isolation group barrier blocking `personal` workspace leaks, HTTP 429 `Retry-After` backoff, taint on `teams read_messages`).
- Live verification against the user's enterprise Microsoft Teams self-chat (and optional private channel).

---

## Implementation Status (2026-12-02)

Steps **T1**, **T2**, and **T3 (fake-Graph automated suite)** are implemented and verified:
- **Core module**: `src/server/teams.zig` (OAuth Device Code + refresh, Graph HTTP client with HTTP 429 `Retry-After`, self-chat auto-discovery, styled HTML formatting/stripping, quote-reply `itemid` extraction, 3-char approval token parser, persistent `<data>/teams_state.json`, read-only context helpers, Power Automate Workflows webhook fallback).
- **Protocol v11 & Hub**: `TeamsConfig`, `TeamsChannelMap`, `teams_set`, `teams_auth_start`, `teams_auth_poll`, `teams_poll_now`, `teams_test`, `FromWorker.teams_op`, adaptive poller, approval notifications, roll-up/routine forwarding, and strict `allowed_groups` isolation enforcement.
- **Worker & Agent**: Read-only `teams` tool gated by `teamsAllowsWorkspace`, automatically tainting memory saves (`memoryTainted`).
- **CLI & UI**: `agentctl teams show|set|auth|poll|test` and Raven UI Microsoft Teams section in the Tools & Alerts right panel (`Ctrl+Shift+O`).
- **Remaining**: Live sign-in against the user's enterprise tenant (using their Entra ID public client App ID or Power Automate Workflows URL).
