//! Independent TASK018 frame consumer regressions. Calls the real FreeType/font
//! and app Frame builder; does not create a GPU device or execute SDL internals.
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

test "independent frame renders accepted emoji revision without escaping a frame error" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir); defer h.deinit();
    try h.replaceThroughEvent("# accepted draft 👩‍🚀");
    const revision = h.controller.revision;
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(commands.len != 0);
    try std.testing.expectEqual(revision, h.controller.revision);
    try std.testing.expectEqualStrings("# accepted draft 👩‍🚀", (try h.controller.document()).source());
    try std.testing.expect((try h.controller.document()).dirty());
}

test "independent frame missing offscreen glyph cannot abort visible ASCII frame" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir); defer h.deinit();
    // The emoji is far beyond the right-hand clip. It must not crash this frame.
    try h.replaceThroughEvent(("W" ** 300) ++ "👩");
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(commands.len != 0);
}

test "independent frame supported ASCII uses real pinned font and retains caret hit" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var h: Harness = undefined; try h.init(tmp.dir); defer h.deinit();
    try h.replaceThroughEvent("# text");
    const commands = try h.frame.build(h.controller, "Text session inactive");
    try std.testing.expect(commands.len != 0);
    try std.testing.expect(h.frame.caret_visible);
    try std.testing.expectEqual(@as(?usize, 0), h.frame.nearest(.{ .x = 16, .y = 65 }));
    for (commands) |quad| try render.validateQuad(quad, h.atlas.width, h.atlas.height, h.frame.viewport());
}
