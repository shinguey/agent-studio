# Agent Studio

A native Zig multi-provider AI agent platform and personal **WorkBuddy** (server + Windows Raven GUI + CLI + remote `fts.exe` host agent).

Open **[docs/user-guide.html](docs/user-guide.html)** in any browser for the complete, searchable User Manual (with light/dark theme) covering every feature, keyboard shortcut, tool, CLI command, and configuration file.

## Highlights

- **Multi-Provider Models**: Built-in support for **Claude (Anthropic)**, **OpenAI (Responses & Chat)**, **Google Gemini**, and **DeepSeek**, plus custom gateways via `models.json` (**OpenRouter / GLM / Qwen / Kimi**, vLLM, Azure, company gateways) with live hot-reload (`agentctl models reload`) and per-turn provider switching.
- **Persistent Server + Native Windows UI**: `agent_server` keeps workspaces, chats, encrypted secrets, and durable runs alive even when `agent_studio.exe` is closed. Includes virtualized chat scrolling, **The Board** (`Ctrl+Shift+B`), **Files & Inline Editor Tabs**, **Running** panel, desktop notifications, tray icon, and persistent drafts.
- **Coding & Remote Execution**: Visual diff previews (`edit_file`/`write_file`), Git Worktrees per chat (`.agents/worktree.json`, merge/PR/diff), live OS file-change watcher for parallel chats, persistent local/remote **Python** kernels, **SSH** jump hosts & agent forwarding, **`fts.exe`** Windows remote hosts, **Background Tasks** (`task_wait`/`task_input`), unattended **Watches**, **MCP** servers (stdio + Streamable HTTP + BM25 `tool_search` + script bridge), **Agent Skills**, and lifecycle **Hooks**.
- **WorkBuddy & Personal Agent Layer**:
  - **Cache-Safe Time Sensing**: Immutable local timestamps & elapsed gaps (`>= 30m`) without breaking prompt caching.
  - **Workspace & Global Inbox**: Passive queueing with read receipts, opt-in auto-pickup, and automatic zero-token completion roll-ups.
  - **Global Goals & Meeting Triage**: Long-term Goals (`<data>/goals/<slug>.md`) linked to HQ chats with closed-loop task roll-ups and one-click `Triage in HQ`.
  - **Workspace Context Lifecycle & Isolation Groups**: Managed Topic workspaces, whole-chat move, partial spin-off, batch memory multi-select move, archive + exit dream, and per-group provider allowlists & cross-group isolation barriers.
  - **Personal Toolbox, Scheduled Routines & Alerts**: Managed reusable scripts (`tool.json` + secrets) with a dynamic zero-token UI runner, Promote to Global, Export as Skill, scheduled HQ briefings, and outbound Webhook / Telegram alerts.
  - **Memory & Dreams**: Two-scope Markdown notes (`user` / `project`), memory tainting on untrusted external reads, past-chat search, and automated Memory Dreams.
- **Enterprise Microsoft Teams Integration**: Delegated Microsoft Graph OAuth Device Code flow (zero inbound port) + Power Automate Workflows fallback, Hybrid Self-Chat & Channel bridge with `🤖 Agent Studio ·` same-account differentiation, zero echo loops, quote-reply routing, 3-char confirmation tokens (`allow <code>`), strict `allowed_groups` isolation, and read-only `teams` context tool.

## Quick Start

Requires **Zig 0.17.1** (use `--recurse-submodules` when cloning for Raven):

```powershell
# Build all binaries (zig-out/bin/agent_server, agent_studio, agentctl, fts, mcp_echo)
zig build

# Start server (set whichever provider keys you use in your environment)
$env:ANTHROPIC_API_KEY = "..."
.\zig-out\bin\agent_server.exe

# Start desktop app
.\zig-out\bin\agent_studio.exe
```

On headless Linux (e.g., Alpine / musl):

```sh
zig build server-bin -Dtarget=x86_64-linux-musl
```

## Documentation

- **[User Guide (HTML)](docs/user-guide.html)** — Full manual covering every UI panel, tool, slash command, shortcut, `agentctl` command, and troubleshooting tip.
- **[Agent Skill for External Agents](docs/agent-studio-skill/SKILL.md)** — Skill instructions for driving Agent Studio via `agentctl --json`.
- **[WorkBuddy Plan](docs/workbuddy-plan.md)** — Architecture and status of Phases 1–5.
- **[Enterprise Microsoft Teams Plan](docs/teams-plan.md)** — Architecture and security model of the Teams bridge.
- **[Memory Plan](docs/memory-plan.md)** — Design notes for cross-chat memory and dreams.
- **[Remote Multi-Host Template](docs/templates/AGENTS.md)** — Starter `AGENTS.md` for SSH/fts workspaces.
- **[Open Items](OPEN_ITEMS.md)** — Detailed build log, verification notes, and remaining follow-ups.
