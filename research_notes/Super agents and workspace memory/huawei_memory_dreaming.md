# Huawei phone AI long-term memory, "dreaming", and workspace-memory splitting

Research date: 2026-11-22. About 15 searches and fetches, in Chinese and English. Bottom line: **no source found** names a Huawei product "Starlight o1 pro" or 星光, and none describes Huawei (a) proposing to split workspace memory, (b) reading across workspace memories, or (c) "dreaming" that proposes to-dos for the user to approve and then works on them. The nearest real things are Huawei's Xiaoyi memory (小艺记忆, now 小艺帮记), the HarmonyOS 7 "Agentic self-evolving architecture", 小艺Claw (built on OpenClaw), and the openJiuwen community's AutoDreaming memory engine. Outside Huawei, OpenClaw Dreaming and Anthropic Dreams / AutoDream are the closest designs.

## 1. What is the product (name, device, date, announcer)?

### Takeaway
"Starlight o1 pro" matches no Huawei product in any source found. Huawei's phone AI is 小艺 (Xiaoyi; Celia overseas). Its 2026 milestones: HarmonyOS 7 at HDC 2026 (June 2026), the Mate 90 launch (1 Oct 2026), and 小艺Claw, an OpenClaw-based 24/7 agent mode inside the Xiaoyi app.

### Cited Findings
- Search for 星光 together with 小艺, 智能体 or 记忆 returned nothing that ties the name to Huawei AI — [search, no match; e.g. Huawei Xiaoyi page](https://consumer.huawei.com/cn/mobileservices/celia/)
- HDC 2026 (June 12–14, Dongguan) introduced HarmonyOS 7. Xiaoyi became a "system-level agent" with long-term memory, autonomous learning and "reflection", through what Huawei calls an "Agentic Self-Evolving Architecture" — [lavx news](https://news.lavx.hu/article/harmonyos-7-turns-xiaoyi-into-a-system-level-ai-agent-but-the-real-test-is-third-party-adoption); [SCMP](https://www.scmp.com/tech/article/3356952/huawei-arms-harmonyos-2000-ai-agents-challenge-apple)
- At HDC2026 the Xiaoyi features listed were 小艺伴随式AI, 小艺看世界, 小艺修图, 小艺简报, 小艺帮接, 小艺帮记 and A2A agent collaboration, along with the HMAF 2.0 agent framework — [eastmoney](https://finance.eastmoney.com/a/202606123770119498.html); [163](https://c.m.163.com/news/a/KVG0KTN0051189P5.html)
- IT之家 says the upgraded 小艺智慧大脑, built on the Agentic self-evolving architecture, does "快慢思考融合，记忆与自主学习，反思与进化". It needs HarmonyOS 6.0+ and is rolling out gradually — [IT之家](https://www.ithome.com/0/982/246.htm)
- Mate 90 series launch: sales opened 1 Oct 2026, from 5999 yuan. 小艺帮记 was highlighted and syncs saved content from 50+ apps; Xiaoyi was described as a "个人专属智能体" — [Huawei event page](https://consumer.huawei.com/cn/press/events/2026/huawei-mate-90-series-and-all-scenario-new-product-launch-event/); [sina](https://t.cj.sina.com.cn/articles/view/1651428902/626ece2602001kcmo)
- 小艺Claw is described as "华为基于开源 AI 智能体 OpenClaw推出的专属智能体功能". You create it in the Xiaoyi app's "OpenClaw 模式" as a 7×24 assistant that works across phone, PC and car. It "自主学习用户习惯" and has "主动执行能力". The page describes no memory mechanism — [ai-bot.cn](https://ai-bot.cn/xiaoyiclaw/)
- Developer blogs say HarmonyOS 7 embeds Pangu 6.0 and lists "超强记忆 跨场景记忆" among Xiaoyi's four abilities. These are unofficial — [juejin](https://juejin.cn/post/7670034485262237711)

### Inferences
- "Starlight" may be a mistranslation or mishearing, for example of 星河 (HarmonyOS NEXT branding) or 星闪 (NearLink), or a third-party app. "o1 pro" sounds like an OpenAI model name, not Huawei. The feature set the user describes (workspace memory split, cross-workspace access, dreaming that proposes to-dos) matches OpenClaw / Claude Code style agent tools more closely than anything Huawei has documented.

### Gaps
- No primary source for "Starlight o1 pro". The user should give a screenshot, link or the Chinese name.
- No Huawei primary document (developer.huawei.com, HDC session recordings) on how the HarmonyOS 7 memory works internally was found.

## 2. How is Xiaoyi memory organized? Is there splitting into separate spaces?

### Takeaway
Officially, Xiaoyi memory is a typed personal store, not a set of project or workspace spaces. The types are dates, ID cards, addresses, orders, events, plus summarized profile, preference and goal entries. It is filled from conversation, images, screen recognition and app sync, and you browse it on a memory home page. No source mentions spaces, workspaces, or splitting.

### Cited Findings
- 小艺记忆 was renamed 小艺帮记 from 小艺App 11.5.2.300 and works on HarmonyOS 5.0+ phones and tablets. Manually saved types: important dates, ID cards, addresses, orders, events. Summary types: personal info, preferences, goals — [Huawei support](https://consumer.huawei.com/cn/support/content/zh-cn16010214/)
- Sources of memories: conversation ("记一下妈妈的生日是8月5日"), image upload, screen recognition, calendar and Huawei-account sync — [Huawei support](https://consumer.huawei.com/cn/support/content/zh-cn16010214/)
- About 2 minutes after a conversation ends, Xiaoyi writes a summary of what it judged worth remembering. The user can view and delete it on the memory home page, filtered by type. Limits: 1000 events and 100 per other type. Deleting ID-card memories requires the lock-screen password — [Huawei support](https://consumer.huawei.com/cn/support/content/zh-cn16010214/)
- The only proactive feature on that page is birthday reminders on the Xiaoyi suggestion card (3 days before, 1 day before, and on the day). Turning memory off drops Xiaoyi to a generic mode — [Huawei support](https://consumer.huawei.com/cn/support/content/zh-cn16010214/)
- HarmonyOS 7 is reported to have a unified four-layer "HarmonyOS Memory", from instant inference up to long-term preference accumulation — [ocafezinho](https://www.ocafezinho.com/2026/06/16/hdc-2026-harmonyos-se-transforma-em-um-sistema-operacional-com-foco-em-agentes/amp/)
- One article says Xiaoyi can save a health assessment as a "个人Skill" in long-term memory for later automatic tracking — [zhihu](https://www.zhihu.com/tardis/jm/art/2049440133317914700)

### Inferences
- Huawei's memory is scoped to the user, with type categories, not to projects or workspaces. "Proposing to split a workspace memory" has no Huawei counterpart in the sources.

### Gaps
- Not found: workspace or space memory scoping, auto-detecting that a memory should be split, cross-space reads, and whether storage is on-device or in the cloud. The support page does not say.

## 3. "Dreaming": what it does, when it runs, outputs, review, privacy

### Takeaway
The only Huawei-linked "dreaming" is **AutoDreaming in openJiuwen's AutoGenetic Memory / JiuwenMemory**, an open-source agent framework from Huawei's community, released 1 July 2026. It is not shown in Xiaoyi. It is an offline background consolidation daemon. It does **not** propose to-dos and has **no user review step** in any source.

### Cited Findings
- openJiuwen open-sourced AutoGenetic Memory. The AutoDreaming module moves extraction off the online conversation path. A background daemon runs it on a timer ("忙碌退避": it backs off when the system is busy), it resumes from checkpoints, and it processes only new sessions — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- Its phases mirror sleep. Light sleep screens new material incrementally. REM has the LLM extract and classify in one pass. Deep sleep deduplicates semantically, resolves conflicts, and writes long-term memory. Every memory traces back to its source session. Costs are capped by compression, truncation and batch limits — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- The layers are L0 raw history with timestamps, L1 per-session summaries, L2 structured memory (episodic and semantic), and L3 user profile. Swarm Memory is a shared pool at the organization level that agents in a team can all read. Cross-session and cross-user consolidation is described as a direction, not something that ships — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- JiuwenMemory shipped 1 July 2026 and is Apache-2.0. It is the memory layer for openJiuwen, the open-source counterpart of Huawei Cloud AgentArts. It has four tiers plus a knowledge graph and swarm memory — [agentmarketcap](https://agentmarketcap.ai/blog/2026/07/16/huawei-openjiuwen-jiuwenmemory)
- Used as a plugin for OpenClaw, it is claimed to score 15% higher than OpenClaw's native memory on LoCoMo and to cut tokens by more than 60%. These are relative, vendor-reported numbers — [TechTimes](https://www.techtimes.com/articles/319523/20260702/ai-agent-memory-learns-across-sessions-huawei-framework-ships-china-data-risk.htm)
- jiuwenswarm's memory docs cover built-in and external memory (LTM, Mem0, OpenViking) — [GitHub doc](https://raw.githubusercontent.com/openJiuwen-ai/jiuwenswarm/develop/docs/en/Memory.md)

### Inferences
- If 小艺Claw runs OpenClaw, it may inherit OpenClaw Dreaming (section 4). No source confirms that.

### Gaps
- No source shows a Huawei consumer feature that runs dreaming on an idle or charging phone, shows the user its output, or proposes open items or to-dos for approval and then carries them out.

## 4. Similar features from other vendors and agent tools

### Takeaway
OPPO's 小布记忆 is the most advanced phone-vendor memory: it creates to-dos from what it perceives. For "dreaming", the closest real designs are OpenClaw Dreaming (nightly cron, three phases, a DREAMS.md diary the user can read) and Anthropic's Dreams / AutoDream (dreams the user reviews, from May 2026).

### Cited Findings
- OPPO 小布记忆 launched in April 2025. On ColorOS 17 (Sept 2026), 小布 recognizes calendar events, invitations and trips, turns them into personalized to-dos, and pins the important ones on its home page. It also has cloud sync and auto-generated collection summaries — [thepaper](https://www.thepaper.cn/newsDetail_forward_33588877); [OPPO newsroom](https://www.oppo.com/cn/newsroom/press/541/); [ifeng](https://tech.ifeng.com/c/8wUOtkTDsZ7)
- Honor's "YOYO记忆" gets only a user opinion on Zhihu. No official detail was found — [zhihu](https://www.zhihu.com/tardis/jm/ans/2046725588103213091)
- OpenClaw Dreaming is opt-in (`dreaming.enabled` defaults to false) and runs from cron (`frequency` "0 3 * * *"). Light sleep stages material, REM writes themes and reflections, and only deep sleep promotes entries to MEMORY.md, gated by minScore, minRecallCount and minUniqueQueries. It writes a human-readable diary to DREAMS.md, which the user reads in a Dreams tab. `memory promote-explain` shows why an entry was promoted, and `openclaw memory promote --apply` promotes manually. The scan is deduplicated across the main and agent workspaces. It proposes no tasks — [OpenClaw docs](https://docs.openclaw.ai/zh-CN/concepts/dreaming.md)
- Anthropic announced Dreaming in May 2026. "Dreams" in Managed Agents is triggered by hand: it reads up to 100 sessions and produces a new memory that the user reviews before adopting. "AutoDream" in Claude Code checks after each turn and by default runs every 24 hours — [36kr](https://www.36kr.com/p/3804054493011461)
- The third-party ClawHub skill apollo-dream counts "工作记忆积压" (tasks that have a next_step but have been stale for 3+ rounds) to find unfinished work. This is the nearest thing to dreaming that surfaces open items — [ClawHub](https://clawhub.ai/nic-yuan/apollo-dream); [summary search](https://knightli.com/2026/04/12/openclaw-dreaming-machine-dreams-humans-lose-sleep/)

### Inferences
- What the user describes (dreaming → proposed open items → user approves → agent works on them) combines the review gate from Anthropic Dreams, OpenClaw's diary and promotion phases, and to-do generation like OPPO's.

### Gaps
- Apple Intelligence, Samsung Galaxy AI, Google Gemini proactive and Xiaomi were not researched because of the tool-call budget.

## 5. Design details useful for an agent app replicating it

### Takeaway
These patterns are grounded in the sources above. Split proposals and approved to-dos are a design gap that no source implements.

### Cited Findings
- Run consolidation in the background on a timer, back off when busy, and process only new sessions from checkpoints — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- Use three phases (stage, reflect, promote) and write to long-term memory only after thresholds pass. Keep a human-readable diary separate from machine state — [OpenClaw docs](https://docs.openclaw.ai/zh-CN/concepts/dreaming.md)
- Gate adoption on user review: the dream is a candidate memory the user accepts — [36kr](https://www.36kr.com/p/3804054493011461)
- Keep a pointer from each memory back to its source session — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- Use a shared org or swarm memory pool alongside per-agent memory. This is the model for reading across workspaces — [QQ news](https://news.qq.com/rain/a/20260702A042LL00)
- Write a summary about 2 minutes after a conversation ends. Users can browse memory by type and delete it, and sensitive types need re-authentication to delete — [Huawei support](https://consumer.huawei.com/cn/support/content/zh-cn16010214/)
- Detect stale open items by counting entries that have a next step but no progress for N rounds — [ClawHub apollo-dream](https://clawhub.ai/nic-yuan/apollo-dream)

### Inferences
- A natural design: the dream pass writes a "proposals" section (memory promotions, split proposals that cluster memories by topic and suggest a new workspace, and open items) into a reviewable diary. Each item has accept and reject buttons, and accepted to-dos are queued as tasks.

### Gaps
- No published implementation of automatically proposing that a workspace's memory be split was found from any vendor.
