//! New TASK018 app-consumer tests only. Events are synthetic; no native GUI,
//! keyboard/IME provenance, GPU renderer, or whole-bank acceptance is claimed.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Harness = struct {
    workspace: work.Workspace = undefined,
    controller: app.Controller = undefined,
    sequence: u64 = 1,
    fn init(self: *Harness, root: std.Io.Dir, saved: bool) !void {
        self.workspace = work.Workspace.init(a);
        errdefer self.workspace.deinit();
        const id = if (saved) try self.workspace.open(io, root, .{ .source_bytes = app.controller.text_capacity }) else try self.workspace.create(root, .{ .source_bytes = app.controller.text_capacity }, .{});
        self.controller = try app.Controller.init(&self.workspace, id, 7, 800, 600);
        self.controller.dispatcher.window_focused = true;
        self.controller.focusSource();
        try self.controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
    }
    fn deinit(self: *Harness) void { self.workspace.deinit(); }
    fn event(self: *Harness, payload: @FieldType(ui.input.Event, "payload")) !void {
        const e: ui.input.Event = .{ .window_id = 7, .timestamp_ns = self.sequence, .sequence = self.sequence, .session_epoch = self.controller.dispatcher.epoch, .payload = payload };
        self.sequence += 1;
        try self.controller.handle(&e);
    }
    fn key(self: *Harness, scan: u32, modifiers: ui.input.Modifiers) !void {
        try self.event(.{ .key = .{ .code = scan, .scan = scan, .modifiers = modifiers, .down = true, .repeat = false } });
    }
};
fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}

test "app committed UTF8 follows real event dispatch into exact document revision" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    h.controller.buffer.selectAll();
    try h.event(.{ .commit = try ui.input.Text.init("中文 👩‍🚀 é") });
    try std.testing.expectEqualStrings("中文 👩‍🚀 é", (try h.controller.document()).source());
    try std.testing.expectEqual(@as(u64, 2), h.controller.revision);
    try std.testing.expectEqualStrings(h.controller.buffer.bytes(), (try h.controller.document()).source());
}

test "app preedit never mutates source and suppresses destructive shortcuts" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    const revision = h.controller.revision;
    try h.event(.{ .composition = try ui.input.Text.init("拼音") });
    try h.key(42, .{});
    try h.key(22, .{ .ctrl = true });
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect(h.controller.requested == null);
    try h.key(41, .{});
    try std.testing.expect(!h.controller.dispatcher.composition.active);
    try std.testing.expect(!h.controller.dispatcher.text_active);
    try h.event(.{ .commit = try ui.input.Text.init("late") });
    try std.testing.expectEqual(revision, h.controller.revision);
}

test "app physical undo redo rebind buffer without reinterpreting text as shortcuts" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    const original = try a.dupe(u8, h.controller.buffer.bytes()); defer a.free(original);
    h.controller.buffer.selectAll();
    try h.event(.{ .commit = try ui.input.Text.init("z") });
    try std.testing.expectEqualStrings("z", h.controller.buffer.bytes());
    try h.key(29, .{ .ctrl = true });
    try std.testing.expectEqualStrings(original, h.controller.buffer.bytes());
    try h.key(29, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqualStrings("z", h.controller.buffer.bytes());
    try std.testing.expectEqualStrings("z", (try h.controller.document()).source());
}

test "app grapheme physical movement and deletion preserve selection boundaries" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    h.controller.buffer.selectAll();
    try h.event(.{ .commit = try ui.input.Text.init("a👩‍🚀b") });
    try h.key(80, .{});
    try h.key(42, .{});
    try std.testing.expectEqualStrings("ab", h.controller.buffer.bytes());
    try h.key(79, .{ .shift = true });
    try std.testing.expectEqualStrings("b", h.controller.buffer.selected());
}

test "app stale source revision rejects edit atomically" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    const doc = try h.controller.document();
    _ = try doc.replace(doc.revision, "externally changed");
    const old = try a.dupe(u8, h.controller.buffer.bytes()); defer a.free(old);
    try std.testing.expectError(error.StaleRevision, h.event(.{ .commit = try ui.input.Text.init("x") }));
    try std.testing.expectEqualStrings(old, h.controller.buffer.bytes());
    try std.testing.expectEqualStrings("externally changed", doc.source());
}

test "app save intent remains bound to the revision of the shortcut" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    try h.key(22, .{ .ctrl = true });
    try h.event(.{ .commit = try ui.input.Text.init("\n# newer") });
    try std.testing.expectError(error.StaleRevision, h.controller.runRequested(io, .{}));
    try std.testing.expect(h.controller.requested == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{}));
}

test "app toolbar mouse release routes action only within pressed target" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    try h.event(.{ .pointer_down = .{ .point = .{ .x = 20, .y = 20 }, .button = 1, .clicks = 1 } });
    try h.event(.{ .pointer_up = .{ .point = .{ .x = 300, .y = 20 }, .button = 1 } });
    try std.testing.expect(h.controller.requested == null);
    try h.event(.{ .pointer_down = .{ .point = .{ .x = 20, .y = 20 }, .button = 1, .clicks = 1 } });
    try h.event(.{ .pointer_up = .{ .point = .{ .x = 20, .y = 20 }, .button = 1 } });
    try std.testing.expectEqual(app.controller.Action.validate, h.controller.requested.?.action);
}

test "app dirty close modal captures keyboard and retains unsaved work on cancel" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    try h.event(.{ .close = {} });
    try std.testing.expect(h.controller.modal_close);
    try std.testing.expect(h.controller.dispatcher.window_focused);
    try std.testing.expect(!h.controller.quit_requested);
    try h.key(22, .{ .ctrl = true });
    try std.testing.expect(h.controller.requested == null);
    try h.key(41, .{});
    try std.testing.expect(!h.controller.modal_close);
    try std.testing.expect((try h.controller.document()).dirty());
    try std.testing.expect(h.controller.dispatcher.closure_unverified);
}

test "app focus loss clears pressed target and rejects queued text" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = .{}; try h.init(tmp.dir, false); defer h.deinit();
    const revision = h.controller.revision;
    try h.event(.{ .focus = false });
    try h.event(.{ .commit = try ui.input.Text.init("late") });
    try h.key(42, .{});
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect(h.controller.pressed == null);
}

test "app invalid draft save reports shared parse failure without replacing disk" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var h: Harness = .{}; try h.init(tmp.dir, true); defer h.deinit();
    const before = try a.dupe(u8, h.controller.buffer.bytes()); defer a.free(before);
    h.controller.buffer.selectAll();
    try h.event(.{ .commit = try ui.input.Text.init("invalid") });
    try h.key(22, .{ .ctrl = true });
    h.controller.runRequested(io, .{}) catch {};
    try std.testing.expect(h.controller.status == .failed);
    const after = try tmp.dir.readFileAlloc(io, "project.toml", a, .limited(65536)); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "app actual event save compiles exact shared source and reopens matching bytes" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var h: Harness = .{}; try h.init(tmp.dir, true); defer h.deinit();
    try h.event(.{ .commit = try ui.input.Text.init("\n# Chinese annotation 中文\n") });
    try h.key(22, .{ .ctrl = true });
    try h.controller.runRequested(io, .{});
    try std.testing.expect(h.controller.status == .saved);
    try std.testing.expect(!((try h.controller.document()).dirty()));
    const id = try h.workspace.open(io, tmp.dir, .{});
    try std.testing.expectEqualStrings(h.controller.buffer.bytes(), (try h.workspace.get(id)).source());
    try std.testing.expectEqual(h.controller.revision, h.controller.status.saved.revision);
    try std.testing.expectEqual(@as(u64, 17), h.controller.status.saved.generation);
}

test "session guard rejects legacy untagged other-window stale and flagged text" {
    var session = try app.session.Session.init(7);
    try session.began(true, 42);
    try std.testing.expect(session.accepts(7, 42, 1, 0));
    try std.testing.expect(session.accepts(7, 42, 2, 0));
    try std.testing.expect(!session.accepts(7, 0, 0, 0));
    try std.testing.expect(!session.accepts(8, 42, 1, 0));
    try std.testing.expect(!session.accepts(7, 41, 1, 0));
    try std.testing.expect(!session.accepts(7, 42, 99, 0));
    try std.testing.expect(!session.accepts(7, 42, 1, 1));
}

test "session UNKNOWN never authorizes reopening or late insertion" {
    var session = try app.session.Session.init(7);
    try session.began(true, 42);
    session.retire();
    try session.closed(true, 7, 42, .unknown);
    try std.testing.expect(!session.mayBegin());
    try std.testing.expect(!session.accepts(7, 42, 1, 0));
    try std.testing.expectError(error.NativeClosureUnverified, session.began(true, 43));
}

test "session failed nonzero Begin retains quarantined ID until exact COMPLETE" {
    var session = try app.session.Session.init(7);
    try std.testing.expectError(error.NativeBeginFailed, session.began(false, 42));
    try std.testing.expectEqual(@as(u64, 42), session.token);
    try std.testing.expect(!session.mayBegin());
    try std.testing.expectError(error.InvalidNativeClose, session.closed(false, 7, 42, .complete));
    try std.testing.expect(!session.mayBegin());
    try session.closed(true, 7, 42, .complete);
    try std.testing.expect(session.mayBegin());
    try session.began(true, 43);
    try std.testing.expect(!session.accepts(7, 42, 1, 0));
}
