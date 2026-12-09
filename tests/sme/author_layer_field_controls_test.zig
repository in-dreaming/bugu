//! Consumer tests: real pointer/key/text controller path and actual compiler.
//! Modeled session epochs exercise routing; they do not certify native input.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    preview: app.preview.Model,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    sequence: u64 = 0,
    fn create(root: std.Io.Dir, streaming: bool) !*Harness { return createLimited(root, streaming, .{}); }
    fn createLimited(root: std.Io.Dir, streaming: bool, limits: work.document.Limits) !*Harness {
        var source = try fixture.source(a, if (streaming) 1 else 9600, 1, "mono", 4);
        defer a.free(source);
        if (streaming) {
            const next = try std.mem.replaceOwned(u8, a, source, "\"multichannel\"]", "\"multichannel\",\"streaming\"]");
            a.free(source); source = next;
        }
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a), .preview = app.preview.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, limits);
        const controller = try a.create(app.Controller);
        controller.* = app.Controller.init(&self.workspace, self.id, 7, 960, 640) catch |err| { a.destroy(controller); return err; };
        // Publish only after fallible controller construction is complete.
        self.controller = controller;
        try controller.attachInspector(&self.inspector);
        try controller.attachPreview(&self.preview);
        controller.dispatcher.window_focused = true;
        self.preview.frame_count = 2048;
        return self;
    }
    fn deinit(self: *Harness) void {
        if (self.preview.owner.failure.retained_session) |retained| {
            retained.provider.fault.fail_close = false;
            self.preview.retryCleanup() catch @panic("real preview cleanup remains pending");
        }
        self.preview.deinit() catch @panic("real preview owner remains live");
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }
    fn doc(self: *Harness) !*work.Document { return self.workspace.get(self.id); }
    fn send(self: *Harness, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{ .window_id = 7, .sequence = self.sequence, .timestamp_ns = self.sequence,
            .session_epoch = self.controller.?.dispatcher.epoch, .payload = payload };
        try self.controller.?.handle(&event);
    }
    fn click(self: *Harness, rect: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
        try self.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn select(self: *Harness, table: app.source_edit.schema.Table) !void {
        self.inspector.refresh(try self.doc());
        const count = self.inspector.parsed.?.sourceAST().authors.len;
        for (0..count) |_| {
            if (self.inspector.parsed.?.sourceAST().authors[self.inspector.selected].table == table) return;
            try self.click(self.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoRecord;
    }
    fn field(self: *Harness, index: usize) !void {
        try self.select(.layers);
        if (self.inspector.page != .fields) {
            while (self.inspector.page != .fields) try self.click(self.controller.?.layout.inspector_buttons[2]);
        }
        try self.click(self.controller.?.layout.fieldRows()[index]);
        try std.testing.expect(self.controller.?.field_editor.active);
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), self.controller.?.textWidget());
    }
    fn text(self: *Harness, value: []const u8) !void {
        const c = self.controller.?;
        if (!c.dispatcher.text_active) {
            // Explicit modeled closure proof, never a native-window assertion.
            try c.dispatcher.beginSession(c.textWidget().?, 0, if (c.dispatcher.closure_unverified) .verified_native_close else .initial);
        }
        try self.send(.{ .commit = try ui.input.Text.init(value) });
    }
    fn apply(self: *Harness) !void { try self.click(self.controller.?.layout.fieldButtons()[0]); }
    fn validate(self: *Harness) !void {
        try self.click(self.controller.?.layout.toolbar[0]);
        try self.controller.?.runRequested(io, .{});
    }
};

test "Layer pointer select text Apply is one source transaction with undo redo and real validation" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.doc(); const original = try a.dupe(u8, doc.source()); defer a.free(original);
    const revision = doc.revision;
    try h.field(0);
    try std.testing.expectEqualStrings("0", h.controller.?.field_editor.editor.buffer.bytes());
    try h.text("-6.25");
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(original, doc.source());
    try h.apply();
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqualStrings(doc.source(), h.controller.?.buffer.bytes());
    try std.testing.expectEqual(@as(f32, -6.25), h.inspector.parsed.?.sourceAST().tables.layers[0].gain_db);
    const changed = try a.dupe(u8, doc.source()); defer a.free(changed);
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expect(h.inspector.product.?.current(doc));
    try h.click(h.controller.?.layout.toolbar[2]);
    try std.testing.expectEqualStrings(original, doc.source());
    try std.testing.expect(!doc.canUndo());
    try std.testing.expect(!h.inspector.product.?.current(doc));
    try h.click(h.controller.?.layout.toolbar[3]);
    try std.testing.expectEqualStrings(changed, doc.source());
    try std.testing.expect(doc.validation == .unchecked);
}

test "bad Layer values remain local and exact diagnostic and consumer bound are atomic" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.doc(); const revision = doc.revision;
    const cases = [_]struct { index: usize, literal: []const u8, err: anyerror }{
        .{ .index = 0, .literal = "1e999", .err = error.FieldOutOfRange },
        .{ .index = 0, .literal = "\"NaN\"", .err = error.InvalidFieldType },
        .{ .index = 1, .literal = "1", .err = error.InvalidFieldType },
        .{ .index = 2, .literal = "65536", .err = error.FieldOutOfRange },
        .{ .index = 2, .literal = "-1", .err = error.FieldOutOfRange },
    };
    for (cases) |case| {
        try h.field(case.index); try h.text(case.literal);
        try std.testing.expectError(case.err, h.apply());
        try std.testing.expectEqual(revision, doc.revision);
        try std.testing.expect(!doc.canUndo());
        try std.testing.expect(h.controller.?.field_editor.active);
        try std.testing.expect(h.controller.?.field_editor.diagnostic.context.line != null);
    }
    try h.field(0);
    try std.testing.expectError(error.SingleLine, h.text("1\nrequired=false"));
    try std.testing.expectEqual(revision, doc.revision);
    try h.controller.?.paste("4");
    try std.testing.expectError(error.DocumentTooLarge, h.controller.?.field_editor.apply(&h.inspector, doc, doc.source().len));
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(!doc.canUndo());
}

test "parse valid Layer required false reaches actual domain failure without invented location" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.field(1); try h.text("false"); try h.apply(); try h.validate();
    const doc = try h.doc();
    try std.testing.expect(doc.validation == .failed);
    try std.testing.expectEqual(error.InvalidMusicGraph, doc.validation.failed.cause);
    try std.testing.expect(doc.validation.failed.pipeline_failure != null);
    try std.testing.expect(h.inspector.product == null);
    try h.click(h.controller.?.layout.toolbar[2]); try h.validate();
    try std.testing.expect(doc.validation == .valid);
}

test "Layer editor owns identity and rejects source revision and selected-record replacement" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.doc();
    try h.field(2); try h.text("37");
    const selected = try a.dupe(u8, h.controller.?.field_editor.id()); defer a.free(selected);
    const next = try std.mem.concat(a, u8, &.{ doc.source(), "\n# external revision\n" }); defer a.free(next);
    _ = try doc.replace(doc.revision, next);
    h.inspector.refresh(doc); // Frees the Project that supplied the editor identity.
    try std.testing.expectEqualStrings(selected, h.controller.?.field_editor.id());
    try std.testing.expectError(error.StaleRevision, h.controller.?.action(.field_apply));
    try h.controller.?.syncInspectorControls();
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expect(h.controller.?.textWidget() == null);
}

test "Cancel navigation resize and modal capture cannot apply an abandoned Layer draft" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.doc(); const revision = doc.revision;
    try h.field(2); try h.text("37");
    try h.click(h.controller.?.layout.fieldButtons()[1]);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try h.field(2); try h.text("38");
    try h.click(h.controller.?.layout.inspector_buttons[1]);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try h.field(2); try h.text("39");
    try h.send(.{ .resize = .{ .x = 640, .y = 480 } });
    try std.testing.expect(!h.controller.?.field_editor.active);
    for (h.controller.?.registry.nodes[0..h.controller.?.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.field_value));
    try std.testing.expectEqual(revision, doc.revision);
    try h.send(.{ .resize = .{ .x = 960, .y = 640 } });
    try h.field(0);
    h.controller.?.modal_close = true;
    try std.testing.expectError(error.ModalCapture, h.controller.?.action(.field_apply));
    try std.testing.expectEqual(revision, doc.revision);
}

test "Layer text epochs composition clipboard and keyboard apply route only to active editor" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    const doc = try h.doc(); const revision = doc.revision;
    try h.field(2); try h.text("123");
    const old_epoch = h.controller.?.dispatcher.epoch;
    try h.send(.{ .key = .{ .code = 4, .scan = 4, .modifiers = .{ .ctrl = true }, .down = true, .repeat = false } });
    var copied_storage: [64]u8 = undefined;
    const copied = try h.controller.?.copyText(&copied_storage);
    try std.testing.expectEqualStrings("123", copied);
    try h.controller.?.finishCut(h.controller.?.textSelection(), copied);
    try std.testing.expectEqualStrings("", h.controller.?.field_editor.editor.buffer.bytes());
    try h.controller.?.paste("44");
    try h.send(.{ .composition = try ui.input.Text.init("5") });
    try std.testing.expectError(error.CompositionActive, h.controller.?.action(.field_apply));
    _ = h.controller.?.dispatcher.cancelComposition();
    try h.send(.{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqual(@as(u16, 44), h.inspector.parsed.?.sourceAST().tables.layers[0].drop_rank);
    try h.field(0); try h.text("-2");
    const field_before = try a.dupe(u8, h.controller.?.field_editor.editor.buffer.bytes()); defer a.free(field_before);
    h.sequence += 1;
    const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = old_epoch, .payload = .{ .commit = try ui.input.Text.init("999") } };
    try h.controller.?.handle(&stale);
    try std.testing.expectEqualStrings(field_before, h.controller.?.field_editor.editor.buffer.bytes());
    try std.testing.expectEqual(revision + 1, doc.revision);
    _ = h.controller.?.dispatcher.inputFault();
    try std.testing.expectError(error.CompositionActive, h.controller.?.action(.field_apply));
    try std.testing.expect(h.controller.?.textWidget() == null);
}

test "Layer Apply invalidates actual preview identity while preserving failed cleanup owner" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true); defer h.deinit();
    try h.validate(); try h.select(.states);
    const state = try app.preview.Model.selectedState(&h.inspector, try h.doc());
    const product = if (h.inspector.product) |*p| p else unreachable;
    try std.testing.expectError(error.SourceCloseFailed, h.preview.render(try h.doc(), product, state, .{ .frame_count = 2048, .source_fault = .{ .fail_close = true } }));
    const retained = h.preview.owner.failure.retained_session.?;
    try h.field(0); try h.text("-3"); try h.apply();
    try std.testing.expect(!product.current(try h.doc()));
    try std.testing.expect(h.preview.cleanupPending());
    try std.testing.expect(h.preview.owner.failure.retained_session.? == retained);
    try h.validate();
    try std.testing.expect(h.preview.owner.failure.retained_session.? == retained);
}

test "Layer editor drafts do not autosave until Apply and undo clean close preserves recovery contract" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    var recovery = try app.recovery_coordinator.Model.init(a, io, &h.workspace, h.id, 0, 1); defer recovery.deinit();
    try h.controller.?.attachRecovery(&recovery);
    try h.field(0); try h.text("-9"); try recovery.tick(1);
    try std.testing.expect(!recovery.autosave.?.payload_present);
    try h.apply(); try recovery.tick(2);
    try std.testing.expect(recovery.autosave.?.payload_present);
    var saved = try app.recovery.read(a, io, tmp.dir, &recovery.autosave.?.name); defer saved.deinit();
    try std.testing.expectEqualStrings((try h.doc()).source(), saved.source);
    try h.click(h.controller.?.layout.toolbar[2]);
    try h.controller.?.action(.close);
    try std.testing.expect(h.controller.?.quit_requested);
    try std.testing.expect(!recovery.autosave.?.payload_present);
}

test "Layer UI source capacity and full history fail before any source buffer divergence" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.createLimited(tmp.dir, false, .{ .history_entries = 1 }); defer h.deinit();
    try h.field(2); try h.text("7"); try h.apply();
    const doc = try h.doc(); const revision = doc.revision;
    const original = try a.dupe(u8, doc.source()); defer a.free(original);
    try h.field(2); try h.text("8");
    try std.testing.expectError(error.HistoryFull, h.apply());
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(original, h.controller.?.buffer.bytes());
    try std.testing.expect(h.controller.?.field_editor.active);

    var tmp2 = std.testing.tmpDir(.{}); defer tmp2.cleanup();
    const full = try Harness.create(tmp2.dir, false); defer full.deinit();
    const d = try full.doc(); const c = full.controller.?;
    const padding = try a.alloc(u8, app.controller.text_capacity - d.source().len); defer a.free(padding);
    @memset(padding, 'x'); padding[0] = '\n'; padding[1] = '#'; padding[padding.len - 1] = '\n';
    c.focusSource();
    try c.setTextSelection(.{ .anchor = c.buffer.bytes().len, .caret = c.buffer.bytes().len });
    try c.paste(padding);
    const before = d.revision;
    try full.field(0); try full.text("-1");
    try std.testing.expectError(error.DocumentTooLarge, full.apply());
    try std.testing.expectEqual(before, d.revision);
    try std.testing.expectEqualStrings(d.source(), c.buffer.bytes());
}

test "Layer field quads caret and pointer geometry share registered rectangles" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.field(0); try h.text("-12.5");
    var font = try ui.font.Font.initFile(ui.font.default_font_path); defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height); defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries); defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads); defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads); defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    _ = try frame.buildRecovering(h.controller.?, "modeled field input");
    try std.testing.expect(frame.caret_visible);
    try std.testing.expect(frame.field_hit_count > 1);
    try std.testing.expect(h.controller.?.layout.fieldValue().contains(.{ .x = frame.caret.x, .y = frame.caret.y }));
    try std.testing.expectEqual(@as(?usize, 0), frame.nearestField(frame.field_hits[0].point));
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), h.controller.?.registry.hit(frame.field_hits[0].point));
    // The actual host uses this same hit result to route selection to the field.
    try h.controller.?.setTextSelection(.{ .anchor = 0, .caret = frame.nearestField(frame.field_hits[1].point).? });
    try std.testing.expectEqualStrings("-", h.controller.?.field_editor.editor.buffer.selected());
    const source = try a.dupe(u8, (try h.doc()).source()); defer a.free(source);
    // A recoverable omitted frame removes unseen controls rather than leaving
    // an invisible editor interactive. Normal drawing can re-enable the rows.
    frame.quads = quads[0..1023];
    _ = try frame.buildRecovering(h.controller.?, "bounded fallback");
    try std.testing.expect(h.controller.?.field_render_suspended);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expectError(error.FieldEditorHidden, h.controller.?.action(.field_gain));
    try std.testing.expectEqualStrings(source, (try h.doc()).source());
}

const render = @import("sme-ui-renderer");
const view = @import("sme-author-app-host").view;
const FieldFrame = struct {
    font: ui.font.Font,
    pixels: []u8,
    entries: []ui.atlas.Entry,
    atlas: ui.atlas.Atlas,
    quads: []render.Quad,
    hits: []view.Hit,
    frame: view.Frame,
    fn init(self: *FieldFrame) !void {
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
        self.frame = .{ .atlas = &self.atlas, .quads = self.quads, .hits = self.hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    }
    fn deinit(self: *FieldFrame) void {
        a.free(self.hits); a.free(self.quads); a.free(self.entries); a.free(self.pixels); self.font.deinit();
    }
};
fn expectOmittedFieldInert(h: *Harness, frame: *view.Frame) !void {
    const c = h.controller.?;
    const doc = try h.doc();
    const original = try a.dupe(u8, doc.source()); defer a.free(original);
    const revision = doc.revision;
    try std.testing.expect(!frame.field_budget_complete);
    try std.testing.expect(c.field_render_suspended);
    try std.testing.expect(!c.field_editor.active);
    try std.testing.expect(!c.dispatcher.text_active);
    try std.testing.expect(c.dispatcher.pending_effects.stop_text);
    try std.testing.expect(c.textWidget() == null);
    try std.testing.expect(!frame.caret_visible);
    try std.testing.expectEqual(@as(usize, 0), frame.field_hit_count);
    try std.testing.expect(frame.nearestField(.{ .x = 0, .y = 0 }) == null);
    for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id < @intFromEnum(app.layout.Widget.field_gain) or node.id > @intFromEnum(app.layout.Widget.field_cancel));
    // Late native-session text, pointer release and direct actions cannot apply
    // the now-invisible draft. The native adapter must consume stop_text.
    try h.send(.{ .commit = try ui.input.Text.init("999") });
    try h.click(c.layout.fieldButtons()[0]);
    try std.testing.expectError(error.FieldEditorHidden, c.action(.field_gain));
    try std.testing.expectError(error.StaleRevision, c.action(.field_apply));
    try std.testing.expectError(error.InvalidFocus, c.paste("999"));
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(original, doc.source());
}

test "exact 1024 quad soft budget omission retires field input and removes invisible controls" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.field(0); try h.text("-12.5");
    var drawing: FieldFrame = undefined; try drawing.init(); defer drawing.deinit();
    drawing.frame.quads = drawing.quads[0..1024];
    _ = try drawing.frame.buildRecovering(h.controller.?, "zero body budget");
    try std.testing.expect(drawing.frame.coverage == .partial);
    try std.testing.expect(drawing.frame.recovery_error == null);
    try expectOmittedFieldInert(h, &drawing.frame);
}

test "partial field block budget omission is inert and a complete frame re-enables rows only" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.field(0); try h.text("-12.5");
    var drawing: FieldFrame = undefined; try drawing.init(); defer drawing.deinit();
    _ = try drawing.frame.buildRecovering(h.controller.?, "measure actual field block");
    try std.testing.expect(drawing.frame.field_budget_complete);
    // Derive a budget inside the actual rendered block, not a guessed font or
    // chrome cost. This paints a prefix but omits the rest of the controls.
    const start = drawing.frame.field_block_start;
    const end = drawing.frame.field_block_end;
    try std.testing.expect(end > start + 8);
    const partial_capacity = 1024 + start + 8;
    try std.testing.expect(partial_capacity < drawing.quads.len);
    drawing.frame.quads = drawing.quads[0..partial_capacity];
    _ = try drawing.frame.buildRecovering(h.controller.?, "partial field budget");
    try std.testing.expect(drawing.frame.field_block_end > drawing.frame.field_block_start);
    try std.testing.expect(drawing.frame.recovery_error == null);
    try expectOmittedFieldInert(h, &drawing.frame);
    drawing.frame.quads = drawing.quads;
    _ = try drawing.frame.buildRecovering(h.controller.?, "complete field block");
    try std.testing.expect(drawing.frame.field_budget_complete);
    try std.testing.expect(!h.controller.?.field_render_suspended);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expect(!h.controller.?.dispatcher.text_active);
    try h.field(0); // Only explicit selection starts a new local draft.
    try std.testing.expectEqualStrings("0", h.controller.?.field_editor.editor.buffer.bytes());
}

test "intentional field viewport clipping does not masquerade as budget omission" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false); defer h.deinit();
    try h.field(0);
    const long = try a.alloc(u8, 3000); defer a.free(long); @memset(long, '1');
    try h.text(long);
    var drawing: FieldFrame = undefined; try drawing.init(); defer drawing.deinit();
    _ = try drawing.frame.buildRecovering(h.controller.?, "scrolled field prefix");
    try std.testing.expect(drawing.frame.field_budget_complete);
    try std.testing.expect(!h.controller.?.field_render_suspended);
    try std.testing.expect(h.controller.?.field_editor.active);
    try std.testing.expect(h.controller.?.dispatcher.text_active);
    try std.testing.expect(drawing.frame.caret_visible);
    try std.testing.expect(drawing.frame.field_hits[0].byte > 0);
    try h.controller.?.setTextSelection(.{ .anchor = 0, .caret = 0 });
    _ = try drawing.frame.buildRecovering(h.controller.?, "clipped field suffix");
    try std.testing.expect(drawing.frame.field_budget_complete);
    try std.testing.expect(h.controller.?.field_editor.active);
    try std.testing.expect(drawing.frame.caret_visible);
    try std.testing.expect(drawing.frame.field_hits[drawing.frame.field_hit_count - 1].byte < long.len);
    try std.testing.expectEqualStrings(long, h.controller.?.field_editor.editor.buffer.bytes());
    try std.testing.expect(!(try h.doc()).canUndo());
}
