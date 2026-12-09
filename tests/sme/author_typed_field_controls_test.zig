//! New implementation tests for reachable typed inspector consumers. Modeled
//! pointer/key/text epochs do not qualify real GPU input, Windows or native IME.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const fields = app.field_edit;
const schema = app.source_edit.schema;
const a = std.testing.allocator;
const io = std.testing.io;
const extra =
    \\[[tempo_meters]]
    \\id="meter"
    \\[[anchors]]
    \\id="anchor"
    \\[[beat_groups]]
    \\id="group"
    \\value=1
    \\[[fills]]
    \\id="fill"
    \\source_exit="exit"
    \\target_entry="entry"
    \\[[fill_steps]]
    \\id="step"
    \\segment="loop"
    \\entry="entry"
    \\exit="exit"
    \\[[bus_sends]]
    \\id="send"
    \\target="master"
    \\[[sidechains]]
    \\id="shared"
    \\source_bus="master"
    \\target_bus="master"
    \\[[stingers]]
    \\id="sting"
    \\segment="loop"
    \\cue="entry"
    \\[[curves]]
    \\id="shared"
    \\[[curve_points]]
    \\id="point"
    \\[[parameters]]
    \\id="intensity"
    \\[[contexts]]
    \\id="context"
    \\[[transitions]]
    \\id="transition"
    \\from="idle"
    \\to="idle"
    \\selector="fixed"
    \\source_exit="exit"
    \\target_entry="entry"
    \\[[transition_paths]]
    \\id="path"
    \\transition="transition"
    \\source_exit="exit"
    \\target_entry="entry"
    \\
;
const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    sequence: u64 = 0,
    fn create(root: std.Io.Dir, extras: bool) !*Harness {
        return createWithExtra(root, if (extras) extra else "");
    }
    fn createWithExtra(root: std.Io.Dir, suffix: []const u8) !*Harness {
        const base = try fixture.source(a, 9600, 1, "mono", 4);
        defer a.free(base);
        const source = try std.mem.concat(a, u8, &.{ base, suffix });
        defer a.free(source);
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        const controller = try a.create(app.Controller);
        controller.* = app.Controller.init(&self.workspace, self.id, 7, 960, 640) catch |err| {
            a.destroy(controller);
            return err;
        };
        self.controller = controller;
        try controller.attachInspector(&self.inspector);
        controller.dispatcher.window_focused = true;
        return self;
    }
    fn deinit(self: *Harness) void {
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }
    fn doc(self: *Harness) !*work.Document {
        return self.workspace.get(self.id);
    }
    fn send(self: *Harness, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{ .window_id = 7, .sequence = self.sequence, .timestamp_ns = self.sequence, .session_epoch = self.controller.?.dispatcher.epoch, .payload = payload };
        try self.controller.?.handle(&event);
    }
    fn click(self: *Harness, rect: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
        try self.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn select(self: *Harness, table: schema.Table) !void {
        while (self.inspector.page != .fields) try self.click(self.controller.?.layout.inspector_buttons[2]);
        const count = self.inspector.parsed.?.sourceAST().authors.len;
        for (0..count) |_| {
            if (self.inspector.parsed.?.sourceAST().authors[self.inspector.selected].table == table) return;
            try self.click(self.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoRecord;
    }
    fn find(self: *Harness, table: schema.Table, name: []const u8) !usize {
        try self.select(table);
        for (0..fields.pageCount(&self.inspector)) |_| {
            for (0..fields.page_size) |row| if (fields.visible(&self.inspector, row)) |descriptor| {
                if (std.mem.eql(u8, descriptor.name, name)) return row;
            };
            try self.click(self.controller.?.layout.fieldPaging()[1]);
        }
        return error.NoField;
    }
    fn field(self: *Harness, table: schema.Table, name: []const u8) !void {
        const row = try self.find(table, name);
        try self.click(self.controller.?.layout.fieldRows()[row]);
        try std.testing.expect(self.controller.?.field_editor.active);
        try std.testing.expectEqualStrings(name, self.controller.?.field_editor.field.?.name);
    }
    fn text(self: *Harness, value: []const u8) !void {
        const c = self.controller.?;
        if (!c.dispatcher.text_active) try c.dispatcher.beginSession(c.textWidget().?, 0, if (c.dispatcher.closure_unverified) .verified_native_close else .initial);
        try self.send(.{ .commit = try ui.input.Text.init(value) });
    }
    fn apply(self: *Harness) !void {
        try self.click(self.controller.?.layout.fieldButtons()[0]);
    }
    fn key(self: *Harness, scan: u32) !void {
        try self.send(.{ .key = .{ .code = scan, .scan = scan, .modifiers = .{}, .down = true, .repeat = false } });
        try self.send(.{ .key = .{ .code = scan, .scan = scan, .modifiers = .{}, .down = false, .repeat = false } });
    }
    fn validate(self: *Harness) !void {
        try self.click(self.controller.?.layout.toolbar[0]);
        try self.controller.?.runRequested(io, .{});
    }
};

test "descriptors derive every supported record field and share parser boolean reference enum types" {
    inline for (fields.supported_tables) |table| {
        const T = schema.Record(table);
        const expected = if (table == .beat_groups) 1 else std.meta.fields(T).len - @intFromBool(@hasField(T, "key"));
        try std.testing.expectEqual(expected, fields.count(table));
        for (0..fields.count(table)) |index| {
            const field = fields.descriptor(table, index).?;
            try std.testing.expect(!std.mem.eql(u8, field.name, "key"));
            try std.testing.expect(!std.mem.eql(u8, field.name, "id"));
            if (field.kind == .enumeration) try std.testing.expect(field.choices.len > 0);
            if (field.kind == .reference) try std.testing.expect(field.reference != null);
        }
    }
    try std.testing.expectEqualStrings("gain_db", fields.descriptor(.layers, 0).?.name);
    try std.testing.expectEqual(fields.Kind.boolean, fields.descriptor(.layers, 1).?.kind);
    try std.testing.expectEqual(fields.Unit.db, fields.descriptor(.layers, 0).?.unit);
    try std.testing.expectEqual(@as(usize, 0), fields.count(.sounds));
}

test "pointer paging typed field commit covers every supported author table through shared parser" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const cases = [_]struct { table: schema.Table, name: []const u8, literal: []const u8, displayed: ?[]const u8 = null }{
        .{ .table = .states, .name = "minimum_hold_bars", .literal = "7" },
        .{ .table = .parameters, .name = "initial", .literal = "0.5" },
        .{ .table = .contexts, .name = "kind", .literal = "\"scalar\"" },
        .{ .table = .themes, .name = "initial_segment", .literal = "'loop'", .displayed = "\"loop\"" },
        .{ .table = .segments, .name = "pickup_ticks", .literal = "24" },
        .{ .table = .selectors, .name = "kind", .literal = "\"sequence\"" },
        .{ .table = .candidates, .name = "weight", .literal = "2" },
        .{ .table = .layers, .name = "source_start", .literal = "12" },
        .{ .table = .transitions, .name = "priority", .literal = "7" },
        .{ .table = .transition_paths, .name = "handoff", .literal = "\"tail_overlap\"" },
        .{ .table = .tempos, .name = "ppq", .literal = "480" },
        .{ .table = .tempo_spans, .name = "curve", .literal = "\"linear_seconds\"" },
        .{ .table = .tempo_meters, .name = "denominator", .literal = "8" },
        .{ .table = .anchors, .name = "frame", .literal = "10" },
        .{ .table = .beat_groups, .name = "value", .literal = "3" },
        .{ .table = .cues, .name = "kind", .literal = "\"both\"" },
        .{ .table = .fills, .name = "steps", .literal = "{first=0, count=1}" },
        .{ .table = .fill_steps, .name = "overlap_frames", .literal = "128" },
        .{ .table = .buses, .name = "gain_db", .literal = "-2" },
        .{ .table = .bus_sends, .name = "gain_db", .literal = "-3" },
        .{ .table = .sidechains, .name = "ratio", .literal = "6" },
        .{ .table = .stingers, .name = "protected", .literal = "false" },
        .{ .table = .curves, .name = "points", .literal = "{first=0, count=1}" },
        .{ .table = .curve_points, .name = "value", .literal = "0.75" },
    };
    for (cases) |case| {
        const doc = try h.doc();
        const before = doc.revision;
        try h.field(case.table, case.name);
        try h.text(case.literal);
        try std.testing.expectEqual(before, doc.revision);
        try h.apply();
        // A syntactically identical source literal is permitted to be a no-op.
        try std.testing.expect(doc.revision == before or doc.revision == before + 1);
        try std.testing.expectEqualStrings(doc.source(), h.controller.?.buffer.bytes());
        const row = try h.find(case.table, case.name);
        var storage: [4095]u8 = undefined;
        try std.testing.expectEqualStrings(case.displayed orelse case.literal, try fields.Model.displayValue(&h.inspector, fields.visible(&h.inspector, row).?, &storage));
        try std.testing.expect(!h.controller.?.field_editor.active);
    }
}

test "typed edits reject invalid enum reference boolean range and overflow with candidate diagnostics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const cases = [_]struct { table: schema.Table, name: []const u8, literal: []const u8, err: anyerror }{
        .{ .table = .states, .name = "required", .literal = "1", .err = error.InvalidFieldType },
        .{ .table = .tempos, .name = "ppq", .literal = "65536", .err = error.FieldOutOfRange },
        .{ .table = .stingers, .name = "sync", .literal = "\"guessed\"", .err = error.InvalidFieldType },
        .{ .table = .fills, .name = "source_exit", .literal = "\"unknown-cue\"", .err = error.InvalidReference },
        .{ .table = .curves, .name = "points", .literal = "{first=0}", .err = error.MissingField },
        .{ .table = .sidechains, .name = "ratio", .literal = "1e999", .err = error.FieldOutOfRange },
    };
    const doc = try h.doc();
    const revision = doc.revision;
    for (cases) |case| {
        try h.field(case.table, case.name);
        try h.text(case.literal);
        try std.testing.expectError(case.err, h.apply());
        try std.testing.expectEqual(revision, doc.revision);
        try std.testing.expect(!doc.canUndo());
        try std.testing.expect(h.controller.?.field_editor.active);
        try std.testing.expect(h.controller.?.field_editor.diagnostic.context.line != null);
        try std.testing.expectEqualStrings(case.literal, h.controller.?.field_editor.editor.buffer.bytes());
    }
}

test "field pages derived values and short pages never register hidden editable controls" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const derived_row = try h.find(.segments, "decoded_bytes");
    try std.testing.expect(fields.visible(&h.inspector, derived_row).?.derived);
    const rect = h.controller.?.layout.fieldRows()[derived_row];
    try std.testing.expect(h.controller.?.registry.hit(.{ .x = rect.x + 2, .y = rect.y + 2 }) == null);
    try std.testing.expectError(error.DerivedField, h.controller.?.field_editor.begin(&h.inspector, try h.doc(), derived_row));
    try h.select(.curve_points);
    try std.testing.expectEqual(@as(usize, 1), fields.pageCount(&h.inspector));
    const empty_rect = h.controller.?.layout.fieldRows()[2];
    try std.testing.expect(h.controller.?.registry.hit(.{ .x = empty_rect.x + 2, .y = empty_rect.y + 2 }) == null);
    const pager = h.controller.?.layout.fieldPaging()[1];
    try std.testing.expect(h.controller.?.registry.hit(.{ .x = pager.x + 2, .y = pager.y + 2 }) == null);
    try std.testing.expectError(error.NoFieldPage, h.controller.?.action(.field_next));
}

test "page and record changes retire drafts and epochs including identical ids across tables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const doc = try h.doc();
    const revision = doc.revision;
    try h.field(.states, "minimum_hold_bars");
    try h.text("99");
    const epoch = h.controller.?.dispatcher.epoch;
    try h.click(h.controller.?.layout.fieldPaging()[1]);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expect(!h.controller.?.dispatcher.text_active);
    try std.testing.expectError(error.StaleRevision, h.controller.?.action(.field_apply));
    try h.field(.sidechains, "source_bus");
    try h.text("\"master\"");
    // External selection without a pointer click must still fail the same
    // table + author ID guard. Both records intentionally have id="shared".
    const authors = h.inspector.parsed.?.sourceAST().authors;
    for (authors, 0..) |record, index| if (record.table == .curves) {
        h.inspector.selected = index;
        break;
    };
    h.inspector.field_page = 0;
    try std.testing.expectError(error.StaleRevision, h.controller.?.field_editor.apply(&h.inspector, doc, app.controller.text_capacity));
    try h.controller.?.syncInspectorControls();
    try std.testing.expect(!h.controller.?.field_editor.active);
    h.sequence += 1;
    const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = epoch, .payload = .{ .commit = try ui.input.Text.init("111") } };
    try h.controller.?.handle(&stale);
    try std.testing.expectEqual(revision, doc.revision);
}

test "new typed fields preserve IME isolation cancel and keyboard activation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    try h.field(.tempo_meters, "numerator");
    try h.text("6");
    try h.send(.{ .composition = try ui.input.Text.init("中文") });
    try std.testing.expectError(error.CompositionActive, h.controller.?.action(.field_next));
    try std.testing.expectError(error.CompositionActive, h.controller.?.action(.field_apply));
    try h.send(.{ .key = .{ .code = 41, .scan = 41, .modifiers = .{}, .down = true, .repeat = false } });
    try std.testing.expectEqualStrings("6", h.controller.?.field_editor.editor.buffer.bytes());
    try h.send(.{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try std.testing.expectEqual(@as(u8, 6), h.inspector.parsed.?.sourceAST().tables.tempo_meters[0].numerator);
    try h.field(.tempos, "ppq");
    try h.text("48");
    try h.send(.{ .key = .{ .code = 41, .scan = 41, .modifiers = .{}, .down = true, .repeat = false } });
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expectEqual(@as(u16, 960), h.inspector.parsed.?.sourceAST().tables.tempos[0].ppq);
}

test "state and bus UI edits roundtrip real compiler bank undo redo and saved source reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    const doc = try h.doc();
    try h.field(.states, "minimum_hold_bars");
    try h.text("3");
    try h.apply();
    try h.field(.buses, "gain_db");
    try h.text("-4");
    try h.apply();
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    const report = try h.inspector.product.?.report(doc);
    try std.testing.expectEqual(@as(u16, 3), report.tables.states[0].minimum_hold_bars);
    try std.testing.expectEqual(@as(f32, -4), report.tables.buses[0].gain_db);
    try h.click(h.controller.?.layout.toolbar[2]);
    try std.testing.expectEqual(@as(f32, 0), h.inspector.parsed.?.sourceAST().tables.buses[0].gain_db);
    try std.testing.expect(!h.inspector.product.?.current(doc));
    try h.click(h.controller.?.layout.toolbar[3]);
    try std.testing.expectEqual(@as(f32, -4), h.inspector.parsed.?.sourceAST().tables.buses[0].gain_db);
    try h.click(h.controller.?.layout.toolbar[1]);
    try h.controller.?.runRequested(io, .{});
    try std.testing.expect(!doc.dirty());
    var reopened = work.Workspace.init(a);
    defer reopened.deinit();
    const id = try reopened.open(io, tmp.dir, .{});
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    var parsed = try (try reopened.get(id)).snapshot(a, &diagnostic);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u16, 3), parsed.sourceAST().tables.states[0].minimum_hold_bars);
    try std.testing.expectEqual(@as(f32, -4), parsed.sourceAST().tables.buses[0].gain_db);
}

test "optional reference starts empty and authored reference literals retain source spelling" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    try h.field(.stingers, "duck_preset");
    try std.testing.expectEqualStrings("", h.controller.?.field_editor.editor.buffer.bytes());
    try h.text("'shared'");
    try h.apply();
    try std.testing.expectEqual(@as(u32, 0), h.inspector.parsed.?.sourceAST().tables.stingers[0].duck_preset);
    try h.field(.stingers, "duck_preset");
    try std.testing.expectEqualStrings("'shared'", h.controller.?.field_editor.editor.buffer.bytes());
    try h.click(h.controller.?.layout.fieldButtons()[1]);
    const count = fields.pageCount(&h.inspector);
    h.inspector.field_page = std.math.maxInt(usize);
    try std.testing.expect(fields.visible(&h.inspector, 0) == null);
    try h.controller.?.syncInspectorControls();
    try std.testing.expectEqual(count - 1, h.inspector.field_page);
}

test "typed enum and reference quad drawing uses paged shared hit geometry and retires omitted frames" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    try h.field(.stingers, "sync");
    try h.text("\"next_bar\"");
    _ = try frame.buildRecovering(h.controller.?, "modeled enum input");
    try std.testing.expect(frame.field_budget_complete);
    try std.testing.expect(frame.caret_visible);
    try std.testing.expect(frame.field_hit_count > 2);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), h.controller.?.registry.hit(frame.field_hits[0].point));
    const next = h.controller.?.layout.fieldPaging()[1];
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_next)), h.controller.?.registry.hit(.{ .x = next.x + 2, .y = next.y + 2 }));
    try h.field(.fills, "source_exit");
    try h.text("\"entry\"");
    _ = try frame.buildRecovering(h.controller.?, "modeled reference input");
    try std.testing.expect(frame.field_budget_complete);
    try std.testing.expect(frame.caret_visible);
    const revision = (try h.doc()).revision;
    frame.quads = quads[0..1024];
    _ = try frame.buildRecovering(h.controller.?, "omitted typed field geometry");
    try std.testing.expect(!frame.field_budget_complete);
    try std.testing.expect(!h.controller.?.field_editor.active);
    try std.testing.expect(h.controller.?.textWidget() == null);
    try std.testing.expectError(error.FieldEditorHidden, h.controller.?.action(.field_next));
    try std.testing.expectEqual(revision, (try h.doc()).revision);
}

test "explicit pointer Clear removes only optional assignment and repeated omitted Clear preserves history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    const initial_revision = doc.revision;
    try h.field(.stingers, "duck_preset");
    try std.testing.expect(c.field_editor.canClear());
    try std.testing.expectEqualStrings("", c.field_editor.editor.buffer.bytes());
    const clear = c.layout.fieldButtons()[2];
    const point: ui.geometry.Point = .{ .x = clear.x + 2, .y = clear.y + 2 };
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.registry.hit(point));
    try h.click(clear);
    try std.testing.expectEqual(initial_revision, doc.revision);
    try std.testing.expect(!doc.canUndo() and !doc.canRedo() and !doc.dirty());
    try std.testing.expectEqualStrings(original, doc.source());

    try h.field(.stingers, "duck_preset");
    try h.text("'shared'");
    try h.apply();
    try std.testing.expectEqual(@as(u32, 0), h.inspector.parsed.?.sourceAST().tables.stingers[0].duck_preset);
    const authored = try a.dupe(u8, doc.source());
    defer a.free(authored);
    var storage: [128]app.source_edit.Field = undefined;
    const present = try app.source_edit.fields(&h.inspector.parsed.?, .{ .table = .stingers, .id = "sting" }, &storage);
    const assignment = for (present) |field| {
        if (std.mem.eql(u8, field.name, "duck_preset")) break field.line;
    } else return error.MissingAssignment;
    const cleared = try std.mem.concat(a, u8, &.{ authored[0..assignment.start], authored[assignment.end..] });
    defer a.free(cleared);
    const revision = doc.revision;
    const history = doc.undo_history.len;
    try h.field(.stingers, "duck_preset");
    try h.key(42); // Backspace deletes the selected literal, never its assignment.
    try std.testing.expectEqualStrings("", c.field_editor.editor.buffer.bytes());
    try std.testing.expectError(error.InvalidFieldEdit, h.apply());
    try std.testing.expect(c.field_editor.active and c.field_editor.canClear());
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(authored, doc.source());
    try h.click(clear);
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqual(history + 1, doc.undo_history.len);
    try std.testing.expectEqual(schema.none, h.inspector.parsed.?.sourceAST().tables.stingers[0].duck_preset);
    try std.testing.expectEqualStrings(cleared, doc.source());
    try std.testing.expectEqualStrings(doc.source(), c.buffer.bytes());
    try std.testing.expect(!c.field_editor.active and !c.field_editor.canClear());
    try std.testing.expect(c.registry.hit(point) == null);
    const cleared_revision = doc.revision;
    const cleared_history = doc.undo_history.len;
    try h.click(clear); // A second pointer activation targets no registered control.
    try h.field(.stingers, "duck_preset");
    try std.testing.expectEqualStrings("", c.field_editor.editor.buffer.bytes());
    try h.click(clear); // Explicit omitted Clear is also a Document no-op.
    try std.testing.expectEqual(cleared_revision, doc.revision);
    try std.testing.expectEqual(cleared_history, doc.undo_history.len);
    try std.testing.expectEqualStrings(cleared, doc.source());
    // Clearing an omitted field must not discard an existing redo transaction.
    try h.click(c.layout.toolbar[2]);
    try h.click(c.layout.toolbar[2]);
    try std.testing.expect(!doc.canUndo() and doc.canRedo());
    const undone_revision = doc.revision;
    const redo = doc.redo_history.len;
    try h.field(.stingers, "duck_preset");
    try h.click(clear);
    try std.testing.expectEqual(undone_revision, doc.revision);
    try std.testing.expectEqual(redo, doc.redo_history.len);
    try std.testing.expect(!doc.canUndo());
}

test "keyboard Clear is explicit and required references and nonreferences have no Clear control" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.stingers, "duck_preset");
    try h.text("'shared'");
    try h.apply();
    try h.field(.stingers, "duck_preset");
    for (0..c.registry.len) |_| {
        if (c.dispatcher.focused == @intFromEnum(app.layout.Widget.field_clear)) break;
        try h.key(43); // Reach Clear by actual Tab events, not direct focus mutation.
    }
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.dispatcher.focused);
    const revision = doc.revision;
    try h.send(.{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(c.field_editor.active);
    try h.key(40);
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqual(schema.none, h.inspector.parsed.?.sourceAST().tables.stingers[0].duck_preset);
    try std.testing.expect(!c.field_editor.active);
    const after_clear = doc.revision;
    try std.testing.expectError(error.StaleRevision, c.action(.field_clear));
    try std.testing.expectEqual(after_clear, doc.revision);

    const cases = [_]struct { table: schema.Table, name: []const u8 }{
        .{ .table = .themes, .name = "initial_segment" },
        .{ .table = .layers, .name = "gain_db" },
        .{ .table = .layers, .name = "required" },
    };
    for (cases) |case| {
        try h.field(case.table, case.name);
        try std.testing.expect(!c.field_editor.canClear());
        const clear = c.layout.fieldButtons()[2];
        try std.testing.expect(c.registry.hit(.{ .x = clear.x + 2, .y = clear.y + 2 }) == null);
        for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.field_clear));
        try std.testing.expectError(error.NotOptionalReference, c.action(.field_clear));
        try std.testing.expect(c.field_editor.active);
        try std.testing.expectEqual(after_clear, doc.revision);
        try h.click(clear);
        try std.testing.expect(c.field_editor.active);
        try h.click(c.layout.fieldValue());
        try h.key(42);
        try std.testing.expectEqualStrings("", c.field_editor.editor.buffer.bytes());
        try std.testing.expectError(error.InvalidFieldEdit, h.key(40));
        try std.testing.expectEqual(after_clear, doc.revision);
        try std.testing.expect(c.field_editor.active);
        try h.click(c.layout.fieldButtons()[1]);
    }
    try std.testing.expectError(error.StaleRevision, c.action(.field_clear));
}

test "Clear rejects composition stale revisions page changes and replaced selection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.stingers, "duck_preset");
    try h.text("'shared'");
    try h.apply();
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    const revision = doc.revision;
    try h.field(.stingers, "duck_preset");
    try h.text("'shared'");
    const epoch = c.dispatcher.epoch;
    try h.send(.{ .composition = try ui.input.Text.init("中文") });
    try std.testing.expectError(error.CompositionActive, c.action(.field_clear));
    try h.key(43);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), c.dispatcher.focused);
    try h.key(41); // Escape retires composition while retaining the authored draft.
    try std.testing.expect(c.field_editor.active);
    try std.testing.expectEqualStrings("'shared'", c.field_editor.editor.buffer.bytes());
    try h.click(c.layout.fieldPaging()[1]);
    try std.testing.expect(!c.field_editor.active);
    try std.testing.expectError(error.StaleRevision, c.action(.field_clear));
    try h.field(.buses, "parent");
    for (h.inspector.parsed.?.sourceAST().authors, 0..) |record, index| if (record.table == .states) {
        h.inspector.selected = index;
        break;
    };
    try std.testing.expectError(error.StaleRevision, c.field_editor.clear(&h.inspector, doc, app.controller.text_capacity));
    try c.syncInspectorControls();
    try std.testing.expect(!c.field_editor.active);
    try h.field(.stingers, "duck_preset");
    try h.click(c.layout.inspector_buttons[2]);
    try std.testing.expect(h.inspector.page == .quality);
    try std.testing.expectError(error.StaleRevision, c.action(.field_clear));
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expectEqualStrings(original, doc.source());

    try h.field(.stingers, "duck_preset");
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# external revision\n" });
    defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    h.inspector.refresh(doc);
    try std.testing.expectError(error.StaleRevision, c.field_editor.clear(&h.inspector, doc, app.controller.text_capacity));
    try std.testing.expectError(error.StaleRevision, c.action(.field_clear));
    try c.syncInspectorControls();
    try std.testing.expect(!c.field_editor.active);
    h.sequence += 1;
    const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = epoch, .payload = .{ .commit = try ui.input.Text.init("'unknown'") } };
    try c.handle(&stale);
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqualStrings(changed, doc.source());
    try std.testing.expectEqual(@as(u32, 0), h.inspector.parsed.?.sourceAST().tables.stingers[0].duck_preset);
}

test "optional parent Clear roundtrips real compiled bank undo redo Validate save and disk reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A real second mono bus references the earlier master, satisfying the
    // existing compiler's topological order and layout requirements.
    const h = try Harness.createWithExtra(tmp.dir,
        \\[[buses]]
        \\id="child"
        \\parent='master' # this assignment is explicitly removable
        \\gain_db=-2
        \\layout="mono"
        \\channel_mask=4
        \\
    );
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(@as(u32, 0), (try h.inspector.product.?.report(doc)).tables.buses[1].parent);
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    const revision = doc.revision;
    for (0..h.inspector.parsed.?.sourceAST().authors.len) |_| {
        const selected = h.inspector.parsed.?.sourceAST().authors[h.inspector.selected];
        if (selected.table == .buses and std.mem.eql(u8, selected.id, "child")) break;
        try h.click(c.layout.inspector_buttons[1]);
    }
    try h.field(.buses, "parent");
    try std.testing.expectEqualStrings("child", c.field_editor.id());
    try std.testing.expectEqualStrings("'master'", c.field_editor.editor.buffer.bytes());
    try h.click(c.layout.fieldButtons()[2]);
    try std.testing.expectEqual(revision + 1, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expectEqual(schema.none, h.inspector.parsed.?.sourceAST().tables.buses[1].parent);
    try std.testing.expect(!h.inspector.product.?.current(doc));
    const cleared = try a.dupe(u8, doc.source());
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "parent=") == null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "explicitly removable") == null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "gain_db=-2") != null);
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(schema.none, (try h.inspector.product.?.report(doc)).tables.buses[1].parent);
    try h.click(c.layout.toolbar[2]);
    try std.testing.expectEqualStrings(original, doc.source());
    try std.testing.expect(!doc.canUndo() and doc.canRedo());
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(@as(u32, 0), (try h.inspector.product.?.report(doc)).tables.buses[1].parent);
    try h.click(c.layout.toolbar[3]);
    try std.testing.expectEqualStrings(cleared, doc.source());
    try std.testing.expect(doc.canUndo() and !doc.canRedo());
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(schema.none, (try h.inspector.product.?.report(doc)).tables.buses[1].parent);
    try h.click(c.layout.toolbar[1]);
    try c.runRequested(io, .{});
    try std.testing.expect(!doc.dirty());
    const disk = try tmp.dir.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
    defer a.free(disk);
    try std.testing.expectEqualStrings(cleared, disk);
    var reopened = work.Workspace.init(a);
    defer reopened.deinit();
    const id = try reopened.open(io, tmp.dir, .{});
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    var parsed = try (try reopened.get(id)).snapshot(a, &diagnostic);
    defer parsed.deinit();
    try std.testing.expectEqual(schema.none, parsed.sourceAST().tables.buses[1].parent);
    try std.testing.expectEqual(@as(f32, -2), parsed.sourceAST().tables.buses[1].gain_db);
    try std.testing.expectEqual(@as(usize, 2), parsed.sourceAST().tables.buses.len);
}

test "Clear drawing and hit geometry agree and incomplete field budgets retire its activation" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    const c = h.controller.?;
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    const cases = [_]struct { table: schema.Table, name: []const u8, clear: bool }{
        .{ .table = .stingers, .name = "duck_preset", .clear = true },
        .{ .table = .themes, .name = "initial_segment", .clear = false },
        .{ .table = .layers, .name = "gain_db", .clear = false },
    };
    for (cases) |case| {
        try h.field(case.table, case.name);
        _ = try frame.buildRecovering(c, "modeled Clear visibility");
        try std.testing.expect(frame.field_budget_complete);
        const clear = c.layout.fieldButtons()[2];
        const point: ui.geometry.Point = .{ .x = clear.x + 2, .y = clear.y + 2 };
        var painted = false;
        for (quads[0..frame.count]) |quad| {
            if (quad.viewport[3] == 1 and std.meta.eql(quad.rect, [4]f32{ clear.x, clear.y, clear.w, clear.h })) painted = true;
        }
        try std.testing.expectEqual(case.clear, painted);
        try std.testing.expectEqual(if (case.clear) @as(?u64, @intFromEnum(app.layout.Widget.field_clear)) else null, c.registry.hit(point));
    }
    try h.field(.stingers, "duck_preset");
    try h.text("'shared'");
    _ = try frame.buildRecovering(c, "measure Clear field block");
    try std.testing.expect(frame.field_budget_complete);
    const clear = c.layout.fieldButtons()[2];
    const point: ui.geometry.Point = .{ .x = clear.x + 2, .y = clear.y + 2 };
    const doc = try h.doc();
    const revision = doc.revision;
    const epoch = c.dispatcher.epoch;
    try h.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
    const partial_capacity = 1024 + frame.field_block_start + 8;
    try std.testing.expect(frame.field_block_end > frame.field_block_start + 8);
    try std.testing.expect(partial_capacity < quads.len);
    frame.quads = quads[0..partial_capacity];
    _ = try frame.buildRecovering(c, "omit part of Clear field block");
    try std.testing.expect(!frame.field_budget_complete);
    try std.testing.expect(c.field_render_suspended);
    try std.testing.expect(!c.field_editor.active and !c.field_editor.canClear());
    try std.testing.expect(!c.dispatcher.text_active);
    try std.testing.expect(c.textWidget() == null);
    try std.testing.expect(c.registry.hit(point) == null);
    try std.testing.expectEqual(@as(usize, 0), frame.field_hit_count);
    try h.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
    try std.testing.expectError(error.FieldEditorHidden, c.action(.field_clear));
    h.sequence += 1;
    const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = epoch, .payload = .{ .commit = try ui.input.Text.init("'shared'") } };
    try c.handle(&stale);
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(!doc.canUndo());
    frame.quads = quads;
    _ = try frame.buildRecovering(c, "restore complete field drawing");
    try std.testing.expect(frame.field_budget_complete and !c.field_render_suspended);
    try std.testing.expect(!c.field_editor.active);
    try std.testing.expect(c.registry.hit(point) == null);
    try h.field(.stingers, "duck_preset");
    _ = try frame.buildRecovering(c, "explicitly reopen optional editor");
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.registry.hit(point));
    try std.testing.expectEqual(revision, doc.revision);
}

test "pending Clear pointer release cannot retarget a keyboard replaced optional editor" {
    const Keyboard = struct {
        fn activate(harness: *Harness, widget: app.layout.Widget) !void {
            const controller = harness.controller.?;
            for (0..controller.registry.len) |_| {
                if (controller.dispatcher.focused == @intFromEnum(widget)) break;
                try harness.key(43);
            }
            try std.testing.expectEqual(@as(?u64, @intFromEnum(widget)), controller.dispatcher.focused);
            try harness.key(40);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir,
        \\[[buses]]
        \\id="child-a"
        \\parent='master'
        \\layout="mono"
        \\channel_mask=4
        \\[[buses]]
        \\id="child-b"
        \\parent="master"
        \\layout="mono"
        \\channel_mask=4
        \\
    );
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    for (0..h.inspector.parsed.?.sourceAST().authors.len) |_| {
        const selected = h.inspector.parsed.?.sourceAST().authors[h.inspector.selected];
        if (selected.table == .buses and std.mem.eql(u8, selected.id, "child-a")) break;
        try h.click(c.layout.inspector_buttons[1]);
    }
    // Retain a real redo entry so a retargeted transaction would also expose
    // destructive history invalidation, not merely a changed parent value.
    try h.field(.buses, "gain_db");
    try std.testing.expectEqualStrings("child-a", c.field_editor.id());
    try h.text("-3");
    try h.apply();
    try h.click(c.layout.toolbar[2]);
    try std.testing.expect(!doc.canUndo() and doc.canRedo());
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    const redo_source = try a.dupe(u8, doc.redo_history.items[0]);
    defer a.free(redo_source);
    const revision = doc.revision;
    const redo_bytes = doc.redo_history.bytes;
    try h.field(.buses, "parent");
    const clear = c.layout.fieldButtons()[2];
    const point: ui.geometry.Point = .{ .x = clear.x + 2, .y = clear.y + 2 };

    for (0..2) |replacement| {
        try std.testing.expect(c.field_editor.canClear());
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.registry.hit(point));
        try h.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.pressed);
        if (replacement == 0) {
            // Keyboard-only record navigation retires A, then opens B.parent
            // under the same Clear rectangle before the old pointer releases.
            try Keyboard.activate(h, .inspect_next);
            try std.testing.expectEqualStrings("child-b", h.inspector.parsed.?.sourceAST().authors[h.inspector.selected].id);
            try Keyboard.activate(h, .field_gain);
        } else {
            // This page has one optional reference. Replacing it with gain_db
            // and reopening parent exercises new-row begin without navigation
            // or cancelField, while the original pointer press remains held.
            const page = h.inspector.field_page;
            try Keyboard.activate(h, .field_required);
            try std.testing.expectEqualStrings("gain_db", c.field_editor.field.?.name);
            try std.testing.expectEqual(page, h.inspector.field_page);
            try Keyboard.activate(h, .field_gain);
            try std.testing.expectEqual(page, h.inspector.field_page);
        }
        try std.testing.expectEqualStrings("child-b", c.field_editor.id());
        try std.testing.expectEqualStrings("parent", c.field_editor.field.?.name);
        try std.testing.expect(c.field_editor.canClear());
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_clear)), c.registry.hit(point));
        try h.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
        try std.testing.expect(c.field_editor.active and c.field_editor.canClear());
        try std.testing.expectEqual(revision, doc.revision);
        try std.testing.expectEqualStrings(original, doc.source());
        try std.testing.expectEqualStrings(original, c.buffer.bytes());
        try std.testing.expectEqual(@as(u32, 0), h.inspector.parsed.?.sourceAST().tables.buses[1].parent);
        try std.testing.expectEqual(@as(u32, 0), h.inspector.parsed.?.sourceAST().tables.buses[2].parent);
        try std.testing.expect(!doc.dirty() and !doc.canUndo() and doc.canRedo());
        try std.testing.expectEqual(@as(usize, 0), doc.undo_history.len);
        try std.testing.expectEqual(@as(usize, 0), doc.undo_history.bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.redo_history.len);
        try std.testing.expectEqual(redo_bytes, doc.redo_history.bytes);
        try std.testing.expectEqualStrings(redo_source, doc.redo_history.items[0]);
    }
}

// State controls use the same event harness as typed fields. These helpers only
// navigate real registered controls or inspect the actual Document/SourceAST.
const StateControls = struct {
    const spare =
        \\[[states]]
        \\id="spare-a"
        \\theme='theme'
        \\selector="fixed"
        \\minimum_hold_bars=5 # preserved authored spelling
        \\[[states]]
        \\id="spare-b"
        \\theme="theme"
        \\selector="fixed"
        \\
    ;
    fn select(h: *Harness, id: []const u8) !void {
        try h.select(.states);
        for (0..h.inspector.parsed.?.sourceAST().authors.len) |_| {
            const selected_record = h.inspector.parsed.?.sourceAST().authors[h.inspector.selected];
            if (selected_record.table == .states and std.mem.eql(u8, selected_record.id, id)) return;
            try h.click(h.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoState;
    }
    fn selected(h: *Harness, id: []const u8) !void {
        const record = h.inspector.parsed.?.sourceAST().authors[h.inspector.selected];
        try std.testing.expectEqual(schema.Table.states, record.table);
        try std.testing.expectEqualStrings(id, record.id);
    }
    fn focus(h: *Harness, widget: app.layout.Widget) !void {
        const c = h.controller.?;
        for (0..c.registry.len) |_| {
            if (c.dispatcher.focused == @intFromEnum(widget)) break;
            try h.key(43);
        }
        try std.testing.expectEqual(@as(?u64, @intFromEnum(widget)), c.dispatcher.focused);
    }
    fn activate(h: *Harness, widget: app.layout.Widget) !void {
        try focus(h, widget);
        try h.key(40);
    }
    fn point(rect: ui.geometry.Rect) ui.geometry.Point {
        return .{ .x = rect.x + 2, .y = rect.y + 2 };
    }
    fn repeatEnter(h: *Harness) !void {
        try h.send(.{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
        try h.send(.{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = false, .repeat = false } });
    }
    fn saveReopen(h: *Harness, root: std.Io.Dir, expected: []const u8, count: usize, present: []const u8, absent: []const u8) !void {
        try h.click(h.controller.?.layout.toolbar[1]);
        try h.controller.?.runRequested(io, .{});
        try std.testing.expect(!(try h.doc()).dirty());
        const disk = try root.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
        defer a.free(disk);
        try std.testing.expectEqualStrings(expected, disk);
        var reopened = work.Workspace.init(a);
        defer reopened.deinit();
        const id = try reopened.open(io, root, .{});
        const doc = try reopened.get(id);
        try std.testing.expectEqualStrings(expected, doc.source());
        var diagnostic: work.document.project.ProjectDiagnostic = .{};
        var parsed = try doc.snapshot(a, &diagnostic);
        defer parsed.deinit();
        try std.testing.expectEqual(count, parsed.sourceAST().tables.states.len);
        try std.testing.expect(parsed.sourceAST().lookup(.states, present) != null);
        try std.testing.expect(parsed.sourceAST().lookup(.states, absent) == null);
    }
};

const StateHistory = struct {
    source: []u8,
    redo_source: ?[]u8,
    revision: u64,
    undo_len: usize,
    undo_bytes: usize,
    redo_len: usize,
    redo_bytes: usize,
    dirty: bool,
    fn capture(doc: *const work.Document) !StateHistory {
        const source = try a.dupe(u8, doc.source());
        errdefer a.free(source);
        return .{
            .source = source,
            .redo_source = if (doc.redo_history.len != 0) try a.dupe(u8, doc.redo_history.items[doc.redo_history.len - 1]) else null,
            .revision = doc.revision,
            .undo_len = doc.undo_history.len,
            .undo_bytes = doc.undo_history.bytes,
            .redo_len = doc.redo_history.len,
            .redo_bytes = doc.redo_history.bytes,
            .dirty = doc.dirty(),
        };
    }
    fn deinit(self: StateHistory) void {
        a.free(self.source);
        if (self.redo_source) |source| a.free(source);
    }
    fn unchanged(self: StateHistory, doc: *const work.Document) !void {
        try std.testing.expectEqualStrings(self.source, doc.source());
        try std.testing.expectEqual(self.revision, doc.revision);
        try std.testing.expectEqual(self.undo_len, doc.undo_history.len);
        try std.testing.expectEqual(self.undo_bytes, doc.undo_history.bytes);
        try std.testing.expectEqual(self.redo_len, doc.redo_history.len);
        try std.testing.expectEqual(self.redo_bytes, doc.redo_history.bytes);
        try std.testing.expectEqual(self.dirty, doc.dirty());
        if (self.redo_source) |source| try std.testing.expectEqualStrings(source, doc.redo_history.items[doc.redo_history.len - 1]);
    }
};

test "state Add pointer draft copies authored state and roundtrips compiled report history Save and Workspace reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.select(h, "spare-a");
    const buttons = c.layout.stateButtons();
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.state_new)), c.registry.hit(StateControls.point(buttons[0])));
    try h.click(buttons[0]);
    try std.testing.expect(c.field_editor.active and c.field_editor.mode == .new_state);
    try std.testing.expectEqualStrings("spare-a", c.field_editor.id());
    try std.testing.expectEqualStrings("", c.field_editor.editor.buffer.bytes());
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), c.textWidget());
    try std.testing.expect(!c.field_editor.canClear());
    var label: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Theme: theme", try c.field_editor.stateLabel(&h.inspector, 1, &label));
    try std.testing.expectEqualStrings("Selector: fixed", try c.field_editor.stateLabel(&h.inspector, 2, &label));
    try h.text("bridge");
    try before.unchanged(doc);
    try h.apply();
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expectEqualStrings(doc.source(), c.buffer.bytes());
    try std.testing.expect(std.mem.startsWith(u8, doc.source(), before.source));
    try std.testing.expect(!c.field_editor.active);
    try StateControls.selected(h, "bridge");
    const ast = h.inspector.parsed.?.sourceAST();
    const state = ast.tables.states[ast.lookup(.states, "bridge").?];
    try std.testing.expectEqual(@as(u32, 0), state.theme);
    try std.testing.expectEqual(@as(u32, 0), state.selector);
    try std.testing.expectEqual(@as(u16, 5), state.minimum_hold_bars);
    var storage: [128]app.source_edit.Field = undefined;
    const authored = try app.source_edit.fields(&h.inspector.parsed.?, .{ .table = .states, .id = "bridge" }, &storage);
    for (authored) |field| if (std.mem.eql(u8, field.name, "theme")) try std.testing.expectEqualStrings("'theme'", field.literal);
    const created = try a.dupe(u8, doc.source());
    defer a.free(created);
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    const report = try h.inspector.product.?.report(doc);
    try std.testing.expectEqual(@as(usize, 4), report.tables.states.len);
    try std.testing.expectEqual(@as(u16, 5), report.tables.states[3].minimum_hold_bars);
    try h.click(c.layout.toolbar[2]);
    try std.testing.expectEqualStrings(before.source, doc.source());
    try std.testing.expect(!doc.canUndo() and doc.canRedo());
    try std.testing.expect(!h.inspector.product.?.current(doc));
    try h.click(c.layout.toolbar[3]);
    try std.testing.expectEqualStrings(created, doc.source());
    try std.testing.expect(doc.canUndo() and !doc.canRedo());
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(@as(usize, 4), (try h.inspector.product.?.report(doc)).tables.states.len);
    try StateControls.saveReopen(h, tmp.dir, created, 4, "bridge", "never-authored");
}

test "state Delete read-only confirmation removes one exact source span and roundtrips compiled report Undo Redo and disk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.select(h, "spare-a");
    const span = try app.source_edit.recordSpan(&h.inspector.parsed.?, .{ .table = .states, .id = "spare-a" });
    const removed = try std.mem.concat(a, u8, &.{ before.source[0..span.start], before.source[span.end..] });
    defer a.free(removed);
    try h.click(c.layout.stateButtons()[1]);
    try std.testing.expect(c.field_editor.active and c.field_editor.mode == .delete_state);
    try std.testing.expectEqualStrings("spare-a", c.field_editor.id());
    try std.testing.expect(c.textWidget() == null and !c.dispatcher.text_active);
    try std.testing.expect(c.registry.hit(StateControls.point(c.layout.fieldValue())) == null);
    try std.testing.expectError(error.InvalidFocus, c.paste("spare-b"));
    try h.send(.{ .commit = try ui.input.Text.init("spare-b") });
    try std.testing.expectEqualStrings("spare-a", c.field_editor.editor.buffer.bytes());
    try before.unchanged(doc);
    try h.click(c.layout.fieldButtons()[1]);
    try before.unchanged(doc);
    try std.testing.expect(!c.field_editor.active);
    try h.click(c.layout.stateButtons()[1]);
    try h.apply();
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expectEqualStrings(removed, doc.source());
    try std.testing.expectEqualStrings(removed, c.buffer.bytes());
    try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "spare-a") == null);
    try StateControls.selected(h, "idle");
    try c.syncInspectorControls();
    try StateControls.selected(h, "idle");
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(@as(usize, 2), (try h.inspector.product.?.report(doc)).tables.states.len);
    try h.click(c.layout.toolbar[2]);
    try std.testing.expectEqualStrings(before.source, doc.source());
    try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "spare-a") != null);
    try std.testing.expect(!h.inspector.product.?.current(doc));
    try h.validate();
    try std.testing.expectEqual(@as(usize, 3), (try h.inspector.product.?.report(doc)).tables.states.len);
    try h.click(c.layout.toolbar[3]);
    try std.testing.expectEqualStrings(removed, doc.source());
    try h.validate();
    try std.testing.expect(doc.validation == .valid);
    try std.testing.expectEqual(@as(usize, 2), (try h.inspector.product.?.report(doc)).tables.states.len);
    try StateControls.saveReopen(h, tmp.dir, removed, 2, "spare-b", "spare-a");
}

test "state Add uses selected named references and safely quotes typed ids while duplicate and empty drafts remain atomic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir,
        \\[[themes]]
        \\id="second-theme"
        \\initial_segment="loop"
        \\[[selectors]]
        \\id="second-selector"
        \\candidates={first=0,count=1}
        \\[[states]]
        \\id="template"
        \\theme='second-theme'
        \\selector='second-selector'
        \\cooldown_bars=9
        \\
    );
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.select(h, "template");
    try h.click(c.layout.stateButtons()[0]);
    try std.testing.expectError(error.InvalidStateId, h.apply());
    try before.unchanged(doc);
    try std.testing.expect(c.field_editor.active);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_apply)), c.dispatcher.focused);
    try std.testing.expect(c.textWidget() == null);
    try h.click(c.layout.fieldValue());
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), c.textWidget());
    try h.text("idle");
    try std.testing.expectError(error.IdCollision, h.apply());
    try before.unchanged(doc);
    try std.testing.expect(c.field_editor.diagnostic.context.line != null);
    try std.testing.expectEqualStrings("idle", c.field_editor.editor.buffer.bytes());
    try h.click(c.layout.fieldButtons()[1]);
    try h.click(c.layout.stateButtons()[0]);
    var label: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Theme: second-theme", try c.field_editor.stateLabel(&h.inspector, 1, &label));
    try std.testing.expectEqualStrings("Selector: second-selector", try c.field_editor.stateLabel(&h.inspector, 2, &label));
    const id = "bridge \"北\" \\ path";
    try h.text(id);
    try h.apply();
    try StateControls.selected(h, id);
    const ast = h.inspector.parsed.?.sourceAST();
    const state = ast.tables.states[ast.lookup(.states, id).?];
    try std.testing.expectEqual(@as(u32, 1), state.theme);
    try std.testing.expectEqual(@as(u32, 1), state.selector);
    try std.testing.expectEqual(@as(u16, 9), state.cooldown_bars);
    try std.testing.expectEqual(@as(usize, 3), ast.tables.states.len);
    try std.testing.expect(std.mem.startsWith(u8, doc.source(), before.source));
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
}

test "state controls use Tab Enter without repeat activation and cancel composition page and hidden layouts without edits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try StateControls.select(h, "idle");
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.activate(h, .state_new);
    try h.text("abandoned");
    try h.send(.{ .composition = try ui.input.Text.init("中文") });
    try std.testing.expectError(error.CompositionActive, c.action(.state_delete));
    try std.testing.expectError(error.CompositionActive, c.action(.field_apply));
    try h.key(43);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), c.dispatcher.focused);
    try h.key(41);
    try std.testing.expect(c.field_editor.active);
    try std.testing.expectEqualStrings("abandoned", c.field_editor.editor.buffer.bytes());
    try h.key(41);
    try std.testing.expect(!c.field_editor.active);
    try before.unchanged(doc);
    try StateControls.activate(h, .state_new);
    try h.text("page-abandoned");
    try h.click(c.layout.fieldPaging()[1]);
    try std.testing.expect(!c.field_editor.active);
    try StateControls.activate(h, .state_new);
    try h.text("hidden-abandoned");
    try h.send(.{ .resize = .{ .x = 960, .y = 390 } });
    try std.testing.expect(!c.layout.statesFit() and !c.field_editor.active);
    for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.state_new) and node.id != @intFromEnum(app.layout.Widget.state_delete));
    try std.testing.expectError(error.FieldEditorHidden, c.action(.state_new));
    try h.send(.{ .resize = .{ .x = 960, .y = 640 } });
    try h.click(c.layout.inspector_buttons[2]);
    try std.testing.expect(h.inspector.page == .quality);
    for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.state_new) and node.id != @intFromEnum(app.layout.Widget.state_delete));
    try h.select(.buses);
    try std.testing.expectError(error.SelectStateRecord, c.action(.state_new));
    try std.testing.expectError(error.SelectStateRecord, c.action(.state_delete));
    try before.unchanged(doc);
    try StateControls.select(h, "idle");
    try StateControls.focus(h, .state_new);
    try StateControls.repeatEnter(h);
    try std.testing.expect(!c.field_editor.active);
    try h.key(40);
    try h.text("keyboard-state");
    try StateControls.repeatEnter(h);
    try before.unchanged(doc);
    try h.key(40);
    try StateControls.selected(h, "keyboard-state");
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try StateControls.activate(h, .state_delete);
    try std.testing.expect(c.field_editor.active and c.field_editor.mode == .delete_state);
    try StateControls.focus(h, .field_cancel);
    try h.key(40);
    try std.testing.expect(!c.field_editor.active);
    try StateControls.activate(h, .state_delete);
    try StateControls.focus(h, .field_apply);
    try StateControls.repeatEnter(h);
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try h.key(40);
    try std.testing.expectEqual(before.revision + 2, doc.revision);
    try std.testing.expectEqual(@as(usize, 2), doc.undo_history.len);
    try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "keyboard-state") == null);
}

test "state drafts reject revision and selection rebinding and old text epochs for Add and Delete" {
    for ([_]bool{ false, true }) |deleting| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.createWithExtra(tmp.dir, StateControls.spare ++ "[[buses]]\nid='spare-a'\nlayout='mono'\nchannel_mask=4\n");
        defer h.deinit();
        const c = h.controller.?;
        const doc = try h.doc();
        const before = try StateHistory.capture(doc);
        defer before.deinit();
        try StateControls.select(h, "spare-a");
        try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
        if (!deleting) try h.text("stale-state");
        const epoch = c.dispatcher.epoch;
        for (h.inspector.parsed.?.sourceAST().authors, 0..) |record, index| if (record.table == .buses and std.mem.eql(u8, record.id, "spare-a")) {
            h.inspector.selected = index;
            break;
        };
        try std.testing.expectError(error.StaleRevision, c.field_editor.apply(&h.inspector, doc, app.controller.text_capacity));
        try c.syncInspectorControls();
        try std.testing.expect(!c.field_editor.active and !c.dispatcher.text_active);
        try before.unchanged(doc);
        try StateControls.select(h, "spare-a");
        try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
        if (!deleting) try h.text("fresh-state");
        h.sequence += 1;
        const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = epoch, .payload = .{ .commit = try ui.input.Text.init("old-commit") } };
        try c.handle(&stale);
        try std.testing.expectEqualStrings(if (deleting) "spare-a" else "fresh-state", c.field_editor.editor.buffer.bytes());
        try before.unchanged(doc);
        const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# external revision invalidates state binding\n" });
        defer a.free(changed);
        _ = try doc.replace(doc.revision, changed);
        h.inspector.refresh(doc);
        try std.testing.expectEqualStrings("spare-a", c.field_editor.id());
        try std.testing.expectError(error.StaleRevision, c.field_editor.apply(&h.inspector, doc, app.controller.text_capacity));
        try std.testing.expectError(error.StaleRevision, c.action(.field_apply));
        try c.syncInspectorControls();
        try std.testing.expect(!c.field_editor.active);
        try std.testing.expectEqual(before.revision + 1, doc.revision);
        try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
        try std.testing.expectEqualStrings(changed, doc.source());
        try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "spare-a") != null);
        try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "fresh-state") == null);
    }
}

test "held state Apply pointer cannot target a keyboard replaced confirmation or new ID and preserves redo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.states, "minimum_hold_bars");
    try h.text("7");
    try h.apply();
    try h.click(c.layout.toolbar[2]);
    try std.testing.expect(!doc.canUndo() and doc.canRedo());
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.select(h, "spare-a");
    try h.click(c.layout.stateButtons()[1]);
    const point = StateControls.point(c.layout.fieldButtons()[0]);
    for (0..3) |replacement| {
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_apply)), c.registry.hit(point));
        try h.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_apply)), c.pressed);
        if (replacement == 0) {
            // A and B are adjacent authored records. Navigation and rebind are
            // keyboard-only, so no new pointer-down can accidentally mask this.
            try StateControls.activate(h, .inspect_next);
            try StateControls.selected(h, "spare-b");
            try StateControls.activate(h, .state_delete);
        } else {
            try StateControls.activate(h, .state_new);
            try h.text(if (replacement == 1) "not-created-one" else "not-created-two");
        }
        try std.testing.expectEqualStrings("spare-b", c.field_editor.id());
        try std.testing.expect(c.field_editor.active);
        try h.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
        try std.testing.expect(c.field_editor.active);
        try before.unchanged(doc);
        try std.testing.expectEqualStrings(before.source, c.buffer.bytes());
        try std.testing.expectEqual(@as(usize, 3), h.inspector.parsed.?.sourceAST().tables.states.len);
        try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "spare-a") != null);
        try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "spare-b") != null);
    }
    try StateControls.activate(h, .field_cancel);
    try before.unchanged(doc);
}

test "state Delete rejects initial explicit incoming and omitted-default references without cascades" {
    const cases = [_]struct { suffix: []const u8, initial: []const u8 = "idle", target: []const u8, err: anyerror }{
        .{ .suffix = StateControls.spare, .target = "idle", .err = error.InitialState },
        .{ .suffix = StateControls.spare ++ "[[transitions]]\nid='incoming-from'\nfrom='spare-a'\nto='idle'\n", .target = "spare-a", .err = error.ReferencedState },
        .{ .suffix = StateControls.spare ++ "[[transitions]]\nid='incoming-to'\nfrom='idle'\nto='spare-a'\n", .target = "spare-a", .err = error.ReferencedState },
        .{ .suffix = StateControls.spare ++ "[[instructions]]\nid='incoming-load'\nop='load_state'\nreference='spare-a'\n", .target = "spare-a", .err = error.ReferencedState },
        // idle is deliberately no longer the initial state. Missing from/to
        // still resolves to index zero and must not silently retarget on delete.
        .{ .suffix = StateControls.spare ++ "[[transitions]]\nid='default-from'\nto='spare-a'\n", .initial = "spare-b", .target = "idle", .err = error.ReferencedState },
        .{ .suffix = StateControls.spare ++ "[[transitions]]\nid='default-to'\nfrom='spare-a'\n", .initial = "spare-b", .target = "idle", .err = error.ReferencedState },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.createWithExtra(tmp.dir, case.suffix);
        defer h.deinit();
        const c = h.controller.?;
        const doc = try h.doc();
        if (!std.mem.eql(u8, case.initial, "idle")) {
            const replacement = try std.fmt.allocPrint(a, "initial_state=\"{s}\"", .{case.initial});
            defer a.free(replacement);
            const changed = try std.mem.replaceOwned(u8, a, doc.source(), "initial_state=\"idle\"", replacement);
            defer a.free(changed);
            _ = try doc.replace(doc.revision, changed);
            try c.buffer.set(doc.source());
            c.revision = doc.revision;
            try c.syncInspectorControls();
        }
        const before = try StateHistory.capture(doc);
        defer before.deinit();
        try StateControls.select(h, case.target);
        try h.click(c.layout.stateButtons()[1]);
        try std.testing.expectError(case.err, h.apply());
        try std.testing.expect(c.field_editor.active and c.field_editor.mode == .delete_state);
        try std.testing.expectEqual(@as(?anyerror, case.err), c.field_editor.failure);
        try before.unchanged(doc);
        try std.testing.expectEqualStrings(before.source, c.buffer.bytes());
        try std.testing.expectEqual(@as(usize, 3), h.inspector.parsed.?.sourceAST().tables.states.len);
        try StateControls.selected(h, case.target);
        try h.click(c.layout.fieldButtons()[1]);
        try before.unchanged(doc);
    }
}

test "state Delete reparses surviving named references and ignores opcode references to other tables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare ++
        \\[[transitions]]
        \\id="surviving-transition"
        \\from="idle"
        \\to="spare-b"
        \\[[parameters]]
        \\id="first-parameter"
        \\[[parameters]]
        \\id="same-numeric-index"
        \\[[contexts]]
        \\id="first-context"
        \\[[contexts]]
        \\id="same-numeric-index"
        \\[[instructions]]
        \\id="surviving-state-load"
        \\op="load_state"
        \\reference="spare-b"
        \\[[instructions]]
        \\id="parameter-load"
        \\op="load_parameter"
        \\reference="same-numeric-index"
        \\[[instructions]]
        \\id="context-load"
        \\op="load_context"
        \\reference="same-numeric-index"
        \\[[instructions]]
        \\id="constant"
        \\op="push_bool"
        \\
    );
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try StateControls.select(h, "spare-a");
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    const span = try app.source_edit.recordSpan(&h.inspector.parsed.?, .{ .table = .states, .id = "spare-a" });
    const expected = try std.mem.concat(a, u8, &.{ before.source[0..span.start], before.source[span.end..] });
    defer a.free(expected);
    try std.testing.expectEqual(@as(u32, 2), h.inspector.parsed.?.sourceAST().tables.transitions[0].to);
    try h.click(c.layout.stateButtons()[1]);
    try h.apply();
    try std.testing.expectEqualStrings(expected, doc.source());
    const ast = h.inspector.parsed.?.sourceAST();
    try std.testing.expectEqual(@as(u32, 1), ast.lookup(.states, "spare-b").?);
    try std.testing.expectEqual(@as(u32, 1), ast.tables.transitions[0].to);
    try std.testing.expectEqual(@as(u32, 1), ast.tables.instructions[0].reference);
    try std.testing.expectEqual(@as(u32, 1), ast.tables.instructions[1].reference);
    try std.testing.expectEqual(@as(u32, 1), ast.tables.instructions[2].reference);
    try std.testing.expectEqual(@as(usize, 4), ast.tables.instructions.len);
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
}

test "state source helpers reject invalid identity capacity and history budgets before a transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const doc = try h.doc();
    // Keep a redo entry: an unsuccessful helper must preserve both history
    // directions, not merely leave the visible source unchanged.
    try h.field(.states, "minimum_hold_bars");
    try h.text("7");
    try h.apply();
    try h.click(h.controller.?.layout.toolbar[2]);
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    const template: app.source_edit.Record = .{ .table = .states, .id = "idle" };
    const removable: app.source_edit.Record = .{ .table = .states, .id = "spare-a" };
    const capacity = app.controller.text_capacity;
    try std.testing.expectError(error.StaleRevision, app.source_edit.createStateDiagnosed(a, doc, doc.revision - 1, template, "created", capacity, &diagnostic));
    try std.testing.expectError(error.StaleRevision, app.source_edit.deleteStateDiagnosed(a, doc, doc.revision - 1, removable, capacity, &diagnostic));
    try std.testing.expectError(error.NotStateRecord, app.source_edit.createStateDiagnosed(a, doc, doc.revision, .{ .table = .buses, .id = "master" }, "created", capacity, &diagnostic));
    try std.testing.expectError(error.NotStateRecord, app.source_edit.deleteStateDiagnosed(a, doc, doc.revision, .{ .table = .buses, .id = "master" }, capacity, &diagnostic));
    try std.testing.expectError(error.UnknownRecord, app.source_edit.createStateDiagnosed(a, doc, doc.revision, .{ .table = .states, .id = "missing" }, "created", capacity, &diagnostic));
    try std.testing.expectError(error.UnknownRecord, app.source_edit.deleteStateDiagnosed(a, doc, doc.revision, .{ .table = .states, .id = "missing" }, capacity, &diagnostic));
    const oversized = [_]u8{'x'} ** (schema.Limits.id_bytes + 1);
    for ([_][]const u8{ "", "line\nbreak", "line\rbreak", "nul\x00id", "tab\tid", "control\x01id", "delete\x7fid", &oversized }) |id| {
        try std.testing.expectError(error.InvalidStateId, app.source_edit.createStateDiagnosed(a, doc, doc.revision, template, id, capacity, &diagnostic));
        try before.unchanged(doc);
    }
    try std.testing.expectError(error.IdCollision, app.source_edit.createStateDiagnosed(a, doc, doc.revision, template, "idle", capacity, &diagnostic));
    try std.testing.expect(diagnostic.context.line != null);
    try before.unchanged(doc);
    try std.testing.expectError(error.DocumentTooLarge, app.source_edit.createStateDiagnosed(a, doc, doc.revision, template, "created", doc.source().len, &diagnostic));
    try std.testing.expectError(error.DocumentTooLarge, app.source_edit.deleteStateDiagnosed(a, doc, doc.revision, removable, 0, &diagnostic));
    try before.unchanged(doc);
    const old_source_limit = doc.limits.source_bytes;
    doc.limits.source_bytes = doc.source().len;
    try std.testing.expectError(error.DocumentTooLarge, app.source_edit.createStateDiagnosed(a, doc, doc.revision, template, "created", capacity, &diagnostic));
    doc.limits.source_bytes = old_source_limit;
    const old_history_limit = doc.limits.history_bytes;
    doc.limits.history_bytes = doc.source().len;
    try std.testing.expectError(error.HistoryFull, app.source_edit.createStateDiagnosed(a, doc, doc.revision, template, "created", capacity, &diagnostic));
    try std.testing.expectError(error.HistoryFull, app.source_edit.deleteStateDiagnosed(a, doc, doc.revision, removable, capacity, &diagnostic));
    doc.limits.history_bytes = old_history_limit;
    try before.unchanged(doc);
}

test "state Add materializes omitted theme and selector as named source references" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir,
        \\[[states]]
        \\id='defaulted'
        \\hysteresis_bars=3
        \\
    );
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    try StateControls.select(h, "defaulted");
    try h.click(c.layout.stateButtons()[0]);
    var label: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Theme: theme", try c.field_editor.stateLabel(&h.inspector, 1, &label));
    try std.testing.expectEqualStrings("Selector: fixed", try c.field_editor.stateLabel(&h.inspector, 2, &label));
    try h.text("materialized");
    try h.apply();
    try StateControls.selected(h, "materialized");
    try std.testing.expect(std.mem.startsWith(u8, doc.source(), original));
    var storage: [128]app.source_edit.Field = undefined;
    const authored = try app.source_edit.fields(&h.inspector.parsed.?, .{ .table = .states, .id = "materialized" }, &storage);
    var saw_theme = false;
    var saw_selector = false;
    for (authored) |field| {
        if (std.mem.eql(u8, field.name, "theme")) {
            try std.testing.expectEqualStrings("\"theme\"", field.literal);
            saw_theme = true;
        }
        if (std.mem.eql(u8, field.name, "selector")) {
            try std.testing.expectEqualStrings("\"fixed\"", field.literal);
            saw_selector = true;
        }
    }
    try std.testing.expect(saw_theme and saw_selector);
    try std.testing.expectEqual(@as(u16, 3), h.inspector.parsed.?.sourceAST().tables.states[2].hysteresis_bars);
}

fn stateAllocationExercise(allocator: std.mem.Allocator, root: std.Io.Dir, deleting: bool) !void {
    var doc = try work.Document.load(allocator, io, root, 91, .{});
    defer doc.deinit();
    const modified = try std.mem.concat(allocator, u8, &.{ doc.source(), "\n# temporary redo seed\n" });
    defer allocator.free(modified);
    _ = try doc.replace(doc.revision, modified);
    _ = try doc.undo(doc.revision);
    const before = try StateHistory.capture(&doc);
    defer before.deinit();
    var diagnostic: work.document.project.ProjectDiagnostic = .{};
    const result = if (deleting)
        app.source_edit.deleteStateDiagnosed(allocator, &doc, doc.revision, .{ .table = .states, .id = "spare-a" }, app.controller.text_capacity, &diagnostic)
    else
        app.source_edit.createStateDiagnosed(allocator, &doc, doc.revision, .{ .table = .states, .id = "idle" }, "allocation-state", app.controller.text_capacity, &diagnostic);
    const changed = result catch |err| {
        try before.unchanged(&doc);
        return err;
    };
    try std.testing.expect(changed);
    try std.testing.expectEqual(before.revision + 1, doc.revision);
    try std.testing.expectEqual(@as(usize, 1), doc.undo_history.len);
    try std.testing.expect(!doc.canRedo());
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(before.source, doc.source());
}

test "state create and delete helper allocation failures preserve source revision undo and redo at every allocation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    try std.testing.checkAllAllocationFailures(a, stateAllocationExercise, .{ tmp.dir, false });
    try std.testing.checkAllAllocationFailures(a, stateAllocationExercise, .{ tmp.dir, true });
}

test "state drawing shares New Delete hit geometry and omitted budgets retire drafts until explicit reopen" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.states, "minimum_hold_bars");
    try h.text("7");
    try h.apply();
    try h.click(c.layout.toolbar[2]);
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    for ([_]bool{ false, true }) |deleting| {
        try StateControls.select(h, "spare-a");
        try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
        if (!deleting) try h.text("rendered-draft");
        _ = try frame.buildRecovering(c, "modeled state action geometry");
        try std.testing.expect(frame.field_budget_complete);
        for (c.layout.stateButtons(), [_]app.layout.Widget{ .state_new, .state_delete }) |rect, widget| {
            var painted = false;
            for (quads[0..frame.count]) |quad| {
                if (quad.viewport[3] == 1 and std.meta.eql(quad.rect, [4]f32{ rect.x, rect.y, rect.w, rect.h })) painted = true;
            }
            try std.testing.expect(painted);
            try std.testing.expectEqual(@as(?u64, @intFromEnum(widget)), c.registry.hit(StateControls.point(rect)));
        }
        if (deleting) {
            try std.testing.expectEqual(@as(usize, 0), frame.field_hit_count);
            try std.testing.expect(!frame.caret_visible);
            try std.testing.expect(c.textWidget() == null);
        } else {
            try std.testing.expect(frame.field_hit_count > 1 and frame.caret_visible);
            try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_value)), c.registry.hit(frame.field_hits[0].point));
        }
        const point = StateControls.point(c.layout.fieldButtons()[0]);
        const epoch = c.dispatcher.epoch;
        try h.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        const partial_capacity = 1024 + frame.field_block_start + 8;
        try std.testing.expect(frame.field_block_end > frame.field_block_start + 8);
        try std.testing.expect(partial_capacity < quads.len);
        frame.quads = quads[0..partial_capacity];
        _ = try frame.buildRecovering(c, "omit state action field budget");
        try std.testing.expect(!frame.field_budget_complete and c.field_render_suspended);
        try std.testing.expect(!c.field_editor.active and !c.dispatcher.text_active);
        try std.testing.expect(c.textWidget() == null);
        try std.testing.expectEqual(@as(usize, 0), frame.field_hit_count);
        for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.state_new) and node.id != @intFromEnum(app.layout.Widget.state_delete) and node.id != @intFromEnum(app.layout.Widget.field_apply));
        try h.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
        try std.testing.expectError(error.FieldEditorHidden, c.action(.state_new));
        try std.testing.expectError(error.FieldEditorHidden, c.action(.state_delete));
        h.sequence += 1;
        const stale: ui.input.Event = .{ .window_id = 7, .sequence = h.sequence, .timestamp_ns = h.sequence, .session_epoch = epoch, .payload = .{ .commit = try ui.input.Text.init("late-state-id") } };
        try c.handle(&stale);
        try before.unchanged(doc);
        frame.quads = quads;
        _ = try frame.buildRecovering(c, "restore state action drawing");
        try std.testing.expect(frame.field_budget_complete and !c.field_render_suspended);
        try std.testing.expect(!c.field_editor.active);
        try std.testing.expect(c.registry.hit(point) == null);
        try std.testing.expectError(error.StaleRevision, c.action(.field_apply));
        try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
        _ = try frame.buildRecovering(c, "explicitly reopen state action");
        try std.testing.expect(c.field_editor.active and frame.field_budget_complete);
        try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_apply)), c.registry.hit(point));
        try h.click(c.layout.fieldButtons()[1]);
        try before.unchanged(doc);
        try std.testing.expectEqualStrings(before.source, c.buffer.bytes());
    }
}

// A real allocator boundary local to these tests. Only the inspector receives
// it; the Document and source-edit candidate allocator stay healthy. Failing a
// single allocation proves that the action does not silently retry immediately.
const StateInspectionAllocator = struct {
    backing: std.mem.Allocator = a,
    fail_next: bool = false,
    failures: usize = 0,
    calls: usize = 0,
    fn allocator(self: *StateInspectionAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *StateInspectionAllocator = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.fail_next) {
            self.fail_next = false;
            self.failures += 1;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, return_address);
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *StateInspectionAllocator = @ptrCast(@alignCast(context));
        return self.backing.rawResize(memory, alignment, new_len, return_address);
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *StateInspectionAllocator = @ptrCast(@alignCast(context));
        return self.backing.rawRemap(memory, alignment, new_len, return_address);
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *StateInspectionAllocator = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

test "state Escape cancels immediate Delete and Tab-focused drafts and subsequent Enter cannot edit history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.states, "minimum_hold_bars");
    try h.text("7");
    try h.apply();
    try h.click(c.layout.toolbar[2]);
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    try StateControls.select(h, "spare-a");
    try h.click(c.layout.stateButtons()[1]);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.field_apply)), c.dispatcher.focused);
    try h.key(41);
    try std.testing.expect(!c.field_editor.active and !c.dispatcher.text_active);
    try std.testing.expectEqual(@as(?u64, @intFromEnum(app.layout.Widget.state_delete)), c.dispatcher.focused);
    try before.unchanged(doc);
    try h.key(40);
    try std.testing.expect(c.field_editor.active and c.field_editor.mode == .delete_state);
    try before.unchanged(doc);
    try h.key(41);
    const targets = [_]app.layout.Widget{ .field_apply, .field_cancel, .state_new, .state_delete, .source, .validate };
    for ([_]bool{ false, true }) |deleting| {
        const opener: app.layout.Widget = if (deleting) .state_delete else .state_new;
        for (targets) |target| {
            try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
            if (!deleting) try h.text("escape-abandoned");
            try StateControls.focus(h, target);
            try h.key(41);
            try std.testing.expect(!c.field_editor.active and !c.dispatcher.text_active);
            try std.testing.expectEqual(@as(?u64, @intFromEnum(opener)), c.dispatcher.focused);
            try before.unchanged(doc);
            try h.key(40);
            try std.testing.expect(c.field_editor.active);
            try std.testing.expectEqual(if (deleting) fields.Mode.delete_state else fields.Mode.new_state, c.field_editor.mode);
            try std.testing.expectEqualStrings(if (deleting) "spare-a" else "", c.field_editor.editor.buffer.bytes());
            try before.unchanged(doc);
            try std.testing.expectEqualStrings(before.source, c.buffer.bytes());
            try std.testing.expect(c.requested == null);
            try h.key(41);
        }
    }
}

test "state Add and Delete commit once through inspector-only OOM then same-revision sync restores intended selection" {
    for ([_]bool{ false, true }) |deleting| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var failing: StateInspectionAllocator = .{};
        const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
        defer h.deinit();
        const c = h.controller.?;
        const doc = try h.doc();
        const before = try StateHistory.capture(doc);
        defer before.deinit();
        try StateControls.select(h, "spare-a");
        try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
        if (!deleting) try h.text("inspection-created");
        h.inspector.allocator = failing.allocator();
        failing.fail_next = true;
        // The final event is pointer-up. A trailing key-up would be a later
        // sync and could hide an incorrect immediate-retry implementation.
        try h.apply();
        try std.testing.expectEqual(@as(usize, 1), failing.failures);
        try std.testing.expectEqual(@as(usize, 1), failing.calls);
        try std.testing.expectEqual(before.revision + 1, doc.revision);
        try std.testing.expectEqual(before.undo_len + 1, doc.undo_history.len);
        try std.testing.expect(!doc.canRedo() and doc.dirty());
        try std.testing.expectEqualStrings(doc.source(), c.buffer.bytes());
        try std.testing.expectEqual(doc.revision, c.revision);
        try std.testing.expect(c.status == .changed);
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), c.inspection_pending);
        try std.testing.expect(h.inspector.parsed == null and h.inspector.selectionPending());
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), h.inspector.parse_error);
        try std.testing.expectEqual(doc.revision, h.inspector.revision);
        try std.testing.expect(!c.field_editor.active);
        var label: [512]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, try h.inspector.row(doc, 0, &label), "OutOfMemory") != null);
        var diagnostic: work.document.project.ProjectDiagnostic = .{};
        var actual = try doc.snapshot(a, &diagnostic);
        defer actual.deinit();
        try std.testing.expectEqual(@as(usize, if (deleting) 2 else 4), actual.sourceAST().tables.states.len);
        if (deleting) {
            try std.testing.expect(actual.sourceAST().lookup(.states, "spare-a") == null);
        } else {
            try std.testing.expect(actual.sourceAST().lookup(.states, "inspection-created") != null);
            try std.testing.expect(std.mem.startsWith(u8, doc.source(), before.source));
        }
        const committed = try StateHistory.capture(doc);
        defer committed.deinit();
        try c.syncInspectorControls();
        try std.testing.expect(h.inspector.parsed != null and !h.inspector.selectionPending());
        try std.testing.expect(h.inspector.parse_error == null and c.inspection_pending == null);
        try std.testing.expectEqual(@as(usize, 1), failing.failures);
        try std.testing.expect(failing.calls > 1);
        try StateControls.selected(h, if (deleting) "idle" else "inspection-created");
        try std.testing.expect(c.status == .changed);
        try committed.unchanged(doc);
        try c.syncInspectorControls();
        try StateControls.selected(h, if (deleting) "idle" else "inspection-created");
        try committed.unchanged(doc);
    }
}

test "later source revision or explicit selection supersedes a failed post-commit state selection intent" {
    for ([_]bool{ false, true }) |external_revision| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var failing: StateInspectionAllocator = .{};
        const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
        defer h.deinit();
        const c = h.controller.?;
        const doc = try h.doc();
        try StateControls.select(h, "spare-a");
        try h.click(c.layout.stateButtons()[0]);
        try h.text("obsolete-selection");
        h.inspector.allocator = failing.allocator();
        failing.fail_next = true;
        try h.apply();
        try std.testing.expect(h.inspector.parsed == null and h.inspector.selectionPending());
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), c.inspection_pending);
        if (external_revision) {
            const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# newer edit supersedes pending selection\n" });
            defer a.free(changed);
            _ = try doc.replace(doc.revision, changed);
        } else {
            try std.testing.expect(h.inspector.selectRecord(doc, .{ .table = .states, .id = "spare-b" }));
        }
        const latest = try StateHistory.capture(doc);
        defer latest.deinit();
        try c.syncInspectorControls();
        try std.testing.expect(h.inspector.parsed != null and !h.inspector.selectionPending());
        try std.testing.expect(h.inspector.parse_error == null and c.inspection_pending == null);
        try std.testing.expectEqual(doc.revision, h.inspector.revision);
        try StateControls.selected(h, if (external_revision) "spare-a" else "spare-b");
        try std.testing.expect(h.inspector.parsed.?.sourceAST().lookup(.states, "obsolete-selection") != null);
        try latest.unchanged(doc);
        try c.syncInspectorControls();
        try StateControls.selected(h, if (external_revision) "spare-a" else "spare-b");
        try latest.unchanged(doc);
    }
}

test "held New and Delete opener presses retire when resize or omitted frame hides controls before release" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createWithExtra(tmp.dir, StateControls.spare);
    defer h.deinit();
    const c = h.controller.?;
    const doc = try h.doc();
    try h.field(.states, "minimum_hold_bars");
    try h.text("7");
    try h.apply();
    try h.click(c.layout.toolbar[2]);
    try StateControls.select(h, "spare-a");
    const before = try StateHistory.capture(doc);
    defer before.deinit();
    var font = try ui.font.Font.initFile(ui.font.default_font_path);
    defer font.deinit();
    const pixels = try a.alloc(u8, ui.profile.atlas_width * ui.profile.atlas_height);
    defer a.free(pixels);
    const entries = try a.alloc(ui.atlas.Entry, ui.profile.glyph_entries);
    defer a.free(entries);
    var atlas = try ui.atlas.Atlas.init(&font, ui.profile.atlas_width, ui.profile.atlas_height, pixels, entries);
    const quads = try a.alloc(render.Quad, ui.profile.draw_quads);
    defer a.free(quads);
    const hits = try a.alloc(view.Hit, ui.profile.draw_quads);
    defer a.free(hits);
    var frame: view.Frame = .{ .atlas = &atlas, .quads = quads, .hits = hits, .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1) };
    for ([_]bool{ false, true }) |deleting| {
        const opener: app.layout.Widget = if (deleting) .state_delete else .state_new;
        for ([_]bool{ false, true }) |omit_frame| {
            _ = try frame.buildRecovering(c, "complete state opener geometry");
            try std.testing.expect(!c.field_editor.active and frame.field_budget_complete);
            const point = StateControls.point(c.layout.stateButtons()[@intFromBool(deleting)]);
            try std.testing.expectEqual(@as(?u64, @intFromEnum(opener)), c.registry.hit(point));
            try h.send(.{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
            try std.testing.expectEqual(@as(?u64, @intFromEnum(opener)), c.pressed);
            try std.testing.expect(!c.field_editor.active);
            if (omit_frame) {
                const partial_capacity = 1024 + frame.field_block_start + 8;
                try std.testing.expect(frame.field_block_end > frame.field_block_start + 8);
                try std.testing.expect(partial_capacity < quads.len);
                frame.quads = quads[0..partial_capacity];
                _ = try frame.buildRecovering(c, "omit held state opener before draft exists");
                try std.testing.expect(c.field_render_suspended and !frame.field_budget_complete);
            } else {
                try h.send(.{ .resize = .{ .x = 960, .y = 390 } });
                try std.testing.expect(!c.layout.statesFit());
            }
            try std.testing.expect(c.pressed == null);
            for (c.registry.nodes[0..c.registry.len]) |node| try std.testing.expect(node.id != @intFromEnum(app.layout.Widget.state_new) and node.id != @intFromEnum(app.layout.Widget.state_delete));
            try std.testing.expect(!c.field_editor.active);
            try before.unchanged(doc);
            if (omit_frame) {
                frame.quads = quads;
                _ = try frame.buildRecovering(c, "restore state openers before old release");
                try std.testing.expect(frame.field_budget_complete and !c.field_render_suspended);
            } else {
                try h.send(.{ .resize = .{ .x = 960, .y = 640 } });
            }
            try std.testing.expectEqual(@as(?u64, @intFromEnum(opener)), c.registry.hit(point));
            try h.send(.{ .pointer_up = .{ .point = point, .button = 1 } });
            try std.testing.expect(!c.field_editor.active and c.pressed == null);
            try std.testing.expect(!c.dispatcher.text_active);
            try before.unchanged(doc);
            try std.testing.expectEqualStrings(before.source, c.buffer.bytes());
            try h.click(c.layout.stateButtons()[@intFromBool(deleting)]);
            try std.testing.expect(c.field_editor.active);
            try std.testing.expectEqual(if (deleting) fields.Mode.delete_state else fields.Mode.new_state, c.field_editor.mode);
            try h.click(c.layout.fieldButtons()[1]);
            try before.unchanged(doc);
        }
    }
}
