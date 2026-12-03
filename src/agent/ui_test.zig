//! Deterministic headless UI regression tests for Agent Studio's Raven 0.3.1
//! interface (R_BACKEND_NULL + raven_testing.h). Runs fast without a GPU or
//! stealing desktop focus.

const std = @import("std");
const r = @import("raven");

const ui_xml = @embedFile("ui.xml");
const widgets_xml = @embedFile("widgets.xml");

var raven_errors: usize = 0;

fn onRavenError(code: r.RError, severity: r.RSeverity, detail: ?[*:0]const u8) callconv(.c) void {
    if (severity == r.R_SEVERITY_ERROR or severity == r.R_SEVERITY_FATAL) {
        raven_errors += 1;
        std.debug.print("Raven error code=0x{x} sev=0x{x}: {s}\n", .{
            code,
            severity,
            if (detail) |d| std.mem.span(d) else "",
        });
    }
}

test "raven 0.3.1 ui.xml, widgets.xml, and new widgets (headless)" {
    raven_errors = 0;
    r.Rerror_set_callback(onRavenError);
    defer r.Rerror_set_callback(null);

    r.Rapp_set_id("agent-studio-ui-test");
    r.Rstate_set_save_delay(3600.0);
    try std.testing.expect(r.Rinit(r.R_BACKEND_NULL) != 0);
    defer r.Rshutdown();

    r.Rtest_set_deterministic(r.R_TRUE);
    try std.testing.expect(r.Rtest_is_deterministic() != 0);

    // 1. Register custom widgets and load main window XML with zero errors.
    try std.testing.expect(r.Rxml_register_widgets(widgets_xml, widgets_xml.len) != 0);
    const win = r.Rwindow_create_from_xml(ui_xml, ui_xml.len);
    try std.testing.expect(win != r.R_INVALID_ID);
    _ = r.Rtest_pump(3);
    try std.testing.expectEqual(@as(usize, 0), raven_errors);

    // 2. Window layout persistence attribute.
    const rem = r.Rwindow_get_remember(win);
    try std.testing.expect(rem != null);
    try std.testing.expectEqualStrings("main", std.mem.span(rem.?));

    // 3. Searchable ComboBoxes.
    for ([_][*:0]const u8{ "model", "edit.chat.move.ws", "board.send.ws", "mem.batch.dst", "ssh.new.via" }) |name| {
        const w = r.Rtest_find(win, name);
        try std.testing.expect(w != r.R_INVALID_ID);
        try std.testing.expect(r.Rcombo_box_is_searchable(w) != 0);
    }

    // 4. Built-in Lucide SVG icons used across Agent Studio.
    for ([_][*:0]const u8{
        "add",     "menu",         "home",         "search",        "info",
        "edit",    "chevron-up",   "chevron-down", "chevron-left",  "chevron-right",
        "image",   "stop",         "refresh",      "save",          "close",
        "folder",  "file",         "upload",       "download",      "delete",
        "copy",    "open",         "help",         "warning",       "play",
        "clock",   "eye",
    }) |icon_name| {
        try std.testing.expect(r.Ricon_get(icon_name) != r.R_INVALID_ID);
    }

    // 5. Floating Ctrl+K PalettePopup via Rpopup_open + typing + Escape light-dismiss.
    const pop_xml = "<PalettePopup/>";
    const pop = r.Rwidget_create_from_xml(pop_xml, pop_xml.len);
    try std.testing.expect(pop != r.R_INVALID_ID);
    r.Rpopup_open(win, pop, 100, 56, null, null);
    _ = r.Rtest_pump(2);
    try std.testing.expect(r.Rpopup_is_open(pop) != 0);
    const pq = r.Rwidget_find(pop, "palette.query");
    try std.testing.expect(pq != r.R_INVALID_ID);
    r.Rwidget_focus(pq);
    _ = r.Rtest_type_text(pq, "guide");
    _ = r.Rtest_pump(2);
    try std.testing.expectEqualStrings("guide", std.mem.span(r.Rtest_get_text(pq) orelse ""));
    _ = r.Rtest_key(win, r.R_KEY_ESCAPE, 0);
    _ = r.Rtest_pump(2);
    try std.testing.expect(r.Rpopup_is_open(pop) == 0);
    r.Rwidget_destroy(pop);

    // 6. DiffView widget (patch + split/unified toggle + text comparison).
    const dv = r.Rdiff_view_create();
    try std.testing.expect(dv != r.R_INVALID_ID);
    r.Rdiff_view_set_mode(dv, r.R_DIFF_VIEW_SPLIT);
    try std.testing.expectEqual(r.R_DIFF_VIEW_SPLIT, r.Rdiff_view_get_mode(dv));
    const sample_patch =
        \\--- a/foo.zig
        \\+++ b/foo.zig
        \\@@ -1,3 +1,3 @@
        \\ const a = 1;
        \\-const b = 2;
        \\+const b = 42;
        \\ const c = 3;
        \\
    ;
    try std.testing.expect(r.Rdiff_view_set_patch(dv, sample_patch) != 0);
    try std.testing.expect(r.Rdiff_view_get_change_count(dv) >= 1);
    r.Rdiff_view_set_mode(dv, r.R_DIFF_VIEW_UNIFIED);
    try std.testing.expectEqual(r.R_DIFF_VIEW_UNIFIED, r.Rdiff_view_get_mode(dv));
    r.Rdiff_view_set_texts(dv, "line1\nold\nline3\n", "line1\nnew\nline3\n");
    try std.testing.expect(r.Rdiff_view_get_change_count(dv) == 1);
    r.Rwidget_destroy(dv);

    // 7. Charts (Usage Gauge, Token Mix Donut, Cost Sparkline, Spend Cap Gauge).
    const ctx_g = r.Rtest_find(win, "u.ctx.gauge");
    try std.testing.expect(ctx_g != r.R_INVALID_ID);
    r.Rchart_set_value(ctx_g, 42.5);
    try std.testing.expectApproxEqAbs(@as(f64, 42.5), r.Rchart_get_value(ctx_g), 0.01);

    const donut = r.Rtest_find(win, "u.tok.donut");
    try std.testing.expect(donut != r.R_INVALID_ID);
    r.Rchart_clear(donut);
    _ = r.Rchart_add_slice(donut, "Input", 1200);
    _ = r.Rchart_add_slice(donut, "Output", 400);
    try std.testing.expectEqual(@as(c_int, 2), r.Rchart_get_slice_count(donut));
    try std.testing.expectApproxEqAbs(@as(f64, 1600.0), r.Rchart_get_total(donut), 0.01);

    const spark = r.Rtest_find(win, "u.cost.spark");
    try std.testing.expect(spark != r.R_INVALID_ID);
    r.Rchart_push_value(spark, 0.012, 32);
    r.Rchart_push_value(spark, 0.025, 32);
    try std.testing.expectEqual(@as(c_int, 2), r.Rchart_get_value_count(spark));

    const spend_g = r.Rtest_find(win, "mp.spend.gauge");
    try std.testing.expect(spend_g != r.R_INVALID_ID);

    // 8. DatePicker & TimePicker for Board Reminders.
    const dp = r.Rtest_find(win, "board.rem.date");
    const tp = r.Rtest_find(win, "board.rem.time");
    try std.testing.expect(dp != r.R_INVALID_ID);
    try std.testing.expect(tp != r.R_INVALID_ID);
    r.Rdate_picker_set_date(dp, 2026, 12, 25);
    var y: c_int = 0;
    var m: c_int = 0;
    var d: c_int = 0;
    r.Rdate_picker_get_date(dp, &y, &m, &d);
    try std.testing.expectEqual(@as(c_int, 2026), y);
    try std.testing.expectEqual(@as(c_int, 12), m);
    try std.testing.expectEqual(@as(c_int, 25), d);
    r.Rtime_picker_set_date(tp, y, m, d);
    r.Rtime_picker_set_time(tp, 14, 30, 0);
    try std.testing.expect(r.Rtime_picker_get_instant(tp) > 0);

    // 9. TreeTable (Files panel + Running panel).
    const ft = r.Rtest_find(win, "files.tree");
    try std.testing.expect(ft != r.R_INVALID_ID);
    const dir_n = r.Rtree_table_add_node(ft, 0, "src|");
    r.Rtree_table_set_node_icon(ft, dir_n, r.Ricon_get("folder"));
    const child_n = r.Rtree_table_add_node(ft, dir_n, "main.zig|12 KB");
    r.Rtree_table_set_node_icon(ft, child_n, r.Ricon_get("file"));
    r.Rtree_table_set_expanded(ft, dir_n, r.R_TRUE);
    try std.testing.expectEqual(@as(c_int, 2), r.Rtable_get_row_count(ft));
    try std.testing.expectEqual(child_n, r.Rtree_table_get_row_node(ft, 1));

    const rt = r.Rtest_find(win, "run.tree");
    try std.testing.expect(rt != r.R_INVALID_ID);
    const ws_n = r.Rtree_table_add_node(rt, 0, "Workspace|1 active");
    const c_n = r.Rtree_table_add_node(rt, ws_n, "Chat 1|Running");
    r.Rtree_table_set_expanded(rt, ws_n, r.R_TRUE);
    try std.testing.expectEqual(c_n, r.Rtree_table_get_row_node(rt, 1));

    // 10. Prompt Spell Check toggle.
    const prompt = r.Rtest_find(win, "prompt");
    try std.testing.expect(prompt != r.R_INVALID_ID);
    r.Rtext_editor_set_spell_check(prompt, r.R_TRUE);
    try std.testing.expect(r.Rtext_editor_get_spell_check(prompt) != 0);
    r.Rtext_editor_set_spell_check(prompt, r.R_FALSE);
    try std.testing.expect(r.Rtext_editor_get_spell_check(prompt) == 0);

    // 11. Mermaid in Markdown + PdfView / SystemWebView toolbar controls exist.
    try std.testing.expect(r.Rtest_find(win, "ed.diff.bar") != r.R_INVALID_ID);
    try std.testing.expect(r.Rtest_find(win, "ed.pdf.bar") != r.R_INVALID_ID);
    try std.testing.expect(r.Rtest_find(win, "ed.preview") != r.R_INVALID_ID);
    const md_xml = "<Label Markdown=\"true\" Wrap=\"true\"/>";
    const md = r.Rwidget_create_from_xml(md_xml, md_xml.len);
    try std.testing.expect(md != r.R_INVALID_ID);
    r.Rlabel_set_text(md, "```mermaid\nflowchart LR\n  A[Start] --> B[Done]\n```");
    r.Rwidget_destroy(md);

    _ = r.Rtest_pump(2);
    try std.testing.expectEqual(@as(usize, 0), raven_errors);
}
