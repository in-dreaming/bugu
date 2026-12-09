//! Author glyph-gap tests using real pinned FreeType/Noto frame construction.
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
            .metrics = try ui.geometry.Metrics.init(.{ .x = 800, .y = 600 }, .{ .x = 800, .y = 600 }, 1) };
    }
    fn deinit(self: *Harness) void {
        a.free(self.hits); a.free(self.quads); a.free(self.entries); a.free(self.pixels);
        self.font.deinit(); a.destroy(self.controller); self.workspace.deinit();
    }
    fn replaceThroughEvent(self: *Harness, text: []const u8) !void {
        self.controller.buffer.selectAll();
        const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = 1, .sequence = 1,
            .session_epoch = self.controller.dispatcher.epoch, .payload = .{ .commit = try ui.input.Text.init(text) } };
        try self.controller.handle(&event);
    }
};

test "missing glyph placeholders expose coverage and preserve exact source and caret boundaries" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir); defer h.deinit();
    const source = "# accepted 👩‍🚀";
    try h.replaceThroughEvent(source);
    const revision = h.controller.revision;
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(h.frame.missing_glyphs >= 2);
    try std.testing.expect(h.frame.caret_visible);
    for (h.frame.hits[0..h.frame.hit_count]) |hit| try std.testing.expect(ui.unicode.isBoundary(source, hit.byte));
    for (commands) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
    try std.testing.expectEqualStrings(source, h.controller.buffer.bytes());
    try std.testing.expectEqualStrings(source, (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expect((try h.controller.document()).dirty());
}

test "missing preedit glyph is nonfatal and never commits source" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir); defer h.deinit();
    try h.replaceThroughEvent("# ASCII");
    const revision = h.controller.revision;
    const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = 2, .sequence = 2,
        .session_epoch = h.controller.dispatcher.epoch, .payload = .{ .composition = try ui.input.Text.init("👩") } };
    try h.controller.handle(&event);
    _ = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(h.frame.missing_glyphs > 0);
    try std.testing.expectEqualStrings("# ASCII", (try h.controller.document()).source());
    try std.testing.expectEqual(revision, h.controller.revision);
}
