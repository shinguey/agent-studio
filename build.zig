const std = @import("std");

// Builds the Raven C library with Zig (no CMake / MSVC needed) and a Zig example.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const raven_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    raven_mod.addIncludePath(b.path("Raven/include"));
    raven_mod.addIncludePath(b.path("Raven/web/include"));
    raven_mod.addIncludePath(b.path("Raven/third_party"));
    raven_mod.addIncludePath(b.path("vulkan-headers/include"));

    raven_mod.addCSourceFiles(.{
        .root = b.path("Raven"),
        .files = &raven_sources,
        .flags = &.{ "-std=c11", "-fno-sanitize=undefined" },
    });
    raven_mod.addCMacro("RAVEN_PLATFORM_WIN32", "1");
    raven_mod.addCMacro("RAVEN_BACKEND_VULKAN_ENABLED", "1");
    raven_mod.addCMacro("RAVEN_MEDIA_MEDIA_FOUNDATION", "1");
    raven_mod.addCMacro("RAVEN_WITH_STB_IMAGE", "1");
    raven_mod.addCMacro("RAVEN_WITH_SVG", "1");
    raven_mod.addCMacro("RVN_VERSION_STRING", "\"0.3.1\"");
    raven_mod.addCMacro("_WIN32_WINNT", "0x0601");
    raven_mod.addCMacro("WINVER", "0x0601");
    for ([_][]const u8{ "user32", "gdi32", "shell32", "comdlg32", "ole32", "winhttp", "winmm" }) |lib|
        raven_mod.linkSystemLibrary(lib, .{});

    const raven_lib = b.addLibrary(.{
        .name = "raven",
        .linkage = .static,
        .root_module = raven_mod,
    });

    // Zig modules shared by the apps
    const raven_zig = b.createModule(.{ .root_source_file = b.path("Raven/bindings/zig/raven.zig") });
    const md_langs = b.createModule(.{ .root_source_file = b.path("src/md_langs.zig") });
    md_langs.addImport("raven", raven_zig);

    // -Dconsole: keep a console window (std.log output) in the GUI apps
    const console = b.option(bool, "console", "Give the GUI apps a console window (for std.log)") orelse false;
    const ctx: App = .{ .b = b, .target = target, .optimize = optimize, .lib = raven_lib, .raven = raven_zig, .md_langs = md_langs, .console = console };
    _ = ctx.add("hello_raven", "src/main.zig", "run", "Run the hello example", .console);
    _ = ctx.add("md_demo", "src/md_demo.zig", "md", "Run the markdown demo", .console);
    // what the server, fts and the app allocate with (-Dleak-check: counted, src/heap.zig)
    const leak_check = b.option(bool, "leak-check", "The allocators count what is alive per call stack, over DebugAllocator (slow; for soak tests)") orelse false;
    const heap_opts = b.addOptions();
    heap_opts.addOption(bool, "leak_check", leak_check);
    const heap = b.createModule(.{ .root_source_file = b.path("src/heap.zig"), .target = target, .optimize = optimize, .link_libc = true });
    heap.addOptions("heap_options", heap_opts);

    // the agent protocol (shared by the server and the UI), WebSocket
    const protocol = b.createModule(.{ .root_source_file = b.path("src/protocol/protocol.zig"), .target = target, .optimize = optimize });
    protocol.addImport("heap", heap);
    const ws = b.createModule(.{ .root_source_file = b.path("src/net/ws.zig"), .target = target, .optimize = optimize });

    // fts: serves a folder over HTTP (files, transfers, grep; commands with
    // --allow-exec). A library (the agent server serves its workspaces'
    // folders with it) and fts.exe (a machine without an agent server).
    // (its regex engine: zig-regex, vendored; the server's task_wait uses it
    // through fts.regex)
    const regex = b.createModule(.{ .root_source_file = b.path("src/vendor/zig-regex/root.zig"), .target = target, .optimize = optimize });
    const fts = b.createModule(.{ .root_source_file = b.path("src/fts/fts.zig"), .target = target, .optimize = optimize });
    fts.addImport("heap", heap);
    fts.addImport("regex", regex);
    const fts_main = b.createModule(.{
        .root_source_file = b.path("src/fts/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    fts_main.addImport("heap", heap);
    fts_main.addImport("regex", regex);
    const fts_exe = b.addExecutable(.{ .name = "fts", .root_module = fts_main });
    b.installArtifact(fts_exe);

    // mcp_echo: a small MCP server, for the tests and demos
    const mcp_echo = b.addExecutable(.{ .name = "mcp_echo", .root_module = b.createModule(.{
        .root_source_file = b.path("src/server/mcp_echo.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(mcp_echo);
    const test_paths_opts = b.addOptions();
    test_paths_opts.addOptionPath("mcp_echo", mcp_echo.getEmittedBin());
    const test_paths = test_paths_opts.createModule();

    // the hub and workers in one process (the UI's offline mode, the tests)
    const inproc = b.createModule(.{ .root_source_file = b.path("src/server/inproc.zig"), .target = target, .optimize = optimize, .link_libc = true });
    inproc.addImport("protocol", protocol);
    inproc.addImport("test_paths", test_paths);
    inproc.addImport("fts", fts);
    inproc.addImport("ws", ws);
    inproc.addImport("heap", heap);

    const agent = ctx.add("agent_studio", "src/agent/main.zig", "agent", "Run the LLM agent UI (AGENT_SERVER=ws://... or inproc)", .windows);
    // its icon and version (assets/make_icon.py draws the icon)
    agent.addWin32ResourceFile(.{ .file = b.path("assets/agent_studio.rc") });
    // the tray icon's pixels (32x32 RGBA, drawn by assets/make_icon.py)
    agent.addAnonymousImport("tray_icon", .{ .root_source_file = b.path("assets/tray32.rgba") });
    agent.addImport("protocol", protocol);
    agent.addImport("inproc", inproc);
    agent.addImport("ws", ws);
    agent.addImport("fts", fts);
    agent.addImport("heap", heap);

    // the server, and its command-line client (no Raven)
    const cli = [_]struct { name: []const u8, root: []const u8, step: []const u8, desc: []const u8 }{
        .{ .name = "agent_server", .root = "src/server/main.zig", .step = "server", .desc = "Run the agent server" },
        .{ .name = "agentctl", .root = "src/server/ctl.zig", .step = "ctl", .desc = "Run agentctl (zig build ctl -- list)" },
    };
    // only these (Linux: the app does not build there)
    const server_bin = b.step("server-bin", "Install only agent_server and agentctl (e.g. on Linux: zig build server-bin -Dtarget=x86_64-linux-musl)");
    for (cli) |app| {
        const mod = b.createModule(.{ .root_source_file = b.path(app.root), .target = target, .optimize = optimize, .link_libc = true });
        mod.addImport("protocol", protocol);
        mod.addImport("ws", ws);
        mod.addImport("test_paths", test_paths);
        mod.addImport("fts", fts);
        mod.addImport("heap", heap);
        const exe = b.addExecutable(.{ .name = app.name, .root_module = mod });
        b.installArtifact(exe);
        server_bin.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(app.step, app.desc).dependOn(&run.step);
    }

    // zig build test: protocol (encoding, state), WebSocket, hub, workers, tools
    const test_step = b.step("test", "Test the protocol, the WebSocket code, the hub, the workers and the tools");
    // (zig build test -Dtest-filter="web_fetch": only the tests so named)
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    for ([_]*std.Build.Module{ protocol, ws, inproc, fts, heap }) |m| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m, .filters = filters })).step);
    }
    // the app's Markdown links (what a clicked link means: pure, any OS)
    const md_links = b.createModule(.{ .root_source_file = b.path("src/agent/md_links.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = md_links, .filters = filters })).step);
    // the app's images (PNG encoding, bitmaps, scaling: Raven decodes; Windows only)
    // and headless Raven UI regression tests (R_BACKEND_NULL + raven_testing.h)
    if (target.result.os.tag == .windows) {
        const images = b.createModule(.{ .root_source_file = b.path("src/agent/images.zig"), .target = target, .optimize = optimize, .link_libc = true });
        images.addImport("raven", raven_zig);
        images.addImport("protocol", protocol);
        images.linkLibrary(raven_lib);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = images })).step);

        const ui_test = b.createModule(.{ .root_source_file = b.path("src/agent/ui_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
        ui_test.addImport("raven", raven_zig);
        ui_test.linkLibrary(raven_lib);
        const ui_test_run = b.addRunArtifact(b.addTest(.{ .root_module = ui_test }));
        test_step.dependOn(&ui_test_run.step);
        b.step("ui-test", "Run headless Raven UI regression tests").dependOn(&ui_test_run.step);
    }
}

const App = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    lib: *std.Build.Step.Compile,
    raven: *std.Build.Module,
    md_langs: *std.Build.Module,
    console: bool,

    fn add(ctx: App, name: []const u8, root: []const u8, step: []const u8, desc: []const u8, subsystem: std.zig.Subsystem) *std.Build.Module {
        const b = ctx.b;
        const mod = b.createModule(.{
            .root_source_file = b.path(root),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
        });
        mod.addImport("raven", ctx.raven);
        mod.addImport("md_langs", ctx.md_langs);
        mod.linkLibrary(ctx.lib);
        const exe = b.addExecutable(.{ .name = name, .root_module = mod });
        // a GUI app has no console window, unless -Dconsole (to read std.log)
        exe.subsystem = if (ctx.console) .console else subsystem;
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(step, desc).dependOn(&run.step);
        return mod;
    }
};

const raven_sources = [_][]const u8{
    // core
    "src/core/context.c",       "src/core/locale.c",     "src/core/timezone.c",      "src/core/accessibility.c",
    "src/core/accessibility_touch.c", "src/core/deflate.c", "src/core/diff.c",       "src/core/mermaid.c",
    "src/core/mermaid_layout.c", "src/core/error.c",     "src/core/file.c",          "src/core/handle.c",
    "src/core/heap.c",          "src/core/fs.c",         "src/core/fs_watch.c",      "src/core/jobs.c",
    "src/core/lfmap.c",         "src/core/memory.c",     "src/core/transfer.c",      "src/core/utf8.c",
    "src/core/thread_win32.c",
    // platform
    "src/platform/platform.c",  "src/platform/preedit.c", "src/platform/web_input.c", "src/platform/null/null_platform.c",
    "src/platform/host/host_platform.c", "src/platform/win32/win32_platform.c", "src/platform/win32/win32_uia.c",
    "src/platform/win32/win32_manipulation.c", "src/platform/win32/win32_taskbar.c", "src/platform/win32/win32_spell.c",
    "src/platform/win32/win32_transfer.c", "src/platform/win32/win32_web_view.c",
    "src/platform/notify.c",    "src/platform/services.c", "src/platform/spell.c",   "src/platform/taskbar.c",
    "src/platform/tray.c",      "src/media/media_mf.c",
    // render
    "src/render/draw.c",        "src/render/font.c",     "src/render/font_system.c", "src/render/bidi.c",
    "src/render/font_raster.c", "src/render/icons.c",    "src/render/image_decode.c", "src/render/anim_decode.c",
    "src/render/image_encode.c", "src/render/svg_decode.c", "src/render/renderer.c", "src/render/texture.c",
    "src/render/shader.c",      "src/render/device.c",   "src/render/null/null_backend.c",
    "src/resources/default_font.c", "src/resources/mono_font.c", "src/resources/icons.c",
    // vulkan backend
    "src/render/vulkan/vk_backend.c", "src/render/vulkan/vk_device.c", "src/render/vulkan/vk_frame.c",
    "src/render/vulkan/vk_glass.c",   "src/render/vulkan/vk_loader.c", "src/render/vulkan/vk_pipeline.c",
    "src/render/vulkan/vk_public.c",  "src/render/vulkan/vk_surface.c", "src/render/vulkan/vk_texture.c",
    // widget core
    "src/widget/actions.c",     "src/widget/anim.c",     "src/widget/events.c",      "src/widget/touch.c",
    "src/widget/text_touch.c",  "src/widget/layout.c",   "src/widget/direction.c",   "src/widget/paint.c",
    "src/widget/registry.c",    "src/widget/style.c",    "src/widget/theme.c",       "src/widget/look.c",
    "src/widgets/platform_looks.c", "src/widget/widget.c", "src/widget/window.c",    "src/widget/window_state.c",
    "src/widget/inspector.c",   "src/widget/testing.c",  "src/widget/headless.c",
    // widgets
    "src/widgets/common.c",     "src/widgets/textedit.c", "src/widgets/spelling.c",  "src/widgets/background_blur.c",
    "src/widgets/border.c",     "src/widgets/box_panel.c", "src/widgets/canvas.c",   "src/widgets/expander.c",
    "src/widgets/grid.c",       "src/widgets/overlay.c", "src/widgets/scroll_box.c", "src/widgets/size_box.c",
    "src/widgets/splitter.c",   "src/widgets/switcher.c", "src/widgets/tab_view.c",  "src/widgets/wrap_box.c",
    "src/widgets/button.c",     "src/widgets/checkbox.c", "src/widgets/color_picker.c", "src/widgets/timeline.c",
    "src/widgets/node_graph.c", "src/widgets/block_editor.c", "src/widgets/tile_view.c", "src/widgets/combo_box.c",
    "src/widgets/image.c",      "src/widgets/label.c",   "src/widgets/plot.c",       "src/widgets/markdown.c",
    "src/widgets/list_view.c",  "src/widgets/menu.c",    "src/widgets/progress_bar.c", "src/widgets/slider.c",
    "src/widgets/spin_box.c",   "src/widgets/syntax.c",  "src/widgets/text_editor.c", "src/widgets/header_bar.c",
    "src/widgets/file_browser.c", "src/widgets/dialogs.c", "src/widgets/dock_area.c", "src/widgets/island.c",
    "src/widgets/text_input.c", "src/widgets/tree_view.c", "src/widgets/viewport.c", "src/widgets/table.c",
    "src/widgets/tree_table.c", "src/widgets/date_picker.c", "src/widgets/time_picker.c", "src/widgets/toast.c",
    "src/widgets/breadcrumb.c", "src/widgets/rating.c",  "src/widgets/pagination.c", "src/widgets/canvas_look.c",
    "src/widgets/pdf_view.c",   "src/widgets/chart.c",   "src/widgets/map_view.c",   "src/widgets/carousel.c",
    "src/widgets/system_web_view.c", "src/widgets/diff_view.c", "src/widgets/mermaid_view.c", "src/widgets/rich_text.c",
    "src/widgets/rich_text_doc.c", "src/widgets/video_view.c", "src/media/media.c",  "src/widgets/pdf_document.c",
    "src/widgets/pdf_print.c",
    // xml
    "src/xml/xml_attributes.c", "src/xml/xml_components.c", "src/xml/xml_dom.c",     "src/xml/xml_schema.c",
    "src/xml/xml_loader.c",     "src/xml/xml_watch.c",   "src/xml/xml_parser.c",
    // script
    "src/script/rs_common.c",   "src/script/rs_builtins.c", "src/script/rs_lexer.c", "src/script/rs_parser.c",
    "src/script/rs_checker.c",  "src/script/rs_compiler.c", "src/script/rs_vm.c",    "src/script/rs_batch.c",
    "src/script/rs_format.c",   "src/script/rs_analysis.c", "src/script/script_raven.c",
    // web pages (raven_web.h)
    "web/src/web_json.c",       "web/src/web_browser.c", "web/src/web_view.c",       "web/src/web_posix.c",
    "web/src/web_win32.c",
};
