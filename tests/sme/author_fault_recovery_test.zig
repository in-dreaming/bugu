//! Narrow author controls for the latched-fault close path. Synthetic input only.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const a = std.testing.allocator;
const Harness = struct {
    workspace: work.Workspace,
    controller: *app.Controller,
    sequence: u64 = 1,
    fn init(self: *Harness, root: std.Io.Dir) !void {
        self.workspace = work.Workspace.init(a);
        errdefer self.workspace.deinit();
        const id = try self.workspace.create(root, .{}, .{});
        self.controller = try a.create(app.Controller);
        errdefer a.destroy(self.controller);
        self.controller.* = try app.Controller.init(&self.workspace, id, 7, 800, 600);
        self.controller.dispatcher.window_focused = true;
        self.controller.focusSource();
        try self.controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        _ = self.controller.dispatcher.inputFault();
    }
    fn deinit(self: *Harness) void { a.destroy(self.controller); self.workspace.deinit(); }
    fn send(self: *Harness, window: u32, payload: @FieldType(ui.input.Event, "payload")) !void {
        const event: ui.input.Event = .{ .window_id = window, .timestamp_ns = self.sequence, .sequence = self.sequence, .payload = payload };
        self.sequence += 1;
        try self.controller.handle(&event);
    }
    fn key(self: *Harness, scan: u32) !void {
        try self.send(7, .{ .key = .{ .code = scan, .scan = scan, .modifiers = .{}, .down = true, .repeat = false } });
    }
};

test "fault close rejects foreign and replayed events and preserves dirty work on cancel" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    const revision = h.controller.revision;
    try h.send(8, .{ .close = {} });
    try std.testing.expect(!h.controller.modal_close);
    try h.send(7, .{ .focus = true });
    const replay: ui.input.Event = .{ .window_id = 7, .timestamp_ns = 1, .sequence = 1, .payload = .{ .close = {} } };
    try h.controller.handle(&replay);
    try std.testing.expect(!h.controller.modal_close);
    try h.send(7, .{ .close = {} });
    try h.send(7, .{ .close = {} }); // A repeated close cannot silently discard.
    try h.key(41);
    try std.testing.expect(!h.controller.modal_close and !h.controller.quit_requested);
    try std.testing.expect(h.controller.dispatcher.faulted and h.controller.dispatcher.closure_unverified);
    try std.testing.expect(!h.controller.dispatcher.text_active and h.controller.dispatcher.focused == null);
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect((try h.controller.document()).dirty());
}

test "fault modal requires matched pointer press release for explicit discard" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    try h.send(7, .{ .close = {} });
    const rect = h.controller.layout.discard;
    const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
    try h.send(8, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
    try h.send(7, .{ .pointer_up = .{ .point = point, .button = 1 } });
    try std.testing.expect(!h.controller.quit_requested);
    try h.send(7, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
    try h.send(7, .{ .pointer_up = .{ .point = point, .button = 1 } });
    try std.testing.expect(h.controller.quit_requested);
    try std.testing.expect(h.controller.dispatcher.faulted);
}

test "fault modal keyboard controls remain usable without rearming text" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    try h.send(7, .{ .close = {} });
    try h.key(43);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.discard_close)), h.controller.dispatcher.focused);
    try h.key(40);
    try std.testing.expect(h.controller.quit_requested);
    try std.testing.expect(!h.controller.dispatcher.text_active and h.controller.dispatcher.closure_unverified);
}

test "fault recovery never grants discard without confirmation or edit save authority" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    try std.testing.expectError(error.InvalidCloseState, h.controller.action(.discard_close));
    try std.testing.expectError(error.InvalidCloseState, h.controller.action(.cancel_close));
    for ([_]app.controller.Action{ .save, .validate, .undo, .redo }) |value| try std.testing.expectError(error.CompositionActive, h.controller.action(value));
    try std.testing.expectError(error.InvalidFocus, h.controller.paste("unsafe"));
    try std.testing.expect(h.controller.requested == null and !h.controller.quit_requested);
    var invalid: ui.input.Event = .{ .window_id = 7, .timestamp_ns = 1, .sequence = 1, .schema_version = 99, .payload = .{ .close = {} } };
    try std.testing.expectError(error.UnsupportedVersion, h.controller.handle(&invalid));
    try std.testing.expect(!h.controller.modal_close);
}
