# Long-term memory for LLM agents: state of the art (as of 2026-11-22)

Notes on sourcing. Items marked **[verified]** were read or snippet-confirmed in this research session (Nov 2026). Items marked **[prior knowledge, verify]** come from the researcher's background knowledge of the primary paper or post; the URL is the primary source, but the numbers were not re-checked in this session. Dates older than 2025 are labeled **(older)**.

## Q1. Product systems: how do Letta, Anthropic/Claude, ChatGPT, Gemini, Claude Code, Cursor, Windsurf and Codex consolidate and scope memory?

### Takeaway
By late 2026 every major product has converged on the same shape. A cheap writer saves notes during or right after a session. A slower **background or idle-time consolidation pass** then rewrites, merges and prunes those notes ("dreaming", sleep-time agents, Codex's "consolidation model", the Claude app's 24-hour synthesis). Memory is **scoped by project, workspace or repo by default**, with a separate global or user layer and no automatic merging across scopes. Coding agents store memory as **plain markdown files on the local machine**, with a small index that is always loaded and topic files read on demand.

### Cited Findings

**Anthropic: "dreaming" (Claude Managed Agents)**
- Announced May 6, 2026 at Code with Claude as a research preview for Claude Managed Agents. Between sessions, an agent reviews its own past work and improves the memory it carries forward. It does not fine-tune the model, and it leaves raw transcripts untouched. **[verified, secondary]** — [DEV Community explainer](https://dev.to/raxxostudios/what-claudes-dreaming-actually-does-memory-consolidation-explained-5ej1); [Inventive HQ](https://inventivehq.com/blog/claude-agents-dreaming-explained); [The New Stack](https://thenewstack.io/anthropic-agent-memory-dreaming/) (403 when fetched; the summary comes from the search snippet)
- Anthropic's engineering post "The components of agent memory" (Nov 6, 2026) sets out a **memory hierarchy**: transcripts (a searchable event log), then Claude-written notes, then representations such as wikis and index pages, then injected context loaded at every session start. Dreaming moves information between these layers. **[verified]** — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- What dreaming does in that post: it checks notes against transcripts and rewrites wrong ones (Pokémon example), creates and merges wiki pages, repoints dangling links (9 fixed in one pass), builds index pages, and changes what gets injected at session start. Notes are tagged *confirmed* or *unconfirmed*. **[verified]** — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- Numbers from the post: in a wiki-building task, the share of graded criteria met rose from 13% to 48% as dreaming scaled from 2 to 128 sessions. Giving each contract page its own agent (single writer) instead of a shared table raised facts preserved from 41/57 to 57/57, because concurrent writers had "overwritten one another's work." **[verified]** — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- Pitfalls the post names: wrong or drifted notes get trusted later; over-recording (Sonnet 3.7 wrote 413 memory files and earned 1 badge, while a newer model wrote about 10 and earned 4); injected memory costs tokens and spreads errors into every session; one wiki grew to 1.77 times its source corpus; "record only failures" rules reduced gains for strong models; checking every memory continuously "might not be practical". The post gives no concrete trigger schedule and no human-review step. **[verified]** — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- Sources disagree on human review. The New Stack snippet says Anthropic's presentation "proposes memory updates for human review" and that critics warn dreaming "could quietly turn bad habits into permanent policy". The engineering post itself describes no review step. **[verified, conflicting]** — [The New Stack](https://thenewstack.io/anthropic-agent-memory-dreaming/) vs [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)

**Claude Code: auto memory and "Auto Dream"**
- Auto memory is on by default. It is stored per git repo at `~/.claude/projects/<project>/memory/` and shared by all worktrees and subdirectories of the repo. It is machine-local, not synced, and exempt from transcript retention cleanup. **[verified]** — [Claude Code docs: memory](https://code.claude.com/docs/en/memory)
- Layout: a `MEMORY.md` index (one line per memory) plus one topic file per memory. Only the first **200 lines or 25KB** of `MEMORY.md` load at session start; topic files are read on demand with file tools. When the index nears the limit, the harness tells Claude to "keep one line per entry, move detail into topic files, and merge or drop stale entries". Past the limit, the write still succeeds but returns an error asking for a rewrite. **[verified]** — [Claude Code docs](https://code.claude.com/docs/en/memory)
- Four memory `type`s are kept in frontmatter: `user`, `feedback`, `project` and `reference`. Claude skips anything it can derive from the code or git, and anything already in CLAUDE.md. **[verified]** — [Claude Code docs](https://code.claude.com/docs/en/memory)
- Scope layering: CLAUDE.md is **written by humans** at the managed/org, user, project and local levels; path-scoped `.claude/rules/` load only for matching files; auto memory is **written by Claude**. Subagents can have their own separate memory directory, and the main conversation's auto memory is not loaded into subagents (forks excepted). `autoMemoryDirectory` or `CLAUDE_CODE_PROJECT_DIR_NAME` can redirect several repos into one shared memory directory. Memory is "context, not enforced configuration"; enforcement needs hooks. **[verified]** — [Claude Code docs](https://code.claude.com/docs/en/memory)
- "Auto Dream" was spotted around March 2026. Per third-party accounts it triggers once 24 hours have passed since the last consolidation **and** at least 5 sessions have accumulated, and `/dream` forces a run. Sources disagree on whether it has rolled out (server-side flag vs unreleased). **[verified, secondary, unconfirmed by docs]** — [V025 toolkit note](https://visitrans.github.io/V025-claude-toolkit/ai-updates/2026-03-29-claude-code-dream-memory-consolidation/); [Level Up Coding](https://levelup.gitconnected.com/your-ai-coding-agent-now-needs-sleep-heres-what-dream-actually-does-81d32977ec25); [Tessl](https://tessl.io/blog/anthropic-tests-auto-dream-to-clean-up-claudes-memory/)

**Claude app (claude.ai) memory**
- There are three pools: one shared pool for non-project chats, **a separate memory per Project** (no toggle to read global memory, no merge between projects), and none for incognito chats. Memory is a periodic **synthesis updated within about 24 hours** of chats being created, modified or deleted. **[verified, secondary]** — [fast.io guide](https://fast.io/resources/claude-memory-guide/); [toolpod](https://toolpod.dev/blog/claude-memory-continuity-projects); [memx](https://memx.app/blog/claude-memory-vs-projects-one-brain/)
- The API "memory tool" (Sept 2025) is a client-side `/memories` file directory the model reads and writes through tool calls. It pairs with context editing, and the developer owns the storage. **[prior knowledge, verify]** — [Anthropic: context management](https://www.anthropic.com/news/context-management)

**Letta (MemGPT lineage)**
- Sleep-time agents shipped in Letta 0.7.0 (April 2025). A primary agent and a sleep-time agent are created together and **share memory blocks**, and the sleep-time agent edits those blocks asynchronously. Letta recommends a fast model for the primary agent and a stronger model for the sleep-time agent. The docs label the feature experimental. **[verified]** — [Letta blog: sleep-time compute](https://letta.com/blog/sleep-time-compute); [Letta docs: sleeptime](https://docs.letta.com/guides/agents/architectures/sleeptime/index.md)
- Community guidance: deduplicate on every run, do a light consolidation at session end, and do a full reorganization weekly; consolidation can use cheaper models. **[verified, community, not official]** — [Letta forum](https://forum.letta.com/t/sleeptime-agents-for-memory-consolidation-best-practices-guide/154)
- Letta Code has separate "dream" subagents, distinct from the server's `enable_sleeptime`, and the docs say not to mix the two. **[verified, snippet only; page 404 on fetch]** — [Letta Code memory docs](https://docs.letta.com/letta-code/memory/index.md)

**OpenAI: ChatGPT memory, Pulse, Codex**
- ChatGPT Pulse (Sept 25, 2025, initially Pro on mobile): **overnight research** built from memory, chat history, card feedback (thumbs up or down), user curation, and optionally Gmail and Calendar. It delivers a morning set of cards that are ephemeral (that day only unless saved), with safety filtering on topics. It requires saved memories and chat-history reference to be on. **OpenAI's help center now says Pulse is being retired and "proactive updates move into scheduled tasks."** **[verified]** — [OpenAI: Introducing Pulse](https://openai.com/index/introducing-chatgpt-pulse/); [Help: ChatGPT Pulse](https://help.openai.com/en/articles/12293630-chatgpt-pulse)
- ChatGPT memory has two layers: "saved memories" (explicit facts) and "reference chat history" (implicit, April 2025). Projects can be set to "project-only memory" (Aug or Sept 2025), which isolates a project from global memory. **[prior knowledge, verify]** — [OpenAI: Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq)
- Codex memories: two model-driven stages, **per-chat extraction** (`memories.extract_model`) and **global consolidation** (`memories.consolidation_model`). They run in the background **after a chat has been idle long enough**, skipping active or short sessions. With `memories.disable_on_external_context`, chats that used MCP, web search or tool search are excluded, which reduces untrusted-input contamination. Secrets are redacted from memory fields. A pass is skipped when remaining rate-limit percentage drops below `min_rate_limit_remaining_percent`. Storage is in `~/.codex/memories_v2/`, local to the machine. `/memories` gives per-chat control over both using and generating memories. The docs do not say whether memory is scoped per project. **[verified]** — [Codex memories docs](https://learn.chatgpt.com/docs/customization/memories?surface=app)

**Google Gemini**
- "Personal context", which learns from past chats, launched in August 2025 and is on by default. Past Chats reached free users globally in February 2026. In March 2026 "past chats" was renamed "memory" and memory **import from other AI apps** was added. In June 2026 Gemini Live started using memories plus some connected apps. Controls live under Personal Intelligence settings, and Temporary Chats bypass memory. **[verified, mostly snippets]** — [9to5Google Aug 2025](https://9to5google.com/2025/08/13/gemini-personal-context/); [9to5Google Feb 2026](https://9to5google.com/2026/02/26/gemini-past-chats-free/); [Google blog: switch to Gemini](https://blog.google/innovation-and-ai/products/gemini-app/switch-to-gemini-app/); [Android Authority](https://www.androidauthority.com/gemini-live-memory-personal-intelligence-3679235/); [Google blog: Temporary Chats](https://blog.google/products/gemini/temporary-chats-privacy-controls/)

**Cursor and Windsurf**
- Cursor Memories: a **sidecar model observes chats** and extracts project-scoped memories, which surface as rules under Settings → Rules. Earlier versions asked the user to approve memories. Note that a third-party guide claims Cursor does not document a memory store, which conflicts with Cursor's own memories page. **[verified, snippet]** — [Cursor docs: memories](https://docs.cursor.com/context/memories); [flaviocopes](https://flaviocopes.com/ai-glossary/agent-memory/)
- Windsurf Cascade memories: created mid-conversation when the agent judges something worth keeping. They are **tied to the workspace** (not visible in other workspaces), stored locally in `~/.codeium/windsurf/memories/`, not committed to the repo, and cost no credits. They are separate from human-written Rules. **[verified, snippet]** — [Windsurf docs: memories](https://docs.windsurf.com/windsurf/cascade/memories.md)

### Inferences
- Two-speed memory is now standard: a fast writer (in session or at session end) plus a slow consolidator (idle, nightly, or N sessions plus a time threshold). Claude Code's "24h + 5 sessions" gate and Codex's "idle long enough + rate-limit headroom" gate are concrete triggers worth copying.
- The common scoping pattern is a **hard default of project or workspace isolation**, a small user-global layer for preferences, and **no automatic cross-scope merging**. Sharing across scopes is opt-in by configuration (Claude Code `autoMemoryDirectory`) or by an explicit tool or action.
- Production systems separate human-authored instructions (CLAUDE.md, Rules) from agent-authored memories, and they give the human-authored layer priority.
- Proactive feeds are moving from always-on overnight cards (Pulse) toward user-scheduled tasks. That suggests users prefer to set up proactive work explicitly rather than receive feeds they never asked for.

### Gaps
- No primary Anthropic doc confirming Claude Code "Auto Dream" trigger rules or rollout state was found. Those details are from third parties.
- ChatGPT memory internals and the project-only memory details were not re-verified this session.
- Gemini's consolidation mechanism (whether it summarizes periodically or retrieves directly) is not publicly documented.
- Cursor's current (2026) memory behavior, including whether approval is still required, is unclear.

## Q2. Research papers: mechanisms (A-MEM, MemGPT/Letta, Mem0, MemOS, Zep/Graphiti, LightMem, Memory-R1, ReasoningBank, AWM, sleep/consolidation, 2026 work)

### Takeaway
The research divides into four groups. **Store structure** covers MemGPT tiers, A-MEM's Zettelkasten notes, and Zep's bi-temporal knowledge graph. **Write operations** covers Mem0's and Memory-R1's ADD/UPDATE/DELETE/NOOP. **Experience and strategy memory** covers AWM, ReasoningBank and ACE playbooks. **Offline consolidation**, the 2025–2026 frontier, covers sleep-time compute, LightMem's sleep-time update, and the 2026 learned consolidators Auto-Dreamer and MemDream. The 2026 trend is to train the consolidator itself with RL and to make dreaming *probe* memory for retrieval failures.

### Cited Findings

**Foundational (older)**
- **MemGPT (2023, older):** an OS-style virtual context with main context (core memory blocks) plus archival and recall storage. The agent pages data in and out by function calls and edits its own memory blocks. **[prior knowledge, verify]** — [arXiv 2310.08560](https://arxiv.org/abs/2310.08560)
- **Agent Workflow Memory (Sept 2024, older):** induces reusable *workflows* (sub-routines) from past trajectories, offline or online, and adds them to memory. Reported relative gains were about 24.6% on Mind2Web and 51.1% on WebArena. **[prior knowledge, verify]** — [arXiv 2409.07429](https://arxiv.org/abs/2409.07429)
- **ProactiveBench / Proactive Agent (Oct 2024, ICLR 2025):** infers tasks from observed user activity and proposes help unprompted. It has 6,790 training events across coding, writing and daily life. A fine-tuned model reached 66.47% F1. **[verified]** — [arXiv 2410.12361](https://arxiv.org/abs/2410.12361)

**2025**
- **Zep / Graphiti (Jan 2025):** a temporal knowledge graph with episode, semantic-entity and community subgraphs. Edges are **bi-temporal** (valid time and ingestion time). When a new fact contradicts an old one, the old edge is **invalidated rather than deleted**, so history stays queryable. Reported results were 94.8% vs 93.4% (MemGPT) on DMR, and up to 18.5% accuracy gains with about 90% lower latency on LongMemEval. **[prior knowledge, verify]** — [arXiv 2501.13956](https://arxiv.org/abs/2501.13956); [Graphiti GitHub](https://github.com/getzep/graphiti)
- **A-MEM (Feb 2025):** Zettelkasten-style atomic notes, each with an LLM-generated description, keywords, tags and embedding. When a new note arrives the system **links** it to related notes and **evolves** them, rewriting the older notes' context and tags. **[prior knowledge, verify]** — [arXiv 2502.12110](https://arxiv.org/abs/2502.12110)
- **Sleep-time compute (Letta/Berkeley, Apr 2025):** the model "thinks" about the context offline, before any queries, and precomputes inferences. It reported about 5x less test-time compute at equal accuracy on Stateful GSM-Symbolic and AIME, accuracy gains of up to about 13–18% when scaled, and about 2.5x lower cost per query when several queries share one context. **[prior knowledge, verify]** — [arXiv 2504.13171](https://arxiv.org/abs/2504.13171); [Letta blog](https://letta.com/blog/sleep-time-compute)
- **Mem0 (Apr 2025):** extracts candidate facts and compares each with similar existing memories. An LLM picks **ADD / UPDATE / DELETE / NOOP**, which is the conflict-resolution primitive. A graph variant (Mem0g) also exists. It reported about 26% relative improvement over OpenAI memory on LoCoMo (LLM-judge), about 91% lower p95 latency and about 90% fewer tokens than full context. Memories can be scoped by `user_id`, `agent_id` and `run_id`. **[prior knowledge, verify]** — [arXiv 2504.19413](https://arxiv.org/abs/2504.19413); [Mem0 GitHub](https://github.com/mem0ai/mem0)
- **MemOS (May–July 2025):** memory treated as an OS resource. A unified "MemCube" covers plaintext, activation (KV-cache) and parametric (LoRA) memory, with provenance, versioning, access control and lifecycle scheduling, including migration between memory types. **[prior knowledge, verify]** — [arXiv 2507.03724](https://arxiv.org/abs/2507.03724)
- **Memory-R1 (Aug 2025):** an RL-trained (PPO/GRPO) Memory Manager that chooses ADD/UPDATE/DELETE/NOOP, plus an Answer Agent that "distills" retrieved memories before answering. It trained on only about 152 QA pairs and beat Mem0-style baselines on LoCoMo. **[prior knowledge, verify]** — [arXiv 2508.19828](https://arxiv.org/abs/2508.19828)
- **ReasoningBank (Google, Sept 2025):** distills **generalizable reasoning strategies from both successes and failures**, judged by the agent itself, into title/description/content items that are retrieved for new tasks. Memory-aware test-time scaling (MaTTS) generates diverse experiences that feed the bank. It reported gains on WebArena and SWE-Bench-Verified. **[prior knowledge, verify]** — [arXiv 2509.25140](https://arxiv.org/abs/2509.25140)
- **ACE: Agentic Context Engineering (Oct 2025):** a generator, reflector and curator maintain an evolving "playbook" through **incremental delta updates** rather than full rewrites. This avoids "brevity bias" and "context collapse", where iterative rewriting erodes detail. It reported about 10.6% gains on agent benchmarks. **[prior knowledge, verify]** — [arXiv 2510.04618](https://arxiv.org/abs/2510.04618)
- **LightMem (Oct 2025):** modeled on Atkinson–Shiffrin stages. A sensory pre-compression filter feeds topic-aware short-term grouping and summarization, and long-term memory gets a **"sleep-time" offline update** that is decoupled from inference. It reported large reductions in tokens and API calls at equal or better LongMemEval accuracy. **[prior knowledge, verify]** — [arXiv 2510.18866](https://arxiv.org/abs/2510.18866)
- **MemEvolve (Dec 2025):** meta-evolution of the memory system architecture itself. **[verified, title only]** — [arXiv 2512.18746](https://arxiv.org/abs/2512.18746)

**2026**
- **Auto-Dreamer (May 2026, NeurIPS 2026):** a **learned offline consolidator** that acts as the slow counterpart to a fast per-session writer. Given a region of a typed memory bank, it uses bounded tools to search memory, inspect entries, **trace them back to raw source trajectories**, and write replacement memories. It is trained with GRPO, with a reward that combines task performance and a **counterfactual-utility term (random memory masking) that penalizes redundant entries**. It matched or beat the strongest baselines on ALFWorld, ScienceWorld and WebArena with substantially smaller memory banks, and transferred across domains. Reviewers raised the compute cost of the 14B consolidator; the authors argued that end-to-end compute was still the lowest. **[verified]** — [arXiv 2605.20616](https://arxiv.org/abs/2605.20616); [NeurIPS poster](https://neurips.cc/virtual/2026/poster/152534)
- **MemDream (2026):** an offline "dream" cycle with Dreamer, Analyst and Consolidator agents. The memory **generates probe queries against itself** to find facts that are stored but not retrievable (fragmented, buried or diluted) and repairs them. It reported +3.98 F1 on LoCoMo and +9.1 on MemoryAgentBench over the best baselines. **[verified, snippet]** — [arXiv 2609.34545](https://arxiv.org/abs/2609.34545)
- **MemMA (2026):** a similar probe → verify → repair loop applied while memory is being built. **[verified, snippet]** — [arXiv 2603.18718](https://arxiv.org/abs/2603.18718)
- **MindMemOS (2026):** a portable, self-evolving memory layer that studies dreaming for **resolving memory conflicts**. **[verified, snippet]** — [arXiv 2608.12428](https://arxiv.org/abs/2608.12428)
- **MemCodex (2026):** self-programming **hierarchical** memory. **[verified, title only]** — [arXiv 2609.39765](https://arxiv.org/abs/2609.39765)
- **"Learning to forget: sleep-inspired memory consolidation for resolving proactive interference in LLMs" (2026):** sleep-style consolidation as a way to resolve old memories interfering with new ones. **[verified, cited reference only]** — [arXiv 2603.14517](https://arxiv.org/abs/2603.14517)
- **"The Sleeping Agent" (2026):** an analysis of what gist-based context compression loses. **[verified, title]** — [arXiv 2608.11775](https://arxiv.org/abs/2608.11775)
- **ProAgentBench (Feb 2026):** a benchmark for proactive service agents. It argues that proactive agents need *pre-interaction* context, meaning what the user was doing before asking. **[verified, snippet]** — [arXiv 2602.04482](https://arxiv.org/abs/2602.04482)
- **Surveys (2026):**
  - "Memory in the Age of AI Agents" — [arXiv 2512.13564](https://arxiv.org/abs/2512.13564)
  - "Rethinking Memory Mechanisms of Foundation Agents in the Second Half" — [arXiv 2602.06052](https://arxiv.org/abs/2602.06052)
  - "Memory for Autonomous LLM Agents: Mechanisms, Evaluation, and Emerging Frontiers" — [arXiv 2603.07670](https://arxiv.org/abs/2603.07670). It argues that scheduled offline consolidation during idle time balances over-storage against forgetting.
  - "Hitchhiker's Guide to Agentic AI" — [arXiv 2606.24937](https://arxiv.org/abs/2606.24937). It describes dreaming as a scheduled, asynchronous background process.

  **[verified, snippets]**

### Inferences
- For an app, the cheapest high-value recipe combines Mem0-style write ops (ADD/UPDATE/DELETE/NOOP against the top-k similar memories), Zep-style **invalidate-don't-delete** with timestamps, and an idle-time consolidator that, like Auto-Dreamer, **traces notes back to source transcripts** before rewriting them.
- MemDream's self-probing is a practical idea for an idle-time job: generate likely future questions, check whether memory answers them, and repair the gaps.
- Experience memory (AWM, ReasoningBank, ACE) is a different memory type from user facts. It stores "how to do X here" strategies and lessons from failures, and it fits coding agents well.

### Gaps
- Benchmark numbers marked [prior knowledge] were not re-fetched. The report writer should treat them as approximate.
- No paper was found that specifically studies **splitting or merging memory across projects or workspaces**. The closest are MemOS's access control and migration, Mem0's user/agent/run scoping, and hierarchical-memory papers such as MemCodex.

## Q3. Design patterns: consolidation jobs, conflict resolution, decay, scoping and cross-scope retrieval, human review queues, proactive to-dos

### Takeaway
A defensible design has five parts. (1) An append-only raw log, never mutated. (2) Small typed notes with provenance and confirmed or unconfirmed status. (3) A tiny always-loaded index plus on-demand topic files. (4) Idle-triggered consolidation that dedupes, merges, invalidates and prunes, preferably as *proposals* in a review queue for anything that changes behavior. (5) Project scope by default, a user-global layer for preferences, and explicit, attributed cross-scope lookups.

### Cited Findings
- **Layered store with immutable source.** Keep transcripts as the untouched record and let higher layers (notes, wiki, injected context) be rewritten by consolidation. — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory); [Inventive HQ](https://inventivehq.com/blog/claude-agents-dreaming-explained)
- **Small always-loaded index plus lazy topic files.** Use a hard budget of 200 lines or 25KB for the index, with harness-enforced reminders to merge or drop stale entries. — [Claude Code docs](https://code.claude.com/docs/en/memory)
- **Typed memories.** Claude Code uses user, feedback, project and reference types, and skips anything derivable from code. Auto-Dreamer uses a typed memory bank. — [Claude Code docs](https://code.claude.com/docs/en/memory); [Auto-Dreamer](https://arxiv.org/abs/2605.20616)
- **Consolidation triggers:**
  - Claude Code Auto Dream (third-party report): 24 hours since the last run plus at least 5 new sessions, or a manual `/dream`. — [V025 note](https://visitrans.github.io/V025-claude-toolkit/ai-updates/2026-03-29-claude-code-dream-memory-consolidation/)
  - Codex: after the thread has been idle, and only when there is rate-limit headroom. — [Codex docs](https://learn.chatgpt.com/docs/customization/memories?surface=app)
  - Claude app: synthesis within 24 hours. — [fast.io](https://fast.io/resources/claude-memory-guide/)
  - Pulse: nightly. — [OpenAI help](https://help.openai.com/en/articles/12293630-chatgpt-pulse)
  - Letta community: dedupe every run, light pass at session end, full reorganization weekly. — [Letta forum](https://forum.letta.com/t/sleeptime-agents-for-memory-consolidation-best-practices-guide/154)
- **Model split.** Use a cheap, fast model in the foreground and a stronger, slower one for background consolidation (Letta), or train a dedicated consolidator (Auto-Dreamer). — [Letta blog](https://letta.com/blog/sleep-time-compute); [Auto-Dreamer](https://arxiv.org/abs/2605.20616)
- **Conflict resolution:**
  - An LLM chooses ADD/UPDATE/DELETE/NOOP against similar memories (Mem0, Memory-R1). — [Mem0](https://arxiv.org/abs/2504.19413); [Memory-R1](https://arxiv.org/abs/2508.19828)
  - Bi-temporal edge invalidation (Zep). — [Zep](https://arxiv.org/abs/2501.13956)
  - Check notes against transcripts and tag them confirmed or unconfirmed. — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
  - **Single writer per memory unit**, which fixed concurrent-overwrite loss (41/57 → 57/57). — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- **Decay and forgetting:**
  - Auto-Dreamer's counterfactual-utility reward (masking memories to measure their value) is a principled pruning signal. — [Auto-Dreamer](https://arxiv.org/abs/2605.20616)
  - Anthropic suggests tuning upkeep by how often memories are accessed. — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
  - Pulse cards expire daily unless saved. — [OpenAI help](https://help.openai.com/en/articles/12293630-chatgpt-pulse)
  - Sleep-inspired forgetting to reduce interference. — [arXiv 2603.14517](https://arxiv.org/abs/2603.14517)
- **Avoid wholesale rewrites.** Use incremental delta edits to avoid context collapse and brevity bias. — [ACE arXiv 2510.04618](https://arxiv.org/abs/2510.04618) [prior knowledge, verify]
- **Scoping:**
  - Per repo, shared across worktrees (Claude Code); per workspace (Windsurf); per Project with no global bleed (Claude app); project-only memory (ChatGPT). — [Claude Code docs](https://code.claude.com/docs/en/memory); [Windsurf docs](https://docs.windsurf.com/windsurf/cascade/memories.md); [fast.io](https://fast.io/resources/claude-memory-guide/)
  - Per-subagent memory directories, not inherited by subagents. — [Claude Code docs](https://code.claude.com/docs/en/memory)
  - Scope keys such as user_id, agent_id and run_id (Mem0). — [Mem0 GitHub](https://github.com/mem0ai/mem0) [prior knowledge, verify]
- **Cross-scope sharing is explicit.** It happens only through a config redirect (`autoMemoryDirectory`, `CLAUDE_CODE_PROJECT_DIR_NAME`), memory import from other apps (Gemini, March 2026), or Anthropic's shared log coordinating 128 sessions. — [Claude Code docs](https://code.claude.com/docs/en/memory); [Google blog](https://blog.google/innovation-and-ai/products/gemini-app/switch-to-gemini-app/); [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- **Human review.**
  - Every system exposes memory as editable plain files or a settings list: Claude Code `/memory`, Codex `/memories` (per-chat control over generating or using memories), and Cursor rules.
  - Anthropic's dreaming presentation reportedly proposes memory updates for human review.
  - Pulse used thumbs up or down plus curation as a feedback loop.

  — [Claude Code docs](https://code.claude.com/docs/en/memory); [Codex docs](https://learn.chatgpt.com/docs/customization/memories?surface=app); [The New Stack](https://thenewstack.io/anthropic-agent-memory-dreaming/); [OpenAI Pulse](https://openai.com/index/introducing-chatgpt-pulse/)
- **Proactive to-dos:**
  - Pulse built overnight cards from memory, chats, feedback and connected apps, and is now being folded into scheduled tasks. — [OpenAI help](https://help.openai.com/en/articles/12293630-chatgpt-pulse)
  - ProactiveBench frames proactivity as inferring tasks from activity, measured by an accept/reject F1. — [arXiv 2410.12361](https://arxiv.org/abs/2410.12361)
  - ProAgentBench stresses pre-interaction context. — [arXiv 2602.04482](https://arxiv.org/abs/2602.04482)

### Inferences
- For a multi-workspace agent app, a concrete pattern looks like this. The idle consolidator runs per workspace, gated on "N new sessions and T hours and budget headroom". It emits (a) silent low-risk edits such as dedup, link fixes and index trims, and (b) **proposals** in a review inbox, covering promoting a note to global scope, deleting or contradicting a confirmed memory, and suggested next tasks. Accepting or rejecting a proposal is the training signal, as in ProactiveBench's accept/reject framing and Pulse's thumbs.
- Promoting a memory from project to global scope should require evidence that it holds in two or more workspaces, or a user confirmation. Cross-workspace retrieval should return results labeled with their source scope rather than silently merging them.
- Proactive task suggestions should be ephemeral by default (expiring like Pulse cards) and become durable only when accepted.

### Gaps
- No published product or paper describes a full human-review queue UI for proposed memories with acceptance-rate metrics. Cursor's earlier approval prompt is the closest example and was not re-verified.
- No public data was found on how many proactive suggestions users accept in production (Pulse metrics were not published).

## Q4. Known pitfalls: memory poisoning, drift, privacy, cost

### Takeaway
The main risks are: (1) **poisoning through ordinary interaction**, where the agent writes attacker-shaped memories itself and the poison then persists across sessions and scopes; (2) **self-reinforcing drift**, where consolidation makes a wrong note or bad habit permanent; (3) **bloat and over-recording** eating context and adherence; (4) **privacy and scope leakage** across projects or users; (5) background compute cost.

### Cited Findings
- **MINJA (Mar 2025):** query-only memory injection. The attacker never touches the store; the agent stores the malicious records itself. Injection succeeded 98.2% of the time and attacks 76.8%. — [arXiv 2503.03704](https://arxiv.org/abs/2503.03704)
- **Defenses are weak.** A 2026 study finds detection-based moderation (such as Llama Guard) and memory sanitization "largely ineffective against MINJA" because the injected reasoning is plausible. In an EHR setting, poisoning redirected patient-record lookups. — [arXiv 2601.05504](https://arxiv.org/abs/2601.05504)
- **AgentPoison (2024, older):** direct poisoning of memory or the knowledge base with trigger-based backdoors. — [arXiv 2407.12784](https://arxiv.org/abs/2407.12784) [prior knowledge, verify]
- **"Benign Alone, Harmful Together" (2026):** exploits *experience composition* in self-evolving agents. Individually harmless memories combine into harmful behavior, which matters for consolidators that merge notes. — [arXiv 2608.01759](https://arxiv.org/abs/2608.01759) [verified, title]
- **Mitigation in practice.** Codex can exclude chats that used MCP, web or tool search from memory generation, and it redacts secrets. — [Codex docs](https://learn.chatgpt.com/docs/customization/memories?surface=app)
- **Drift and bad habits made permanent.**
  - Critics warn dreaming "could quietly turn bad habits into permanent policy". — [The New Stack](https://thenewstack.io/anthropic-agent-memory-dreaming/)
  - Wrong or drifted notes get trusted; an incorrect injected note "can be carried into every session". — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
- **Bloat.**
  - 413 memory files and 1 badge, and a wiki 1.77 times the size of its source. Longer instruction files reduce adherence. — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory); [Claude Code docs](https://code.claude.com/docs/en/memory)
  - ACE's "context collapse" when rewriting iteratively. — [arXiv 2510.04618](https://arxiv.org/abs/2510.04618) [prior knowledge, verify]
- **Privacy.**
  - Gemini's memory is on by default, chat deletions take effect with a delay, and Temporary Chats exist as an opt-out. — [9to5Google](https://9to5google.com/2025/08/13/gemini-personal-context/); [Google support](https://support.google.com/gemini/answer/16598469?hl=en-GB)
  - Pulse made connected-app access opt-in and safety-filtered topics. — [OpenAI help](https://help.openai.com/en/articles/12293630-chatgpt-pulse)
  - Codex advises reviewing memory files before sharing the Codex home directory. — [Codex docs](https://learn.chatgpt.com/docs/customization/memories?surface=app)
  - Claude Code will not load auto memory from a directory chosen by a repo-supplied settings file under `blockReadsOutsideWorkingDirectories`, which guards against a malicious repo redirecting memory. — [Claude Code docs](https://code.claude.com/docs/en/memory)
- **Cost.**
  - "Maintaining representations requires compute"; checking every memory continuously is impractical. — [Anthropic Engineering](https://anthropic.com/engineering/components-of-agent-memory)
  - Codex skips passes when rate-limit headroom is low. — [Codex docs](https://learn.chatgpt.com/docs/customization/memories?surface=app)
  - Reviewers questioned the cost of Auto-Dreamer's 14B consolidator. — [Auto-Dreamer](https://arxiv.org/abs/2605.20616)
  - Sleep-time compute pays off mainly when several queries reuse one context (amortization). — [arXiv 2504.13171](https://arxiv.org/abs/2504.13171) [prior knowledge, verify]

### Inferences
- Consolidators should treat tool outputs, web content and other workspaces' content as **untrusted**. They should keep provenance (which session and turn produced a note) and never promote content from untrusted sources to global or injected memory without review. Codex's exclusion of external-context chats is a cheap version of this.
- Merging notes across scopes raises the risk that several harmless notes combine into something harmful ("Benign Alone, Harmful Together"), so cross-scope merges are a good place to require human review.
- Budget-gate the background jobs (token caps, rate-limit headroom, idle-only) and make them resumable.

### Gaps
- No quantitative production data was found on memory drift rates or on how often users correct memories.
- Specific published attacks on *sleep-time consolidation* pipelines (as opposed to online memory writes) were not found. The risk is inferred.
