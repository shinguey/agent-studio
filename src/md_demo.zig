const std = @import("std");
const r = @import("raven");
const md_langs = @import("md_langs");

const xml =
    "<Window Title=\"Markdown demo\" Width=\"760\" Height=\"820\">" ++
    "<ScrollBox><VBox Slot.Padding=\"20\"><Label Name=\"md\" Wrap=\"true\" Markdown=\"true\" Selectable=\"true\"/></VBox></ScrollBox>" ++
    "</Window>";

const md =
    \\# Agent answer
    \\
    \\I looked at the **build script** and found the *problem*: `b.args` was removed in Zig 0.17.
    \\
    \\## Steps
    \\
    \\1. Read `build.zig`
    \\2. Replace the call
    \\   - use `run.addPassthruArgs()`
    \\   - rebuild
    \\3. Run the app
    \\
    \\- [x] parse markdown
    \\- [ ] stream tokens
    \\
    \\> Note: the Vulkan headers are only needed at compile time.
    \\
    \\```zig
    \\pub fn main() void {
    \\    const x: u32 = 42; // answer
    \\    std.debug.print("{d}\n", .{x});
    \\}
    \\```
    \\
    \\```bash
    \\# build and start
    \\zig build run --release=fast
    \\git status
    \\```
    \\
    \\| Tool | Calls | Status |
    \\|:-----|------:|:------:|
    \\| read_file | 3 | ok |
    \\| bash | 1 | ~~failed~~ ok |
    \\
    \\---
    \\
    \\See [the docs](https://ziglang.org) for more.
;

pub fn main() void {
    if (r.Rinit(r.R_BACKEND_VULKAN) == 0) return;
    md_langs.register();
    defer r.Rshutdown();
    const w = r.Rwindow_create_from_xml(xml, xml.len);
    r.Rlabel_set_text(r.Rwidget_find(w, "md"), md);
    while (r.Rwait_frame(-1.0) != 0) {}
}
