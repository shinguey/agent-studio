const std = @import("std");
const r = @import("raven");

const xml =
    \\<Window Title="Hello from Zig + Raven" Width="380" Height="200">
    \\  <VBox Spacing="10" Slot.Padding="16">
    \\    <TextInput Name="name" Placeholder="Your name"/>
    \\    <Button Text="Greet" Style="Primary" OnClicked="greet"/>
    \\    <Label Name="out" Text="..."/>
    \\    <Button Text="Quit" OnClicked="quit"/>
    \\  </VBox>
    \\</Window>
;

var window: r.Rid = r.R_INVALID_ID;
var buf: [256]u8 = undefined;

fn greet(sender: r.Rid, action: ?[*:0]const u8, user: ?*anyopaque) callconv(.c) void {
    _ = sender;
    _ = action;
    _ = user;
    const input = r.Rwidget_find(window, "name");
    const label = r.Rwidget_find(window, "out");
    const name: [*:0]const u8 = r.Rtext_input_get_text(input) orelse "";
    const msg = std.fmt.bufPrintSentinel(&buf, "Hello, {s}!", .{std.mem.span(name)}, 0) catch return;
    r.Rlabel_set_text(label, msg.ptr);
}

fn quit(sender: r.Rid, action: ?[*:0]const u8, user: ?*anyopaque) callconv(.c) void {
    _ = sender;
    _ = action;
    _ = user;
    r.Rquit(0);
}

pub fn main() void {
    if (r.Rinit(r.R_BACKEND_VULKAN) == 0) {
        std.debug.print("Rinit failed\n", .{});
        return;
    }
    defer r.Rshutdown();

    window = r.Rwindow_create_from_xml(xml, xml.len);
    r.Raction_bind("greet", greet, null);
    r.Raction_bind("quit", quit, null);

    while (r.Rwait_frame(-1.0) != 0) {}
}
