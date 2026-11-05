const std = @import("std");
const protocol = @import("protocol.zig");
const types = protocol.types;

fn roundTrip(comptime T: type, gpa: std.mem.Allocator, v: T) !void {
    const line = try protocol.encode(gpa, v);
    try std.testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    const back = try protocol.decode(T, gpa, line);
    const again = try protocol.encode(gpa, back);
    try std.testing.expectEqualStrings(line, again);
}

test "every event and command survives JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var answers = [_]types.Answer{ .{ .selected = 2 }, .{ .other_selected = true, .text = "my \"own\"\nanswer" } };
    var ask: types.Ask = .{
        .id = 7,
        .questions = &.{
            .{ .header = "Layout", .text = "Which?", .kind = .single, .options = &.{ .{ .label = "A" }, .{ .label = "B", .recommended = true } } },
            .{ .header = "Notes", .text = "Anything?", .kind = .text, .placeholder = "..." },
        },
        .answers = &answers,
    };
    const tool: types.Tool = .{ .name = "bash", .input = "zig build", .approval = .rule, .rule = .{ .tool = "bash", .prefix = "zig build" } };
    const events = [_]protocol.Event{
        .{ .workspace_added = .{ .id = 1, .name = "W", .open = false } },
        .{ .workspace_added = .{ .id = 9, .name = "gone" } },
        .{ .workspace_renamed = .{ .workspace = 9, .name = "going" } },
        .{ .workspace_configured = .{ .workspace = 9, .root = "D:/x" } },
        .{ .worker_status = .{ .workspace = 9, .state = .running, .pid = 42 } },
        .{ .chat_added = .{ .id = 10, .workspace = 9, .title = "x" } },
        .{ .chat_removed = .{ .chat = 10 } },
        .{ .workspace_removed = .{ .workspace = 9 } },
        .{ .chat_added = .{ .id = 2, .workspace = 1, .title = "C" } },
        .{ .chat_renamed = .{ .chat = 2, .title = "Ünïcode ✓" } },
        .{ .message_added = .{ .chat = 2, .index = 0, .msg = .{ .user = .{ .text = "hi", .created = 1_793_716_700_991 } } } },
        .{ .message_added = .{ .chat = 2, .index = 1, .msg = .{ .agent = "" } } },
        .{ .message_added = .{ .chat = 2, .index = 2, .msg = .{ .thinking = .{ .done = false, .effort = .high } } } },
        .{ .message_added = .{ .chat = 2, .index = 3, .msg = .{ .tool = tool } } },
        .{ .message_added = .{ .chat = 2, .index = 4, .msg = .{ .ask = &ask } } },
        .{ .message_added = .{ .chat = 2, .index = 5, .msg = .{ .turn = .{ .index = 1, .usage = .{ .input = 3, .output = 9 }, .cost = 0.0123 } } } },
        .{ .message_added = .{ .chat = 2, .index = 6, .msg = .{ .summary = .{ .turns = 1, .stopped = true } } } },
        .{ .message_added = .{ .chat = 2, .index = 7, .msg = .{ .notice = "n" } } },
        .{ .text_delta = .{ .chat = 2, .index = 1, .text = "**bo" } },
        .{ .thinking_delta = .{ .chat = 2, .index = 2, .text = "hm", .seconds = 0.5, .tokens = 40 } },
        .{ .thinking_done = .{ .chat = 2, .index = 2, .seconds = 1.5, .tokens = 400 } },
        .{ .tool_updated = .{ .chat = 2, .index = 3, .tool = tool } },
        .{ .ask_updated = .{ .chat = 2, .index = 4, .state = .answered, .answers = &answers, .wait_seconds = 2 } },
        .{ .run_status = .{ .chat = 2, .status = .{ .phase = .waiting_approval, .label = "Needs approval", .turn = 3 } } },
        .{ .mcp_servers = .{ .servers = &.{.{ .name = "fs", .transport = "stdio", .description = "d", .tools = &.{ "a", "b" }, .schema_tokens = 10 }} } },
        .{ .permissions = .{ .mode = .ask_all, .rules = &.{.{ .tool = "bash", .prefix = "zig build" }} } },
    };
    for (events, 1..) |ev, seq| try roundTrip(protocol.ServerMsg, gpa, .{ .event = .{ .seq = seq, .ev = ev } });
    try roundTrip(protocol.ServerMsg, gpa, .{ .reply = .{ .id = 3, .ok = false, .err = "Busy" } });
    try roundTrip(protocol.ServerMsg, gpa, .{ .hello = .{ .server = "mock", .version = 1, .log_id = "ab12", .seq = 99 } });

    const commands = [_]protocol.Command{
        .{ .subscribe = .{ .since = 12 } },
        .{ .workspace_create = .{ .name = "W" } },
        .{ .chat_create = .{ .workspace = 1 } },
        .{ .workspace_rename = .{ .workspace = 1, .name = "W2" } },
        .{ .workspace_configure = .{ .workspace = 1, .root = "/tmp" } },
        .{ .workspace_delete = .{ .workspace = 1 } },
        .{ .chat_rename = .{ .chat = 2, .title = "T" } },
        .{ .chat_delete = .{ .chat = 2 } },
        .{ .prompt = .{ .chat = 2, .text = "fix it", .model = 1, .thinking = .high } },
        .{ .stop = .{ .chat = 2 } },
        .{ .approve = .{ .chat = 2, .index = 3, .decision = .deny, .feedback = "no" } },
        .{ .answer = .{ .chat = 2, .index = 4, .state = .answered, .answers = &answers } },
        .{ .attach = .{ .chat = 2 } },
        .{ .mcp_set = .{ .server = 1, .enabled = false } },
        .{ .mcp_add = .{ .name = "fs", .command = &.{ "npx", "-y", "server" } } },
        .{ .mcp_remove = .{ .server = 5 } },
        .{ .perm_mode = .{ .mode = .auto_all } },
        .{ .rule_remove = .{ .index = 0 } },
    };
    for (commands, 1..) |cmd, id| try roundTrip(protocol.Request, gpa, .{ .id = @intCast(id), .cmd = cmd });

    // and the state folds them
    var st: protocol.State = .init(gpa);
    for (events, 1..) |ev, seq| {
        const line = try protocol.encode(gpa, protocol.ServerMsg{ .event = .{ .seq = seq, .ev = ev } });
        const msg = try protocol.decode(protocol.ServerMsg, gpa, line);
        try st.apply(msg.event.seq, msg.event.ev);
    }
    const c = st.chat(2).?;
    try std.testing.expectEqual(@as(usize, 8), c.messages.items.len);
    try std.testing.expectEqualStrings("Ünïcode ✓", c.title);
    try std.testing.expectEqualStrings("**bo", c.messages.items[1].agent);
    try std.testing.expect(c.messages.items[2].thinking.done);
    try std.testing.expectEqual(@as(u64, 400), c.messages.items[2].thinking.tokens);
    try std.testing.expectEqual(types.AskState.answered, c.messages.items[4].ask.state);
    try std.testing.expectEqualStrings("my \"own\"\nanswer", c.messages.items[4].ask.answers[1].text);
    try std.testing.expectEqual(@as(u32, 1), c.turns);
    try std.testing.expectEqual(protocol.RunPhase.waiting_approval, c.run.phase);
    try std.testing.expectEqual(types.PermMode.ask_all, st.perm_mode);
    try std.testing.expect(!st.workspace(1).?.open);
    try std.testing.expect(st.workspace(9) == null);
    try std.testing.expectEqual(@as(usize, 1), st.workspaces.items.len);
}

test "a message at the wrong index is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var st: protocol.State = .init(arena.allocator());
    try st.apply(1, .{ .workspace_added = .{ .id = 1, .name = "W" } });
    try st.apply(2, .{ .chat_added = .{ .id = 2, .workspace = 1, .title = "C" } });
    try std.testing.expectError(error.BadIndex, st.apply(3, .{ .message_added = .{ .chat = 2, .index = 1, .msg = .{ .agent = "x" } } }));
    try std.testing.expectError(error.UnknownChat, st.apply(3, .{ .text_delta = .{ .chat = 9, .index = 0, .text = "x" } }));
}
