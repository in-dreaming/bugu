//! Independent bounded TASK018 capacity regressions on exact recovery4d.
//! Genuine font/frame and accepted-document events; no GPU device/SDL execution.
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
        self.frame = .{ .atlas = &self.atlas, .quads = self.quads, .hits = self.hits,
            .metrics = try ui.geometry.Metrics.init(.{ .x = width, .y = height }, .{ .x = width, .y = height }, 1) };
    }
    fn deinit(self: *Harness) void {
        a.free(self.hits); a.free(self.quads); a.free(self.entries); a.free(self.pixels);
        self.font.deinit(); a.destroy(self.controller); self.workspace.deinit();
    }
    fn commit(self: *Harness, text: []const u8) !void {
        try std.testing.expect(text.len <= ui.input.max_text_bytes);
        const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = self.sequence, .sequence = self.sequence,
            .session_epoch = self.controller.dispatcher.epoch, .payload = .{ .commit = try ui.input.Text.init(text) } };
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

test "independent capacity supported offscreen CJK comment retains a usable frame" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir, 800, 600); defer h.deinit();
    // Prepend a valid comment to the existing valid project. Every scalar is
    // present in the exact pinned font cmap; the complete event is3303 bytes.
    var comment: [3303]u8 = undefined;
    comment[0] = '#'; comment[1] = ' ';
    var cursor: usize = 2;
    for (0..1100) |offset| {
        var encoded: [4]u8 = undefined;
        const count = try std.unicode.utf8Encode(@intCast(0x4e00 + offset), &encoded);
        @memcpy(comment[cursor..][0..count], encoded[0..count]);
        cursor += count;
    }
    comment[cursor] = '\n'; cursor += 1;
    try std.testing.expectEqual(comment.len, cursor);
    try h.controller.buffer.setSelection(.{ .anchor = 0, .caret = 0 });
    try h.commit(&comment);
    try h.assertDocument();
    const source = try a.dupe(u8, h.controller.buffer.bytes()); defer a.free(source);
    const revision = h.controller.revision;
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(commands.len != 0);
    try std.testing.expectEqualStrings(source, (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect((try h.controller.document()).dirty());
}

test "independent capacity bounded comment events retain frame at supported wide viewport" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir, 8192, 600); defer h.deinit();
    // Eight visible-y comment rows,4800 supported dots,4816 added bytes. Each
    // actual event is2408 bytes, within4095. No artificial capacity is reduced.
    const row = "#" ++ ("." ** 600) ++ "\n";
    const four_rows = row ** 4;
    try std.testing.expectEqual(@as(usize, 2408), four_rows.len);
    try h.controller.buffer.setSelection(.{ .anchor = 0, .caret = 0 });
    try h.commit(four_rows);
    try h.commit(four_rows);
    try h.assertDocument();
    const source = try a.dupe(u8, h.controller.buffer.bytes()); defer a.free(source);
    const revision = h.controller.revision;
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(commands.len != 0);
    for (commands) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
    try std.testing.expectEqualStrings(source, (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
}
