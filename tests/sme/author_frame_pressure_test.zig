//! Author bounded-frame tests using real FreeType/Noto, exact documents and
//! explicit coverage/hit state. No GPU device or native window is executed.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const view = @import("sme-author-app-host").view;
const a = std.testing.allocator;
const Harness = struct {
    workspace: work.Workspace,
    controller: *app.Controller,
    font: ui.font.Font,
    pixels: []u8,
    entries: []ui.atlas.Entry,
    atlas: ui.atlas.Atlas,
    quads: []render.Quad,
    hits: []view.Hit,
    frame: view.Frame,
    sequence: u64 = 1,
    fn init(self: *Harness, root: std.Io.Dir, width: f32, height: f32) !void {
        self.sequence = 1;
        self.workspace = work.Workspace.init(a);
        errdefer self.workspace.deinit();
        const id = try self.workspace.create(root, .{ .source_bytes = app.controller.text_capacity }, .{});
        self.controller = try a.create(app.Controller);
        errdefer a.destroy(self.controller);
        self.controller.* = try app.Controller.init(&self.workspace, id, 7, width, height);
        self.controller.dispatcher.window_focused = true;
        self.controller.focusSource();
        try self.controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        self.font = try ui.font.Font.initFile(ui.font.default_font_path);
        errdefer self.font.deinit();
        self.pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
        errdefer a.free(self.pixels);
        self.entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
        errdefer a.free(self.entries);
        self.atlas = try ui.atlas.Atlas.init(&self.font, ui.profile.atlas_width, ui.profile.atlas_height, self.pixels, self.entries);
        self.quads = try a.alloc(render.Quad, ui.profile.draw_quads);
        errdefer a.free(self.quads);
        self.hits = try a.alloc(view.Hit, ui.profile.draw_quads);
        self.frame = .{ .atlas = &self.atlas, .quads = self.quads, .hits = self.hits, .metrics = try ui.geometry.Metrics.init(.{ .x = width, .y = height }, .{ .x = width, .y = height }, 1) };
    }
    fn deinit(self: *Harness) void {
        a.free(self.hits);
        a.free(self.quads);
        a.free(self.entries);
        a.free(self.pixels);
        self.font.deinit();
        a.destroy(self.controller);
        self.workspace.deinit();
    }
    fn commit(self: *Harness, text: []const u8) !void {
        try std.testing.expect(text.len <= ui.input.max_text_bytes);
        const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = self.sequence, .sequence = self.sequence, .session_epoch = self.controller.dispatcher.epoch, .payload = .{ .commit = try ui.input.Text.init(text) } };
        self.sequence += 1;
        try self.controller.handle(&event);
        try std.testing.expectEqual(ui.dispatch.Outcome.document_changed, self.controller.last_outcome);
    }
    fn assertDocument(self: *Harness) !void {
        try std.testing.expectEqualStrings(self.controller.buffer.bytes(), (try self.controller.document()).source());
        try std.testing.expect(self.controller.buffer.bytes().len <= app.controller.text_capacity);
        var diagnostic: work.document.project.ProjectDiagnostic = .{};
        var parsed = try (try self.controller.document()).snapshot(a, &diagnostic);
        defer parsed.deinit();
        try std.testing.expectEqualStrings(self.controller.buffer.bytes(), parsed.originalSource());
    }
};

fn cjkComment(output: []u8, wrap: usize) ![]const u8 {
    var cursor: usize = 0;
    for (0..1100) |offset| {
        if (offset % wrap == 0) {
            output[cursor] = '#';
            output[cursor + 1] = ' ';
            cursor += 2;
        }
        var encoded: [4]u8 = undefined;
        const count = try std.unicode.utf8Encode(@intCast(0x4e00 + offset), &encoded);
        @memcpy(output[cursor..][0..count], encoded[0..count]);
        cursor += count;
        if (offset % wrap == wrap - 1 or offset == 1099) {
            output[cursor] = '\n';
            cursor += 1;
        }
    }
    return output[0..cursor];
}

test "right clipped supported glyphs do not occupy atlas or omitted hit positions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init(tmp.dir, 800, 600);
    defer h.deinit();
    var storage: [4095]u8 = undefined;
    try h.controller.buffer.setSelection(.{ .anchor = 0, .caret = 0 });
    try h.commit(try cjkComment(&storage, 1100));
    try h.assertDocument();
    const revision = h.controller.revision;
    _ = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expectEqual(view.Coverage.complete, h.frame.coverage);
    try std.testing.expect(h.atlas.count < 512);
    try std.testing.expectEqual(@as(usize, 0), h.frame.atlas_limited);
    for (h.frame.hits[0..h.frame.hit_count]) |hit| try std.testing.expect(hit.point.x < h.controller.layout.source.x + h.controller.layout.source.w);
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect((try h.controller.document()).dirty());
}

test "visible atlas saturation remains explicit and bounded across refresh frames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init(tmp.dir, 4096, 1200);
    defer h.deinit();
    var storage: [4095]u8 = undefined;
    try h.controller.buffer.setSelection(.{ .anchor = 0, .caret = 0 });
    try h.commit(try cjkComment(&storage, 70));
    try h.assertDocument();
    const source = try a.dupe(u8, h.controller.buffer.bytes());
    defer a.free(source);
    const revision = h.controller.revision;
    for (0..2) |_| {
        const commands = try h.frame.build(h.controller, "Text session inactive");
        try std.testing.expectEqual(view.Coverage.partial, h.frame.coverage);
        try std.testing.expect(h.frame.atlas_limited > 0);
        try std.testing.expect(h.atlas.count <= h.atlas.entries.len);
        for (commands) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
    }
    try std.testing.expectEqualStrings(source, (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
}

test "quad pressure excludes omitted hit geometry and retains usable dirty close frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init(tmp.dir, 8192, 600);
    defer h.deinit();
    const rows = ("#" ++ ("." ** 600) ++ "\n") ** 4;
    try h.controller.buffer.setSelection(.{ .anchor = 0, .caret = 0 });
    try h.commit(rows);
    try h.commit(rows);
    try h.assertDocument();
    const revision = h.controller.revision;
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expectEqual(view.Coverage.partial, h.frame.coverage);
    try std.testing.expect(commands.len <= ui.profile.draw_quads);
    const stop = h.frame.truncated_at orelse return error.ExpectedClippedSource;
    try std.testing.expectEqual(@as(?usize, null), h.frame.nearest(.{ .x = stop.x + 4, .y = stop.y + 8 }));
    try h.controller.action(.close);
    const modal = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(h.controller.modal_close and !h.controller.quit_requested);
    try std.testing.expectEqual(view.Coverage.chrome_only, h.frame.coverage);
    try std.testing.expectEqual(@as(usize, 0), h.frame.hit_count);
    for (modal) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
    try h.controller.action(.cancel_close);
    try std.testing.expect((try h.controller.document()).dirty());
    try std.testing.expectEqual(revision, h.controller.revision);
}

test "host frame recovery exposes chrome only and never hides device errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init(tmp.dir, 800, 600);
    defer h.deinit();
    const revision = h.controller.revision;
    const source = try a.dupe(u8, h.controller.buffer.bytes());
    defer a.free(source);
    // Explicit bounded storage injection exercises the actual host helper's
    // recoverable error path; this is not a claimed native allocation failure.
    h.frame.quads = h.quads[0..512];
    const commands = try h.frame.buildRecovering(h.controller, "Text session inactive");
    try std.testing.expectEqual(view.Coverage.chrome_only, h.frame.coverage);
    try std.testing.expect(h.frame.recovery_error.? == error.FrameCapacity);
    try std.testing.expect(h.controller.status.failed == error.FrameCapacity);
    try std.testing.expectEqual(@as(?usize, null), h.frame.nearest(.{ .x = 20, .y = 65 }));
    try std.testing.expect(commands.len > 0 and commands.len <= 512);
    try std.testing.expectEqualStrings(source, (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect(!view.recoverableFrameError(error.GpuFailure));
    try std.testing.expect(!view.recoverableFrameError(error.OutOfMemory));
}

test "startup recovery frame exposes only choice controls without document hit geometry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init(tmp.dir, 800, 600);
    defer h.deinit();
    var previous = try app.recovery.Autosave.init(std.testing.io, tmp.dir);
    defer previous.deinit(std.testing.io);
    try previous.save(std.testing.io, try h.controller.document());
    var recovery = try app.recovery_coordinator.Model.init(a, std.testing.io, &h.workspace, h.controller.document_id, 0, 10);
    defer recovery.deinit();
    try h.controller.attachRecovery(&recovery);
    const commands = try h.frame.buildRecovering(h.controller, "Text session inactive");
    try std.testing.expect(commands.len > 0);
    try std.testing.expectEqual(@as(usize, 0), h.frame.hit_count);
    try std.testing.expect(!h.frame.caret_visible);
    for (h.controller.layout.recoveryButtons(), [_]app.layout.Widget{ .recovery_restore, .recovery_keep, .recovery_discard }) |rect, widget| {
        try std.testing.expectEqual(@as(?u64, @intFromEnum(widget)), h.controller.registry.hit(.{ .x = rect.x + 2, .y = rect.y + 2 }));
    }
    try std.testing.expect(h.controller.registry.hit(.{ .x = 20, .y = 20 }) == null);
    for (commands) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
    try std.testing.expect((try h.controller.document()).dirty());
}
