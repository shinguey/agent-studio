---
name: agent-studio
description: "Drive Agent Studio's agent server from the command line with agentctl: list its workspaces and chats, hand a chat work and wait for its answer, read what a chat did, start commands in a chat and type into them. Use when the user asks to use Agent Studio, its agents or chats (by id or by @name), or agentctl."
---

# Agent Studio (agentctl)

Agent Studio runs coding agents in a server (`agent_server`): each workspace is a folder with its own agents, tools and rules; each chat is one agent's conversation. `agentctl` talks to that server. You can hand a chat work, wait for it, and read the result, as the user would in the app.

## Connect

`agentctl` uses `AGENT_SERVER` (default `ws://127.0.0.1:8787`) and `AGENT_TOKEN`, or `--server URL --token T` before the command. Run `agentctl help` for the full list; this installed binary is the authority on syntax.

Put `--json` before the command for machine-readable output (list, wait, read, new-chat, run, prompt).

## Find chats

```sh
agentctl --json list
```

Each chat has an `id`, maybe a `name` (`@reviewer`), a `title`, and a `state`:

- `idle`: nothing runs.
- `done`: idle, and a run finished that nobody has looked at.
- `working`: its agent is at work (`label` says on what).
- `waiting_approval` / `waiting_answer`: it waits for the user (a tool call to approve, questions). Do not answer these yourself unless the user told you to (`agentctl approve CHAT`, `agentctl answer CHAT ...`).

Every command that takes a CHAT_ID also takes a chat's name (`reviewer` or `@reviewer`). Name a chat you create so you can find it again:

```sh
agentctl --json new-chat WORKSPACE_ID --name reviewer
agentctl name CHAT_ID reviewer      # or "-" to remove it
```

Names: a lowercase letter, then up to 31 of a-z 0-9 _ -; unique on the server.

## Hand a chat work and wait for its answer

```sh
agentctl --json prompt --model claude-sonnet-5-5 --timeout 900 reviewer "Review the current diff and list only real problems."
```

With `--json` it prints only the end: `{"chat","name","title","state","label","cost","answer"}`. It returns when the chat is settled: idle, or waiting for the user (then `state` says which, and `answer` is what it said last). Exit code 2: the timeout passed (the chat keeps working; nothing was stopped).

`--no-wait` sends and returns at once. Then:

```sh
agentctl --json wait reviewer --timeout 900             # until idle or waiting for the user
agentctl --json wait reviewer --until idle --timeout 900
agentctl read reviewer --answer                         # its last answer only
agentctl read reviewer --last 20                        # its last messages, short
```

A prompt sent while the chat works is queued: its agent reads it at its next step. A timeout or a dropped connection does not prove a prompt was not delivered: `read` before you send it again.

`agentctl models` lists the model names; `agentctl stop CHAT` stops a run.

## Commands in a chat (background tasks)

Start a command in a chat's folder as a background task the chat's agent can see, wait for and type into:

```sh
agentctl --json run reviewer npm run dev        # {"chat":..,"task":N}
agentctl type reviewer N "yes"                  # a line to its input
agentctl type reviewer N --eof                  # close its input
```

Its end prompts no one. The chat's agent reads it with its own tools (task_output, task_wait, task_input).

## WorkBuddy & Enterprise Teams (Inbox, Goals, Toolbox, Routines, Teams)

`agentctl` also manages the higher-level WorkBuddy layer above individual workspaces (put `--json` before the command for JSON output):

```sh
# Passive workspace & global HQ inbox (with read receipts & zero-token roll-ups)
agentctl --json inbox list [WS|global|all] [--all]
agentctl inbox send Backend "Audit timeout" "Check api_client.py" --priority high
agentctl inbox read ID | start ID | done ID "outcome" | move ID WS | dismiss ID
agentctl inbox mode Backend off|observe|ask|auto --cost 1.0

# Long-term Goals & Meeting / Quick Capture triage
agentctl --json goal list
agentctl goal create "Reduce API Timeouts" --summary "Cut client latency"
agentctl goal task-add 1 "Audit api_client.py" --ws Backend --dispatch
agentctl capture --title "Weekly Sync" "Notes and action items..."

# Workspace lifecycle & isolation groups
agentctl workspace-meta WS --group work [--archive --exit-dream]
agentctl group-policy work --allow anthropic,openai --bridge default
agentctl move-chat CHAT TO_WS [--note NAME] [--inbox ID]
agentctl spinoff FROM_WS --chat CHAT --new "Q2-Launch" --handoff "Summary..."
agentctl memory-move FROM_WS project user NOTE_NAME...

# Personal Toolbox (zero-token runs), Scheduled Routines, Alerts, Microsoft Teams & M365
agentctl toolbox list [WS] | register ... | run [WS] NAME '{}' | promote WS NAME | export-skill [WS] NAME
agentctl routine list | set "Morning Briefing" --kind briefing --mode observe --hours 24 [--model M] | run ID | rm ID
agentctl alert show | set --enable --webhook URL | secret alert:WEBHOOK_TOKEN VAL | test
agentctl teams show | set --enable --tenant organizations --client-id ID --groups work [--calendar --mail-read --mail-draft --transcripts --prep-min 10] | auth [--channels] | poll | test
agentctl m365 prep | triage MEETING_ID TRANSCRIPT_ID [TITLE]

# WorkBuddy v2: Entrance, Templates, Global Search, Reminders, Model Tiers/Budget & Voice STT
agentctl entrance [--new] [--group work|personal]
agentctl templates list [WS] | save SLUG --title T [--pinned] BODY | rm SLUG
agentctl --json search QUERY [--limit 20]
agentctl reminder list | add "Title" [--kind reminder|waiting_on|promised] [--person NAME] [--in MIN] | done ID | snooze ID [MIN] | rm ID
agentctl budget show | set [--fast MODEL] [--strong MODEL] [--daily USD] [--monthly USD]
agentctl stt show | set [--enable|--disable] [--backend local_whisper|openai|gemini] [--bin PATH] [--model PATH] [--lang en] | transcribe FILE [--triage] [--workspace WS]
```

## Rules

- Act on the chats the user pointed you at, or the ones you made. Do not delete chats or workspaces you did not create, and do not stop someone else's run unless asked.
- Approvals and questions are the user's: report that a chat waits, do not approve for them unless they said so.
- Costs are real money: prefer a cheaper model when the user did not name one, and say what a run cost (`cost` in the JSON).
