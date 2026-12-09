//! Author consumers over the actual controller, shared compiler and finite runtime.
//! Synthetic pointer input and FreeType quads do not qualify a native GPU/IME.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const view = @import("sme-author-app-host").view;
const pipeline_fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const gain = @import("sme-runtime-layer-gain-fixture");
const runtime = app.preview.runtime;
const a = std.testing.allocator;
const io = std.testing.io;
const profile_widgets = [_]app.layout.Widget{ .profile_layer, .profile_parameter, .profile_bind, .profile_sampling, .profile_sfx, .profile_reset };
const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    preview: app.preview.Model,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    sequence: u64 = 0,
    fn create(root: std.Io.Dir, streaming: bool) !*Harness {
        var source = try pipeline_fixture.source(a, if (streaming) 1 else 9600, 1, "mono", 4);
        defer a.free(source);
        const declared = try std.mem.replaceOwned(u8, a, source, "\"multichannel\"]", if (streaming) "\"multichannel\",\"curves\",\"logic\",\"streaming\"]" else "\"multichannel\",\"curves\",\"logic\"]");
        a.free(source); source = declared;
        const mapped = try std.mem.replaceOwned(u8, a, source, "bus=\"master\"\n[[buses]]", "bus=\"master\"\ngain_curve=\"preview-linear\"\n[[buses]]");
        a.free(source); source = mapped;
        const authored = try std.mem.concat(a, u8, &.{ source, gain.logic_source,
            "\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\ninitial=1\nattack_frames=64\nrelease_frames=64\n" ++
            "[[curves]]\nid=\"preview-linear\"\npoints={first=0,count=2}\n" ++
            "[[curve_points]]\nid=\"preview-zero\"\nposition=0\nvalue=0\n" ++
            "[[curve_points]]\nid=\"preview-one\"\nposition=1\nvalue=1\n" });
        a.free(source); source = authored;
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a), .preview = app.preview.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        const controller = try a.create(app.Controller);
        controller.* = app.Controller.init(&self.workspace, self.id, 7, 960, 640) catch |err| { a.destroy(controller); return err; };
        self.controller = controller;
        try controller.attachInspector(&self.inspector);
        try controller.attachPreview(&self.preview);
        controller.dispatcher.window_focused = true;
        controller.focusSource();
        // No native-close proof is fabricated by these modeled pointer tests.
        self.preview.frame_count = 2048;
        return self;
    }
    fn deinit(self: *Harness) void {
        if (self.preview.owner.failure.retained_session) |retained| {
            retained.provider.fault.fail_close = false;
            self.preview.retryCleanup() catch @panic("Actual preview owner remains live");
        }
        self.preview.deinit() catch @panic("Actual preview owner remains live");
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }
    fn document(self: *Harness) !*work.Document { return self.workspace.get(self.id); }
    fn send(self: *Harness, window: u32, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{ .window_id = window, .sequence = self.sequence, .timestamp_ns = self.sequence,
            .session_epoch = self.controller.?.dispatcher.epoch, .payload = payload };
        try self.controller.?.handle(&event);
    }
    fn clickRect(self: *Harness, window: u32, rect: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
        try self.send(window, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(window, .{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn click(self: *Harness, index: usize) !void { try self.clickRect(7, self.controller.?.layout.profile_buttons[index]); }
    fn select(self: *Harness, comptime table: anytype) !void {
        self.inspector.refresh(try self.document());
        const parsed = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
        for (0..parsed.sourceAST().authors.len) |_| {
            if (parsed.sourceAST().authors[self.inspector.selected].table == table) return;
            try self.clickRect(7, self.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoSelectedRecord;
    }
    fn bind(self: *Harness) !void {
        try self.select(.layers); try self.click(0);
        try self.select(.parameters); try self.click(1);
        try self.click(2);
    }
    fn validate(self: *Harness) !void {
        try self.clickRect(7, self.controller.?.layout.toolbar[0]);
        try self.controller.?.runRequested(io, .{});
        try std.testing.expect(self.inspector.product != null);
    }
    fn edit(self: *Harness, bytes: []const u8, replace: bool) !void {
        self.controller.?.focusSource();
        if (replace) self.controller.?.buffer.selectAll()
        else { const end = self.controller.?.buffer.bytes().len; try self.controller.?.buffer.setSelection(.{ .anchor = end, .caret = end }); }
        // The genuine controller clipboard path mutates the transactional buffer
        // and Document together, without inventing a reopened text session.
        try self.controller.?.paste(bytes);
    }
};

test "profile pointer picks bind exact parsed IDs and independently own temporary bindings" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.document(); const revision = doc.revision;
    const source = try a.dupe(u8, doc.source()); defer a.free(source);
    try h.bind();
    const selected = h.controller.?.profile_selection;
    const owned = h.preview.runtime_config.?;
    try std.testing.expectEqual(@as(usize, 1), owned.value.layer_gain.bindings.len);
    try std.testing.expectEqual(gain.layer_ids[0], selected.layer.?);
    try std.testing.expectEqual(gain.parameter, selected.parameter.?);
    try std.testing.expectEqual(selected.layer.?, owned.value.layer_gain.bindings[0].layer);
    try std.testing.expectEqual(selected.parameter.?, owned.value.layer_gain.bindings[0].parameter);
    const clone = try owned.clone(); defer clone.destroy();
    try std.testing.expect(clone.value.layer_gain.bindings.ptr != owned.value.layer_gain.bindings.ptr);
    try h.click(3); // Replaces the owner after cloning; retained clone stays valid.
    try std.testing.expectEqual(selected.layer.?, clone.value.layer_gain.bindings[0].layer);
    try std.testing.expectEqualStrings(source, doc.source());
    try std.testing.expectEqual(revision, doc.revision);
}

test "pointer Sampling and SFX mode reach actual compiled finite runtime and owned Capture" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.bind(); try h.click(3); try h.click(4);
    try h.validate(); try h.select(.states);
    try h.clickRect(7, h.controller.?.layout.preview_buttons[0]);
    try h.controller.?.runRequested(io, .{});
    const product = if (h.inspector.product) |*value| value else unreachable;
    const result = try h.preview.owner.result(try h.document(), product);
    try std.testing.expect(runtime.configuration.equal(h.preview.runtime_config.?.value, result.capture.owned_config.value));
    try std.testing.expect(result.capture.owned_config.value.layer_gain.bindings.ptr != h.preview.runtime_config.?.value.layer_gain.bindings.ptr);
    try std.testing.expectEqual(.observed_control_v1, result.capture.owned_config.value.layer_gain.parameter_sampling);
    try std.testing.expectEqual(.bounded_v1, result.capture.owned_config.value.sfx_generation_custody);
    try std.testing.expectEqualDeep(product.receipt.artifact_hash, result.compiled_artifact_sha256);
    try std.testing.expect(result.capture.submissions.len == 1 and result.capture.receipts.len >= 2);
    var peak: f32 = 0; for (result.capture.pcm) |sample| peak = @max(peak, @abs(sample));
    try std.testing.expect(peak > 0.001);
    try std.testing.expect(!result.complete_recording and !result.replay_verified);
    try std.testing.expectEqual(@as(u64, 0), result.shutdown.live_instances);
}

test "profile wrong table missing selection invalid draft and foreign pointer reject without mutation" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.document(); const original_revision = doc.revision;
    try h.clickRect(8, h.controller.?.layout.profile_buttons[4]);
    try std.testing.expect(h.preview.runtime_config == null);
    try h.select(.states);
    try std.testing.expectError(error.SelectLayerForBinding, h.click(0));
    try std.testing.expectError(error.SelectParameterForBinding, h.click(1));
    h.inspector.selected = std.math.maxInt(usize);
    try std.testing.expectError(error.NoSelectedRecord, h.click(0));
    try std.testing.expectEqual(original_revision, doc.revision);
    try std.testing.expect(h.preview.runtime_config == null);
    try h.edit("[invalid", true);
    const revision = doc.revision;
    try std.testing.expectError(error.InvalidDraft, h.click(0));
    try std.testing.expect(h.preview.runtime_config == null);
    try std.testing.expectEqualStrings("[invalid", doc.source());
    try std.testing.expectEqual(revision, doc.revision);
}

test "source edits stale profile picks and pointer configuration changes stale queued render" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.bind(); const config_revision = h.preview.config_revision;
    try h.edit("\n# later draft\n", false);
    try std.testing.expectError(error.StaleProfileSelection, h.click(2));
    try std.testing.expectEqual(config_revision, h.preview.config_revision);
    try h.bind(); try h.validate(); try h.select(.states);
    try h.clickRect(7, h.controller.?.layout.preview_buttons[0]);
    try h.click(4);
    try std.testing.expectError(error.StalePreviewConfig, h.controller.?.runRequested(io, .{}));
    try std.testing.expect(h.preview.owner.identity == null and h.preview.owner.product == null);
    try std.testing.expect((try h.document()).dirty());
}

test "rebinding preserves ramps bounded append rejects and pointer Default releases config" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.bind();
    var original = h.preview.runtime_config.?.value.layer_gain.bindings[0];
    original.ramps = .{ .attack = .{ .quarter_beats = .{ .numerator = 1, .denominator = 4 } }, .release = .{ .frames = 55 } };
    original.output_policy = .clamp;
    var config = app.profile.config(&h.preview); config.layer_gain.bindings = &.{original};
    try h.preview.setRuntimeConfig(config);
    try h.click(2);
    try std.testing.expectEqual(@as(usize, 1), h.preview.runtime_config.?.value.layer_gain.bindings.len);
    try std.testing.expectEqualDeep(original, h.preview.runtime_config.?.value.layer_gain.bindings[0]);
    var full: [64]runtime.configuration.Binding = undefined;
    for (&full, 0..) |*binding, i| {
        var name: [40]u8 = undefined;
        binding.* = .{ .layer = try runtime.music.LayerId.fromName(try std.fmt.bufPrint(&name, "other-layer-{d}", .{i})), .parameter = gain.parameter };
    }
    config = app.profile.config(&h.preview); config.layer_gain.bindings = &full;
    try h.preview.setRuntimeConfig(config);
    const revision = h.preview.config_revision;
    try std.testing.expectError(error.ProfileBindingCapacity, h.click(2));
    try std.testing.expectEqual(revision, h.preview.config_revision);
    try std.testing.expectEqualDeep(@as([]const runtime.configuration.Binding, &full), h.preview.runtime_config.?.value.layer_gain.bindings);
    try h.click(5);
    try std.testing.expect(h.preview.runtime_config == null);
    try std.testing.expect(h.controller.?.profile_selection.layer == null and h.controller.?.profile_selection.parameter == null);
}

test "actual retained close blocks profile controls while dirty modal and retry remain usable" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true); defer h.deinit();
    try h.bind(); try h.click(3); try h.click(4); try h.validate(); try h.select(.states);
    const state = try app.preview.Model.selectedState(&h.inspector, try h.document());
    const product = if (h.inspector.product) |*value| value else unreachable;
    var options = h.preview.renderOptions(); options.source_fault = .{ .fail_close = true };
    try std.testing.expectError(error.SourceCloseFailed, h.preview.render(try h.document(), product, state, options));
    const retained = h.preview.owner.failure.retained_session.?;
    const owner = retained.owned_config;
    const revision = h.preview.config_revision;
    for (0..6) |i| try std.testing.expectError(error.PreviewCleanupPending, h.click(i));
    try std.testing.expectEqual(revision, h.preview.config_revision);
    try std.testing.expectEqual(owner, retained.owned_config);
    try h.edit("\n# still owned\n", false);
    try h.clickRect(7, h.controller.?.layout.toolbar[4]);
    try std.testing.expect(h.controller.?.modal_close and !h.controller.?.quit_requested);
    try std.testing.expectError(error.SourceCloseFailed, h.clickRect(7, h.controller.?.layout.discard));
    try std.testing.expectEqual(retained, h.preview.owner.failure.retained_session.?);
    try h.clickRect(7, h.controller.?.layout.cancel);
    retained.provider.fault.fail_close = false;
    try h.clickRect(7, h.controller.?.layout.preview_buttons[1]);
    try std.testing.expect(!h.preview.cleanupPending());
    try h.click(5);
    _ = h.controller.?.dispatcher.inputFault();
    try h.click(4); // Fault controls never route profile actions.
    try std.testing.expect(h.preview.runtime_config == null);
    try std.testing.expect((try h.document()).dirty() and !h.controller.?.quit_requested);
}

const FrameStorage = struct {
    font: ui.font.Font,
    pixels: []u8,
    entries: []ui.atlas.Entry,
    atlas: ui.atlas.Atlas,
    quads: []render.Quad,
    hits: []view.Hit,
    frame: view.Frame,
    fn init(self: *FrameStorage) !void {
        self.font = try ui.font.Font.initFile(ui.font.default_font_path); errdefer self.font.deinit();
        self.pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height); errdefer a.free(self.pixels);
        self.entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries); errdefer a.free(self.entries);
        self.atlas = try ui.atlas.Atlas.init(&self.font, ui.profile.atlas_width, ui.profile.atlas_height, self.pixels, self.entries);
        self.quads = try a.alloc(render.Quad, ui.profile.draw_quads); errdefer a.free(self.quads);
        self.hits = try a.alloc(view.Hit, ui.profile.draw_quads);
        self.frame = .{ .atlas = &self.atlas, .quads = self.quads, .hits = self.hits,
            .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    }
    fn deinit(self: *FrameStorage) void { a.free(self.hits); a.free(self.quads); a.free(self.entries); a.free(self.pixels); self.font.deinit(); }
    fn checkControls(self: *FrameStorage, h: *Harness, commands: []const render.Quad) !void {
        for (commands) |quad| try render.validateQuad(quad, self.atlas.width, self.atlas.height, self.frame.viewport());
        for (profile_widgets, h.controller.?.layout.profile_buttons) |widget, rect| {
            try std.testing.expectEqual(@as(?u64, @intFromEnum(widget)), h.controller.?.registry.hit(.{ .x = rect.x + 2, .y = rect.y + 2 }));
            var painted = false;
            for (commands) |quad| if (quad.viewport[3] == 1 and std.meta.eql(quad.rect, [4]f32{ rect.x, rect.y, rect.w, rect.h })) {
                try std.testing.expect(quad.clip[0] <= rect.x and quad.clip[1] <= rect.y and quad.clip[2] >= rect.x + rect.w and quad.clip[3] >= rect.y + rect.h);
                painted = true; break;
            };
            try std.testing.expect(painted);
        }
    }
};

test "real font profile frames keep painted controls and hit regions coherent through resize and pressure" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    var f: FrameStorage = undefined; try f.init(); defer f.deinit();
    const doc = try h.document(); const revision = doc.revision;
    const source = try a.dupe(u8, doc.source()); defer a.free(source);
    try f.checkControls(h, try f.frame.buildRecovering(h.controller.?, "Text session inactive"));
    try h.send(7, .{ .resize = .{ .x = 640, .y = 480 } });
    f.frame.metrics = try ui.geometry.Metrics.init(.{ .x = 640, .y = 480 }, .{ .x = 640, .y = 480 }, 1);
    const narrow = try f.frame.buildRecovering(h.controller.?, "Text session inactive");
    for (narrow) |quad| try render.validateQuad(quad, f.atlas.width, f.atlas.height, f.frame.viewport());
    for (h.controller.?.registry.nodes[0..h.controller.?.registry.len]) |node| for (profile_widgets) |widget| try std.testing.expect(node.id != @intFromEnum(widget));
    try h.send(7, .{ .resize = .{ .x = 960, .y = 240 } });
    f.frame.metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 240 }, .{ .x = 960, .y = 240 }, 1);
    try f.checkControls(h, try f.frame.buildRecovering(h.controller.?, "Text session inactive"));
    f.frame.quads = f.quads[0..512];
    try f.checkControls(h, try f.frame.buildRecovering(h.controller.?, "Text session inactive"));
    try std.testing.expectEqual(view.Coverage.chrome_only, f.frame.coverage);
    try std.testing.expect(f.frame.recovery_error.? == error.FrameCapacity);
    try std.testing.expectEqual(@as(usize, 0), f.frame.hit_count);
    try std.testing.expectEqual(@as(?usize, null), f.frame.nearest(.{ .x = 20, .y = 70 }));
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(source, doc.source());
    try h.edit("\n# dirty close\n", false);
    try h.clickRect(7, h.controller.?.layout.toolbar[4]);
    _ = try f.frame.buildRecovering(h.controller.?, "Text session inactive");
    try std.testing.expect(h.controller.?.modal_close and h.controller.?.registry.len == 2);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.cancel_close)), h.controller.?.registry.hit(.{ .x = h.controller.?.layout.cancel.x + 2, .y = h.controller.?.layout.cancel.y + 2 }));
    try h.clickRect(7, h.controller.?.layout.cancel);
    try std.testing.expect((try h.document()).dirty() and !h.controller.?.quit_requested);
}
