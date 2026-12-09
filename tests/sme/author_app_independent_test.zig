//! Independent TASK018 application consumer regressions against f440b28.
//! Public controller/workspace/UI calls only. No SDL or whole-bank review.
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
        const id = try self.workspace.create(root, .{ .source_bytes = app.controller.text_capacity }, .{});
        self.controller = try a.create(app.Controller);
        errdefer a.destroy(self.controller);
        self.controller.* = try app.Controller.init(&self.workspace, id, 7, 800, 600);
        self.controller.dispatcher.window_focused = true;
        self.controller.focusSource();
        try self.controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
    }
    fn deinit(self: *Harness) void {
        a.destroy(self.controller);
        self.workspace.deinit();
    }
    fn send(self: *Harness, payload: @FieldType(ui.input.Event, "payload")) !void {
        const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = self.sequence, .sequence = self.sequence,
            .session_epoch = self.controller.dispatcher.epoch, .payload = payload };
        self.sequence += 1;
        try self.controller.handle(&event);
    }
};

test "independent app input fault still admits explicit dirty-close decision" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    const revision = h.controller.revision;
    _ = h.controller.dispatcher.inputFault();
    try h.send(.{ .commit = try ui.input.Text.init("late rejected text") });
    try std.testing.expectEqual(revision, h.controller.revision);
    try h.send(.{ .close = {} });
    try std.testing.expect(h.controller.modal_close);
    try std.testing.expect(!h.controller.quit_requested);
    try std.testing.expect((try h.controller.document()).dirty());
}

test "independent app fault during close modal permits explicit discard" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    try h.send(.{ .close = {} });
    try std.testing.expect(h.controller.modal_close);
    _ = h.controller.dispatcher.inputFault();
    try h.controller.action(.discard_close);
    try std.testing.expect(h.controller.quit_requested);
    try std.testing.expect(h.controller.status == .closed);
}

test "independent app fault blocks edits and revision-bound save without consuming intent" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; h.sequence = 1; try h.init(tmp.dir); defer h.deinit();
    const revision = h.controller.revision;
    _ = h.controller.dispatcher.inputFault();
    try h.send(.{ .key = .{ .code = 22, .scan = 22, .modifiers = .{ .ctrl = true }, .down = true, .repeat = false } });
    try h.send(.{ .commit = try ui.input.Text.init("late") });
    try std.testing.expect(h.controller.requested == null);
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect(h.controller.dispatcher.faulted);
}
