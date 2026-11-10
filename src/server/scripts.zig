//! What the fake agent "does", and the chats the app starts with.
//! Played by the mock server (mock.zig) instead of calling an LLM.
//! Seed times are seconds of the day; the server turns them into dates.

const std = @import("std");
const model = @import("protocol").types;
const Message = model.Message;

pub const Step = union(enum) {
    think: struct { text: []const u8, seconds: f64 = 0.8 },
    tool: struct {
        name: []const u8,
        lang: []const u8 = "bash",
        input: []const u8,
        output: []const u8,
        seconds: f64 = 0.9,
        fails: bool = false,
    },
    /// Streamed, Markdown. "{answers}" is replaced by the user's answers
    /// to the last questions.
    say: []const u8,
    /// The ask_user tool: the run waits for the answers.
    ask: []const model.Question,
};

/// Chooses a script from the words of the prompt.
pub fn pick(prompt: []const u8) []const Step {
    var buf: [512]u8 = undefined;
    const low = std.ascii.lowerString(&buf, prompt[0..@min(prompt.len, buf.len)]);
    const has = struct {
        fn f(s: []const u8, words: []const []const u8) bool {
            for (words) |w| if (std.mem.indexOf(u8, s, w) != null) return true;
            return false;
        }
    }.f;
    if (has(low, &.{ "create", "add ", "new ", "plan", "design", "feature", "settings", "page" })) return &ask_script;
    if (has(low, &.{ "bug", "fix", "fail", "error", "crash", "build" })) return &fix_script;
    if (has(low, &.{ "test", "check", "verify" })) return &test_script;
    return &general_script;
}

const fix_script = [_]Step{
    .{ .think = .{ .text = think_fix_1, .seconds = 1.6 } },
    .{ .tool = .{
        .name = "bash",
        .input = "zig build",
        .output =
        \\build.zig:51:11: error: no field named 'args' in struct 'Build'
        \\    if (b.args) |args| run.addArgs(args);
        \\          ^~~~
        \\error: the following build command exited with code 1
        ,
        .seconds = 1.4,
        .fails = true,
    } },
    .{ .tool = .{
        .name = "read_file",
        .lang = "json",
        .input = "{ \"path\": \"build.zig\", \"lines\": \"45-55\" }",
        .output =
        \\45    const run = b.addRunArtifact(exe);
        \\46    if (b.args) |args| run.addArgs(args);
        \\47    b.step("run", "Run the app").dependOn(&run.step);
        ,
    } },
    .{ .think = .{ .text = think_fix_2, .seconds = 1.2 } },
    .{ .tool = .{
        .name = "edit_file",
        .lang = "zig",
        .input =
        \\// build.zig, line 46
        \\-    if (b.args) |args| run.addArgs(args);
        \\+    run.addPassthruArgs();
        ,
        .output = "1 edit applied to build.zig",
        .seconds = 0.5,
    } },
    .{ .tool = .{
        .name = "bash",
        .input = "zig build && zig build run -- --version",
        .output =
        \\Build Summary: 5/5 steps succeeded
        \\hello_raven 0.1.0
        ,
        .seconds = 1.6,
    } },
    .{ .say =
    \\## Fixed
    \\
    \\The build broke because **Zig 0.17 removed `b.args`** from `std.Build`. Arguments after `--` are now forwarded by the run step itself:
    \\
    \\```zig
    \\const run = b.addRunArtifact(exe);
    \\run.addPassthruArgs(); // was: if (b.args) |args| run.addArgs(args);
    \\b.step("run", "Run the app").dependOn(&run.step);
    \\```
    \\
    \\What I did:
    \\
    \\1. Ran `zig build` to get the exact error
    \\2. Read `build.zig` around line 46
    \\3. Replaced the call and rebuilt
    \\
    \\| Check | Result |
    \\|:--|:-:|
    \\| `zig build` | ok |
    \\| `zig build run -- --version` | ok |
    \\
    \\> Other 0.17 changes you may hit next: `callconv(.C)` is now `callconv(.c)`, and `[_]T{x} ** n` is now `@splat(x)`.
    },
};

const ask_script = [_]Step{
    .{ .think = .{ .text = think_ask, .seconds = 1.8 } },
    .{ .tool = .{
        .name = "list_dir",
        .lang = "json",
        .input = "{ \"path\": \"src/agent\" }",
        .output =
        \\main.zig      (UI logic)
        \\model.zig     (data: models, MCP servers, usage)
        \\scripts.zig   (mock agent)
        \\ui.xml        (window layout)
        \\widgets.xml   (rows and cards)
        ,
        .seconds = 0.5,
    } },
    .{ .tool = .{
        .name = "grep",
        .lang = "json",
        .input = "{ \"pattern\": \"enabled|price_|Theme=\", \"path\": \"src/agent\" }",
        .output =
        \\model.zig:203:    enabled: bool = true,
        \\model.zig:74:    price_input: f64,
        \\ui.xml:10:<Window ... Theme="RavenDark">
        ,
        .seconds = 0.6,
    } },
    .{ .say =
    \\Here is what I found:
    \\
    \\- The **model, thinking level and MCP switches** already exist, but they are spread over the prompt bar and the right panel.
    \\- Nothing is **saved**: every setting resets when the app restarts.
    \\- The theme is fixed in `ui.xml` (`Theme="RavenDark"`).
    \\
    \\Before I write the page, a few choices are yours:
    },
    .{ .ask = &.{
        .{
            .header = "Layout",
            .text = "Where should the settings live?",
            .kind = .single,
            .options = &.{
                .{ .label = "A tab of the right panel", .description = "Next to Usage and MCP. The conversation stays visible.", .recommended = true },
                .{ .label = "A separate window", .description = "More room; one more window to manage." },
                .{ .label = "A full page that replaces the chat", .description = "Like a browser's settings page." },
            },
        },
        .{
            .header = "Sections",
            .text = "Which sections should the first version have?",
            .kind = .multi,
            .options = &.{
                .{ .label = "Models and API keys", .description = "Default model, thinking level, keys per provider" },
                .{ .label = "MCP servers", .description = "Add, remove and configure servers (not only on/off)" },
                .{ .label = "Appearance", .description = "Theme, font size, density" },
                .{ .label = "Keyboard shortcuts", .description = "Show and change the shortcuts" },
            },
        },
        .{
            .header = "Storage",
            .text = "Where should the settings be saved? Leave the path empty for the default.",
            .kind = .text,
            .placeholder = "%APPDATA%\\AgentStudio\\settings.json",
        },
    } },
    .{ .tool = .{
        .name = "edit_file",
        .lang = "xml",
        .input =
        \\<!-- ui.xml: the right panel gets a third page -->
        \\<Switcher Name="panel.pages">
        \\    ...
        \\    <Include Source="settings.xml"/>
        \\</Switcher>
        ,
        .output = "1 edit applied to ui.xml; created settings.xml (84 lines)",
        .seconds = 0.7,
    } },
    .{ .say =
    \\## Settings page: plan
    \\
    \\Your answers:
    \\
    \\{answers}
    \\
    \\What I set up so far:
    \\
    \\1. `settings.xml`, a new page of the right panel, with one section per choice above
    \\2. a `Settings` struct in `model.zig`, loaded at start and saved when a value changes
    \\3. the prompt bar reads the default model and thinking level from it
    \\
    \\Next: the API key fields (stored with the Windows credential manager, not in the JSON file). Shall I go on?
    },
};

const test_script = [_]Step{
    .{ .think = .{ .text = think_test, .seconds = 1.0 } },
    .{ .tool = .{
        .name = "bash",
        .input = "zig build test --summary all",
        .output =
        \\test
        \\+- run test 41 passed, 1 failed
        \\   error: 'markdown.test.table alignment' failed:
        \\   expected .center, found .left
        ,
        .seconds = 2.0,
        .fails = true,
    } },
    .{ .tool = .{
        .name = "grep",
        .lang = "json",
        .input = "{ \"pattern\": \":-:\", \"path\": \"src/markdown.zig\" }",
        .output = "src/markdown.zig:212:    if (std.mem.eql(u8, cell, \":-\")) return .left;",
    } },
    .{ .say =
    \\**41 of 42 tests pass.** One fails:
    \\
    \\- `markdown.test.table alignment` expects a centered column for `:-:` but gets `.left`.
    \\
    \\The check at `src/markdown.zig:212` only looks at the start of the cell. A fix:
    \\
    \\```zig
    \\const left = std.mem.startsWith(u8, cell, ":");
    \\const right = std.mem.endsWith(u8, cell, ":");
    \\return if (left and right) .center else if (right) .right else .left;
    \\```
    \\
    \\Shall I apply it and run the tests again?
    },
};

const general_script = [_]Step{
    .{ .think = .{ .text = think_general, .seconds = 1.0 } },
    .{ .tool = .{
        .name = "list_dir",
        .lang = "json",
        .input = "{ \"path\": \".\" }",
        .output =
        \\build.zig
        \\src/
        \\  main.zig
        \\  md_langs.zig
        \\  agent/
        \\Raven/
        \\vulkan-headers/
        ,
        .seconds = 0.6,
    } },
    .{ .say =
    \\Here is how the project is laid out:
    \\
    \\- **`build.zig`** builds Raven (C) with Zig, then the apps
    \\- **`src/agent/`** is this window: `ui.xml` (layout), `widgets.xml` (rows), `main.zig` (logic)
    \\- **`Raven/`** is the UI library, untouched
    \\
    \\To plug in a real model, replace the timer in `main.zig` with a worker thread that appends messages, and wake the UI with `Rpost_task`:
    \\
    \\```zig
    \\fn onToken(text: []const u8) void {
    \\    // on the UI thread
    \\    appendToAnswer(text);
    \\}
    \\```
    \\
    \\- [x] sidebar with workspaces
    \\- [x] tool calls
    \\- [ ] real backend
    },
};

// ---------------------------------------------------------------------------
//  Seed data
// ---------------------------------------------------------------------------

pub const SeedChat = struct { title: []const u8, messages: []const Message };
pub const SeedWorkspace = struct { name: []const u8, open: bool = true, chats: []const SeedChat };

/// Seconds of the day (the server replaces it by a date: today at that time).
fn sod(h: u8, m: u8, s: u8) i64 {
    return @as(i64, h) * 3600 + @as(i64, m) * 60 + s;
}

fn user(text: []const u8, h: u8, m: u8, s: u8) Message {
    return .{ .user = .{ .text = text, .created = sod(h, m, s) } };
}

/// A finished LLM call of the history: cost from the model, context from the tokens.
fn turn(index: u32, h: u8, m: u8, s: u8, llm: f64, tool_s: f64, u: model.Usage) Message {
    @setEvalBranchQuota(10000);
    return .{ .turn = .{
        .index = index,
        .model = 0,
        .thinking = .medium,
        .created = sod(h, m, s),
        .llm_seconds = llm,
        .tool_seconds = tool_s,
        .usage = u,
        .cost = model.builtin_models[0].cost(u),
        .context = u.input + u.cache_read + u.cache_write + u.output,
    } };
}

fn summary(turns: u32, tools: u32, seconds: f64, u: model.Usage) Message {
    return .{ .summary = .{ .turns = turns, .tools = tools, .seconds = seconds, .usage = u, .cost = model.builtin_models[0].cost(u) } };
}

const md_t1: model.Usage = .{ .input = 3, .cache_read = 0, .cache_write = 8840, .output = 412 };
const md_t2: model.Usage = .{ .input = 3, .cache_read = 9252, .cache_write = 96, .output = 655 };

pub const seed = [_]SeedWorkspace{
    .{ .name = "Raven GUI", .chats = &.{
        .{ .title = "Markdown in chat bubbles", .messages = &.{
            user("Does Raven have a Markdown renderer I can use for agent replies?", 9, 41, 12),
            .{ .thinking = .{ .text = "The question is whether Raven can render Markdown itself. The public headers are the quickest place to check: a search for `markdown` in `Raven/include` will show any API for it, and its documentation comment will list what is supported.", .seconds = 1.4, .tokens = 410 } },
            .{ .tool = .{ .name = "grep", .lang = "json", .input = "{ \"pattern\": \"markdown\", \"path\": \"Raven/include\" }", .output = "raven_controls.h:93: RAVEN_API void Rlabel_set_markdown(Rid label, int enabled);\nraven_text_editor.h:268: RAVEN_API void Rtext_editor_set_markdown(Rid editor, int enabled);", .status = .ok, .seconds = 0.4 } },
            turn(1, 9, 41, 13, 2.3, 0.4, md_t1),
            .{ .agent =
            \\Yes. A **`Label` with `Markdown="true"`** renders:
            \\
            \\- titles, **strong**, *emphasis*, `code`, ~~struck~~, links
            \\- lists, task lists, quotes, tables
            \\- fenced code with colors
            \\
            \\```xml
            \\<Label Markdown="true" Wrap="true" Selectable="true"/>
            \\```
            },
            turn(2, 9, 41, 16, 4.1, 0, md_t2),
            summary(2, 1, 6.8, md_t1.add(md_t2)),
            user("And can the text be selected and copied?", 9, 44, 2),
            .{ .agent = "Yes: add `Selectable=\"true\"`. Drag to select, double click selects a word, **Ctrl+C** copies the text without the Markdown marks." },
            turn(3, 9, 44, 3, 1.6, 0, .{ .input = 3, .cache_read = 10003, .cache_write = 31, .output = 48 }),
            summary(1, 0, 1.6, .{ .input = 3, .cache_read = 10003, .cache_write = 31, .output = 48 }),
        } },
        .{ .title = "Build Raven with zig build", .messages = &.{
            user("Build the C library with Zig instead of CMake.", 8, 5, 40),
            .{ .tool = .{ .name = "bash", .lang = "bash", .input = "zig build", .output = "Build Summary: 5/5 steps succeeded", .status = .ok, .seconds = 41.2 } },
            turn(1, 8, 5, 41, 1.1, 41.2, .{ .input = 3, .cache_read = 0, .cache_write = 8620, .output = 88 }),
            .{ .agent = "Done: `build.zig` compiles every source of Raven into a static library and links the apps against it. No CMake or MSVC needed." },
            turn(2, 8, 6, 23, 1.4, 0, .{ .input = 3, .cache_read = 8708, .cache_write = 212, .output = 61 }),
            summary(2, 1, 43.7, .{ .input = 6, .cache_read = 8708, .cache_write = 8832, .output = 149 }),
        } },
        .{ .title = "Vulkan device lost on resize", .messages = &.{} },
    } },
    .{ .name = "Website", .chats = &.{
        .{ .title = "Landing page copy", .messages = &.{
            user("Write a one-line pitch for the app.", 16, 20, 9),
            .{ .agent = "> **Agent Studio** - a native, GPU-drawn home for your coding agents. Fast to open, light on memory, yours to theme." },
            turn(1, 16, 20, 10, 2.0, 0, .{ .input = 3, .cache_read = 0, .cache_write = 8600, .output = 39 }),
            summary(1, 0, 2.0, .{ .input = 3, .cache_read = 0, .cache_write = 8600, .output = 39 }),
        } },
        .{ .title = "Fix broken links", .messages = &.{} },
    } },
    .{ .name = "Research", .open = false, .chats = &.{
        .{ .title = "Compare UI toolkits", .messages = &.{} },
    } },
};

// ---------------------------------------------------------------------------
//  Reasoning shown in the thinking blocks
// ---------------------------------------------------------------------------

const think_fix_1 =
    \\The user upgraded Zig and the build broke. Zig changes its standard library between versions, and `build.zig` is the file most exposed to it: it uses `std.Build`, which moves a lot.
    \\
    \\Possible causes, from most to least likely:
    \\
    \\1. an API of `std.Build` that was renamed or removed
    \\2. a language change (calling conventions, removed operators)
    \\3. a C dependency that no longer compiles with the new clang
    \\
    \\Guessing is slower than looking: run `zig build` first, the compiler names the file and the line. Then read the lines around it before changing anything.
;

const think_fix_2 =
    \\`build.zig:51`: no field `args` in `Build`. So `b.args` is gone in 0.17.
    \\
    \\It was used to forward the arguments after `--` to the program: `if (b.args) |args| run.addArgs(args);`. The run step has a method for exactly that now, `addPassthruArgs()`, which reads them itself.
    \\
    \\That is a one-line change. After it I should build again and run the program with an argument, to check that the arguments really reach it, not only that it compiles.
;

const think_ask =
    \\A settings page is not only UI work: it decides **where** settings live in the window, **which** settings exist, and **where** they are saved.
    \\
    \\What I can find out myself:
    \\
    \\- which settings exist already: the model, the thinking level and the MCP switches are in `model.zig` and `ui.xml`
    \\- whether anything is saved: I don't see any file I/O, so probably not
    \\
    \\What I can't decide for the user:
    \\
    \\- the layout (panel tab, window, page): a matter of taste
    \\- which sections to start with
    \\- the path of the settings file
    \\
    \\So: look at the files first, then ask the three questions together, with a recommended option where I have an opinion.
;

const think_test =
    \\The user wants the tests run. `zig build test --summary all` gives the count of passed and failed tests and the name of each failure.
    \\
    \\If something fails, the useful answer is not only "1 failed" but why: find the code the failing test covers and show the fix, without applying it unless asked.
;

const think_general =
    \\The question is about the project in general. An answer from memory could be wrong about this codebase; listing the folder first grounds it in the actual files.
    \\
    \\Then explain the layout in a few lines, and where a real backend would plug in, since that is the obvious next step for a mock.
;

// ---------------------------------------------------------------------------
//  A long chat (AGENT_DEMO_LONG=n): to measure the UI and the server with
//  hours of history. Each prompt: the user's text, thinking, three tool calls
//  (a file read, a search, a command), an answer in Markdown, two turn
//  footers and the summary: 9 messages, about 12 KB.
// ---------------------------------------------------------------------------

/// `prompts` prompts of a made-up session, in `a` (an arena: nothing is freed).
pub fn longChat(a: std.mem.Allocator, prompts: u32) ![]const Message {
    var out: std.ArrayList(Message) = .empty;
    var code: std.ArrayList(u8) = .empty;
    for (0..80) |l| try code.print(a, "    const value_{d} = compute({d}, \"line {d} of the file\"); // keeps the reader busy\n", .{ l, l * 7, l });
    var grep: std.ArrayList(u8) = .empty;
    for (0..20) |l| try grep.print(a, "src/module_{d}.zig:{d}: pub fn handler_{d}(ctx: *Context) !void {{\n", .{ l % 9, l * 13 + 4, l });
    var bash: std.ArrayList(u8) = .empty;
    for (0..40) |l| try bash.print(a, "[{d}/40] compiling step {d}: ok ({d} ms)\n", .{ l + 1, l, l * 17 % 300 });
    const t1: model.Usage = .{ .input = 3, .cache_read = 20_000, .cache_write = 900, .output = 420 };
    const t2: model.Usage = .{ .input = 3, .cache_read = 21_000, .cache_write = 300, .output = 610 };
    for (0..prompts) |k| {
        const h: u8 = @intCast(8 + (k / 60) % 12);
        const m: u8 = @intCast(k % 60);
        try out.append(a, .{ .user = .{ .text = try std.fmt.allocPrint(a, "Step {d}: look at module {d}, fix the handler and run the build again.", .{ k + 1, k % 9 }), .created = sod(h, m, 5) } });
        var think: std.ArrayList(u8) = .empty;
        for (0..4) |_| try think.print(a, "Step {d}. The handler of module {d} is the place to start: reading it first shows what it expects, then a search finds its callers, and the build confirms the fix. ", .{ k + 1, k % 9 });
        try out.append(a, .{ .thinking = .{ .text = think.items, .seconds = 2.1, .tokens = 380 } });
        try out.append(a, .{ .tool = .{ .name = "read_file", .lang = "json", .input = try std.fmt.allocPrint(a, "{{ \"path\": \"src/module_{d}.zig\" }}", .{k % 9}), .output = code.items, .status = .ok, .seconds = 0.1 } });
        try out.append(a, .{ .tool = .{ .name = "grep", .lang = "json", .input = "{ \"pattern\": \"handler_\", \"path\": \"src\" }", .output = grep.items, .status = .ok, .seconds = 0.3 } });
        try out.append(a, .{ .tool = .{ .name = "bash", .lang = "bash", .input = "zig build test", .output = bash.items, .status = .ok, .seconds = 12.4 } });
        try out.append(a, turn(@intCast(2 * k + 1), h, m, 6, 3.2, 12.8, t1));
        try out.append(a, .{ .agent = try std.fmt.allocPrint(a,
            \\Step {d} is done. The handler of **module {d}** now checks its input before it uses it:
            \\
            \\- the context is validated first, so a missing field is an error, not a crash;
            \\- the callers found by the search (20 of them) need no change;
            \\- `zig build test` passes (40 steps).
            \\
            \\```zig
            \\pub fn handler_{d}(ctx: *Context) !void {{
            \\    if (ctx.input.len == 0) return error.EmptyInput;
            \\    try ctx.run();
            \\}}
            \\```
            \\
            \\| check | result |
            \\|---|---|
            \\| build | ok |
            \\| tests | 40 / 40 |
        , .{ k + 1, k % 9, k % 9 }) });
        try out.append(a, turn(@intCast(2 * k + 2), h, m, 30, 5.6, 0, t2));
        try out.append(a, summary(2, 3, 21.6, t1.add(t2)));
    }
    return out.items;
}
