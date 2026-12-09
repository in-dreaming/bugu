//! Real authored bank -> app controls -> public resident capture/restore -> disk.
//! Synthetic pointer/frames qualify this headless consumer only, not device/IME,
//! full save_restore, device streaming, graph capture or replay. The explicit
//! stream_direct_v1 cases use real authored Opus sources and public runtime gates.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const ui = @import("sme-ui");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const t = std.testing;
const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    resident: ?app.resident_state.Model = null,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    sequence: u64 = 0,
    fn create(root: std.Io.Dir, streaming: bool) !*Harness {
        var source = try fixture.source(a, if (streaming) 1 else 9600, 1, "mono", 4);
        defer a.free(source);
        if (streaming) {
            const declared = try std.mem.replaceOwned(u8, a, source, "\"multichannel\"]", "\"multichannel\",\"streaming\"]");
            a.free(source);
            source = declared;
        }
        return createSource(root, source);
    }
    fn createStream(root: std.Io.Dir) !*Harness {
        var source = try fixture.source(a, 1, 1, "mono", 4);
        defer a.free(source);
        // The real 44.1 kHz source resamples to 2400 frames. One 1/8 bar at
        // 600 BPM is exactly 2400 frames at 48 kHz. Author a matching tempo
        // loop so repeated capture/restore does not outlive a finite clock.
        const changes = [_][2][]const u8{
            .{ "\"multichannel\"]", "\"multichannel\",\"streaming\"]" },
            .{ "ppq=960\n", "ppq=960\nloop_present=true\nloop_start_tick=0\nloop_end_tick=480\n" },
            .{ "end_tick=800", "end_tick=480" },
            .{ "start_milli_bpm=1000000", "start_milli_bpm=600000" },
            .{ "end_milli_bpm=1000000", "end_milli_bpm=600000\nnumerator=1\ndenominator=8" },
            .{ "tick=800", "tick=480" },
        };
        for (changes) |change| {
            const replaced = try std.mem.replaceOwned(u8, a, source, change[0], change[1]);
            a.free(source);
            source = replaced;
        }
        return createSource(root, source);
    }
    fn createStates(root: std.Io.Dir, transition: bool) !*Harness {
        const base = try fixture.source(a, 9600, 1, "mono", 4);
        defer a.free(base);
        const capable = if (transition) try std.mem.replaceOwned(u8, a, base, "\"multichannel\"]", "\"multichannel\",\"transitions\"]") else try a.dupe(u8, base);
        defer a.free(capable);
        const source = try std.mem.concat(a, u8, &.{
            capable,
            \\[[states]]
            \\id="alternate"
            \\theme="theme"
            \\selector="fixed"
            \\
            ,
            if (transition)
                \\[[transitions]]
                \\id="change"
                \\from="idle"
                \\to="alternate"
                \\selector="fixed"
                \\source_exit="exit"
                \\target_entry="entry"
                \\fill="zero-route"
                \\sync="authored_exit_cue"
                \\paths={first=0,count=1}
                \\[[fills]]
                \\id="zero-route"
                \\source_exit="exit"
                \\target_entry="entry"
                \\steps={first=0,count=0}
                \\[[transition_paths]]
                \\id="change-path"
                \\fill="zero-route"
                \\transition="change"
                \\source_exit="exit"
                \\target_entry="entry"
                \\
            else
                "",
        });
        defer a.free(source);
        return createSource(root, source);
    }
    fn createSource(root: std.Io.Dir, source: []const u8) !*Harness {
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        self.controller = try a.create(app.Controller);
        self.controller.?.* = try app.Controller.init(&self.workspace, self.id, 7, 960, 640);
        try self.controller.?.attachInspector(&self.inspector);
        self.resident = try app.resident_state.Model.init(a, io, &self.workspace, self.id);
        try self.controller.?.attachResident(&self.resident.?);
        self.controller.?.dispatcher.window_focused = true;
        self.controller.?.focusSource();
        try self.controller.?.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);

        return self;
    }
    fn deinit(self: *Harness) void {
        if (self.resident) |*model| {
            model.close() catch @panic("resident cleanup did not complete");
            model.deinit(io) catch @panic("resident owner still retained");
        }
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }
    fn document(self: *Harness) !*work.Document {
        return self.workspace.get(self.id);
    }
    fn validate(self: *Harness) !void {
        try self.controller.?.action(.validate);
        try self.controller.?.runRequested(io, .{});
        if ((try self.document()).validation == .failed) {
            const failure = (try self.document()).validation.failed;
            std.debug.print("author Validate failure: {any}\n", .{failure});
            return failure.cause;
        }
        try std.testing.expect(self.inspector.product != null);
    }
    fn send(self: *Harness, window: u32, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{ .window_id = window, .timestamp_ns = self.sequence, .sequence = self.sequence, .session_epoch = self.controller.?.dispatcher.epoch, .payload = payload };
        try self.controller.?.handle(&event);
    }
    fn click(self: *Harness, window: u32, rect: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
        try self.send(window, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(window, .{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn selectState(self: *Harness) !app.preview.StateId {
        const parsed = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
        for (0..parsed.sourceAST().authors.len) |_| {
            if (parsed.sourceAST().authors[self.inspector.selected].table == .states) return app.preview.Model.selectedState(&self.inspector, try self.document());
            try self.click(7, self.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoState;
    }
    fn selectStateName(self: *Harness, name: []const u8) !app.preview.StateId {
        const parsed = if (self.inspector.parsed) |*value| value else return error.InvalidDraft;
        for (0..parsed.sourceAST().authors.len) |_| {
            const selected = parsed.sourceAST().authors[self.inspector.selected];
            if (selected.table == .states and std.mem.eql(u8, selected.id, name)) return app.preview.Model.selectedState(&self.inspector, try self.document());
            try self.click(7, self.controller.?.layout.inspector_buttons[1]);
        }
        return error.NoState;
    }
    fn panel(self: *Harness) !void {
        for (0..4) |_| {
            if (self.inspector.page == .resident) return;
            try self.click(7, self.controller.?.layout.inspector_buttons[2]);
        }
        return error.ResidentPanelUnavailable;
    }
    fn press(self: *Harness, operation: app.resident_state.Operation) !void {
        try self.panel();
        try self.click(7, self.controller.?.layout.residentButtons()[@intFromEnum(operation)]);
    }
    fn perform(self: *Harness, operation: app.resident_state.Operation) !void {
        try self.press(operation);
        try self.controller.?.runRequested(io, .{});
    }
    fn settle(self: *Harness) !void {
        for (0..128) |_| {
            if (!self.resident.?.pending()) return;
            try self.controller.?.tickResident();
        }
        return error.TestResidentPending;
    }
    fn open(self: *Harness) !void {
        try self.validate();
        _ = try self.selectStateName("idle");
        try self.perform(.open);
        try self.settle();
        try std.testing.expect(self.resident.?.phase == .idle);
    }
    fn capture(self: *Harness) !void {
        try self.perform(.capture);
        try self.settle();
    }
};

test "resident controls capture only after real fence then save and restore executed receipt" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    const before = m.session.?.renderer.renderFrame();
    const fence = try m.session.?.control.residentCaptureFrame();
    const render_call = m.session.?.renderer.callObservation().sequence;
    try h.perform(.capture);
    try t.expect(m.phase == .capturing and m.selected == null);
    try t.expectEqual(@as(u32, 1), (try m.session.?.owner.drainStatusV1()).resident_state_transactions);
    try t.expectError(error.OperationPending, h.perform(.save));
    try h.settle();
    // The non-mutating ordered fence may execute at the next Render call's
    // initial frame, exactly the current uncommitted horizon, not before + 1.
    try t.expectEqual(fence, m.last_capture_frame.?);
    try t.expect(m.session.?.renderer.renderFrame() >= before + app.resident_state.runtime.quantum_frames);
    try t.expect(m.session.?.renderer.callObservation().sequence > render_call);
    const decoded = try a.create(app.resident_state.music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try app.resident_state.music.ResidentStateCodecV1.decode(m.selected.?.slice(), decoded);
    try t.expectEqual(fence, decoded.header.capture_frame);
    try t.expect(decoded.header.capture_gate != 0 and decoded.header.execution_ordinal != 0);
    try t.expectEqual(@as(u32, 0), (try m.session.?.owner.drainStatusV1()).resident_state_transactions);
    try h.perform(.save);
    const file = try tmp.dir.readFileAlloc(io, app.resident_state.filename, a, .limited(app.resident_state.music.ResidentStateCodecV1.capacity));
    defer a.free(file);
    try t.expectEqualSlices(u8, m.selected.?.slice(), file);
    try h.perform(.step);
    try h.perform(.restore);
    try t.expect(m.phase == .restoring and m.last_restored == null);
    try h.settle();
    try t.expect(m.last_restored != null);
    try t.expectEqual(@as(u32, 0), (try m.session.?.owner.drainStatusV1()).resident_state_transactions);
    var label: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try m.row(5, &label), "Restored: real frame") != null);
}

test "resident reopening selects saved owned bytes explicitly and survives disk replacement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    try h.perform(.save);
    const digest = h.resident.?.selected_hash.?;
    try h.perform(.close);
    try h.resident.?.deinit(io);
    h.resident = null;
    h.resident = try app.resident_state.Model.init(a, io, &h.workspace, h.id);
    try h.controller.?.attachResident(&h.resident.?);
    try t.expect(h.resident.?.selected == null);
    try h.perform(.load);
    try t.expectEqualSlices(u8, &digest, &h.resident.?.selected_hash.?);
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = "corrupt later disk" });
    try h.perform(.open);
    try h.settle();
    try h.perform(.restore);
    try h.settle();
    try t.expect(h.resident.?.last_restored != null);
}

test "resident duplicate clicks retain the single queued operation and real transaction" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.press(.capture);
    try t.expectError(error.OperationPending, h.press(.capture));
    try h.controller.?.runRequested(io, .{});
    const ticket = h.resident.?.phase.capturing;
    try t.expectError(error.OperationPending, h.press(.capture));
    try t.expectEqual(ticket, h.resident.?.phase.capturing);
    try h.settle();
    try t.expectError(error.ResidentSessionAlreadyOpen, h.perform(.open));
}

test "resident cancel keeps selected snapshot and close drains pending restore ownership" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    const digest = h.resident.?.selected_hash.?;
    try h.perform(.capture);
    try t.expectError(error.OperationPending, h.perform(.stop));
    try h.perform(.cancel);
    try h.settle();
    try t.expect(h.resident.?.cancelled);
    try t.expectEqualSlices(u8, &digest, &h.resident.?.selected_hash.?);
    try t.expectEqual(@as(u32, 0), (try h.resident.?.session.?.owner.drainStatusV1()).resident_state_transactions);
    try h.perform(.restore);
    try t.expectError(error.OperationPending, h.perform(.stop));
    try h.perform(.close);
    try t.expect(h.resident.?.phase == .closed and h.resident.?.session == null);
    try t.expectEqual(@as(u64, 0), h.resident.?.last_close.?.sample_leases);
    try t.expectEqual(@as(u64, 0), h.resident.?.last_close.?.live_instances);
    // The explicit selected bytes are still owned until the model is disposed.
    try t.expectEqualSlices(u8, &digest, &h.resident.?.selected_hash.?);
}

test "resident edited source keeps actual active bank operations and close available" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    const doc = try h.document();
    const text = try std.mem.concat(a, u8, &.{ doc.source(), "\n# new draft\n" });
    defer a.free(text);
    _ = try doc.replace(doc.revision, text);
    const model = &h.resident.?;
    const before = try model.session.?.owner.snapshotV1();
    try t.expect(!try model.draftMatchesActive());
    const frame = model.session.?.renderer.renderFrame();
    try model.operate(io, .step);
    try t.expectEqual(frame + app.resident_state.runtime.quantum_frames, model.session.?.renderer.renderFrame());
    try model.operate(io, .capture);
    try h.settle();
    try t.expectEqualSlices(u8, &before.bank_content_hash, &model.selected_bank.?);
    try model.operate(io, .restore);
    try h.settle();
    try t.expect(model.last_restored != null and model.restore_terminal.?.event.terminal == .executed);
    try t.expectEqual(before.bank, (try model.session.?.owner.snapshotV1()).bank);
    try t.expectEqual(@as(u32, 0), (try model.session.?.owner.drainStatusV1()).resident_state_transactions);
    try expectRequestCreditsReturned(h);
    try h.controller.?.action(.close);
    try t.expect(h.controller.?.modal_close);
    const retained = h.resident.?.session.?;
    try h.controller.?.action(.cancel_close);
    try t.expect(!h.controller.?.quit_requested and h.resident.?.session.? == retained);
    try h.controller.?.action(.close);
    try h.controller.?.action(.discard_close);
    try t.expect(h.controller.?.quit_requested and h.resident.?.session == null);
}

test "resident corrupt Load preserves prior selection and wrong bank Restore rejects before admission" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    const digest = h.resident.?.selected_hash.?;
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = "bad" });
    try t.expectError(error.InvalidSnapshot, h.perform(.load));
    try t.expectEqualSlices(u8, &digest, &h.resident.?.selected_hash.?);
    try h.perform(.close);
    const doc = try h.document();
    const text = try std.mem.replaceOwned(u8, a, doc.source(), "\"stem\"", "\"different-stem\"");
    defer a.free(text);
    _ = try doc.replace(doc.revision, text);
    h.controller.?.revision = doc.revision;
    try h.controller.?.buffer.set(doc.source());
    try h.open();
    try t.expectError(error.StaleAssetGeneration, h.perform(.restore));
    try t.expect(h.resident.?.last_restored == null);
    try t.expectEqual(@as(u32, 0), (try h.resident.?.session.?.owner.drainStatusV1()).resident_state_transactions);
}

test "resident Save requires explicit unchanged-slot replacement and Cancel preserves project" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    try h.perform(.save);
    const doc = try h.document();
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    try t.expectError(error.ConfirmResidentOverwrite, h.perform(.save));
    try t.expect(h.resident.?.overwrite != null);
    try h.perform(.cancel);
    try t.expect(h.resident.?.overwrite == null);
    try t.expectError(error.ConfirmResidentOverwrite, h.perform(.save));
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = "changed" });
    try t.expectError(error.ResidentSlotChanged, h.perform(.save));
    try t.expectError(error.ConfirmResidentOverwrite, h.perform(.save));
    try h.perform(.save);
    const disk = try tmp.dir.readFileAlloc(io, "project.toml", a, .limited(app.controller.text_capacity));
    defer a.free(disk);
    try t.expectEqualSlices(u8, original, disk);
    try t.expectEqualSlices(u8, original, doc.source());
}

test "resident unsupported streaming bank stays outside session ownership with visible failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    try h.validate();
    _ = try h.selectState();
    try t.expectError(error.UnsupportedResidentProfile, h.perform(.open));
    try t.expect(h.resident.?.session == null);
    var label: [180]u8 = undefined;
    try t.expectEqualStrings("UnsupportedResidentProfile", try h.resident.?.row(3, &label));
}

test "resident model rejects another workspace identity and queued open rejects stale revision" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    var other = work.Workspace.init(a);
    defer other.deinit();
    const id = try other.open(io, tmp.dir, .{});
    var model = try app.resident_state.Model.init(a, io, &other, id);
    defer model.deinit(io) catch unreachable;
    try t.expectError(error.ResidentDocumentMismatch, h.controller.?.attachResident(&model));
    try h.validate();
    _ = try h.selectState();
    try h.press(.open);
    const doc = try h.document();
    const text = try std.mem.concat(a, u8, &.{ doc.source(), "\n# revision\n" });
    defer a.free(text);
    _ = try doc.replace(doc.revision, text);
    try t.expectError(error.StaleRevision, h.controller.?.runRequested(io, .{}));
    try t.expect(h.resident.?.session == null);
}

test "resident panel real frame paints controls and budget omission removes interactions" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectStateName("idle");
    try h.panel();
    var state_label: [272]u8 = undefined;
    try t.expectEqualStrings("State: idle", try h.controller.?.residentStateLabel(&state_label));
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
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(frame.resident_budget_complete and !h.controller.?.resident_render_suspended);
    const button = h.controller.?.layout.residentButtons()[0];
    const point: ui.geometry.Point = .{ .x = button.x + 2, .y = button.y + 2 };
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_open), h.controller.?.registry.hit(point).?);
    for ([_]app.resident_state.Operation{ .set_state, .stop, .profile, .streamed_fills }) |operation| {
        const action_button = h.controller.?.layout.residentButtons()[@intFromEnum(operation)];
        try t.expectEqual(@intFromEnum(app.layout.Widget.resident_open) + @intFromEnum(operation), h.controller.?.registry.hit(.{ .x = action_button.x + 2, .y = action_button.y + 2 }).?);
    }
    try h.perform(.profile);
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(frame.resident_budget_complete and !h.controller.?.resident_render_suspended);
    var profile_label: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try h.resident.?.row(0, &profile_label), "Stream v1") != null);
    const profile_button = h.controller.?.layout.residentButtons()[@intFromEnum(app.resident_state.Operation.profile)];
    const profile_point: ui.geometry.Point = .{ .x = profile_button.x + 2, .y = profile_button.y + 2 };
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_profile), h.controller.?.registry.hit(profile_point).?);
    try h.perform(.streamed_fills);
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(frame.resident_budget_complete);
    const fill_button = h.controller.?.layout.residentButtons()[11];
    const fill_point: ui.geometry.Point = .{ .x = fill_button.x + 2, .y = fill_button.y + 2 };
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_streamed_fills), h.controller.?.registry.hit(fill_point).?);
    try t.expectEqual(@as(usize, 24), h.controller.?.registry.len);
    var fill_label: [160]u8 = undefined;
    const fill_row = try h.resident.?.row(7, &fill_label);
    try t.expect(std.mem.indexOf(u8, fill_row, "Source / fills") != null and std.mem.indexOf(u8, fill_row, "new session") != null);
    frame.quads = quads[0..1024];
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(h.controller.?.resident_render_suspended);
    try t.expect(h.controller.?.registry.hit(point) == null);
    try t.expect(h.controller.?.registry.hit(profile_point) == null);
    try t.expect(h.controller.?.registry.hit(fill_point) == null);
    try t.expectError(error.ResidentPanelHidden, h.controller.?.action(.resident_streamed_fills));
    try t.expectError(error.ResidentPanelHidden, h.controller.?.action(.resident_open));
    frame.quads = quads;
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(!h.controller.?.resident_render_suspended);
    // The appended session-selector row adds 34 logical pixels. Preserve the
    // exact complete-panel boundary, including the existing state-label row.
    const minimum_height = app.layout.resident_state_y + 26 + 100;
    try t.expectEqual(@as(f32, 612), minimum_height);
    try h.send(7, .{ .resize = .{ .x = 720, .y = minimum_height } });
    frame.metrics = try ui.geometry.Metrics.init(.{ .x = 720, .y = minimum_height }, .{ .x = 720, .y = minimum_height }, 1);
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(frame.resident_budget_complete and !h.controller.?.resident_render_suspended);
    const narrow_button = h.controller.?.layout.residentButtons()[11];
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_streamed_fills), h.controller.?.registry.hit(.{ .x = narrow_button.x + 2, .y = narrow_button.y + 2 }).?);
    // The explanatory wording and both button modes fit even the minimum panel.
    var scratch: [ui.font.max_raster_bytes]u8 = undefined;
    for ([_][]const u8{ fill_row, "Full span", "Rolling" }, 0..) |text, index| {
        var width: f32 = 0;
        for (text) |byte| width += (try font.rasterize(byte, 16, &scratch)).advance;
        try t.expect(width <= if (index == 0) h.controller.?.layout.inspector.w - 8 else narrow_button.w - 6);
    }
    try h.send(7, .{ .resize = .{ .x = 720, .y = minimum_height - 1 } });
    frame.metrics = try ui.geometry.Metrics.init(.{ .x = 720, .y = minimum_height - 1 }, .{ .x = 720, .y = minimum_height - 1 }, 1);
    _ = try frame.buildRecovering(h.controller.?, "headless");
    try t.expect(h.controller.?.resident_render_suspended);
    try t.expect(h.controller.?.registry.hit(.{ .x = narrow_button.x + 2, .y = narrow_button.y + 2 }) == null);
}

test "resident fixed slot rejects symlink and directory without changing target bytes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    try h.capture();
    const hash_before = h.resident.?.selected_hash.?;
    try tmp.dir.writeFile(io, .{ .sub_path = "target.keep", .data = "private unchanged target" });
    try tmp.dir.symLink(io, "target.keep", app.resident_state.filename, .{});
    if (h.perform(.save)) |_| return error.ExpectedUnsafeSlotRejection else |_| {}
    if (h.perform(.load)) |_| return error.ExpectedUnsafeSlotRejection else |_| {}
    const target = try tmp.dir.readFileAlloc(io, "target.keep", a, .limited(128));
    defer a.free(target);
    try t.expectEqualStrings("private unchanged target", target);
    try t.expectEqualSlices(u8, &hash_before, &h.resident.?.selected_hash.?);
    try t.expect(h.resident.?.overwrite == null);
    try tmp.dir.deleteFile(io, app.resident_state.filename);
    try tmp.dir.createDir(io, app.resident_state.filename, .default_dir);
    if (h.perform(.save)) |_| return error.ExpectedUnsafeSlotRejection else |_| {}
    if (h.perform(.load)) |_| return error.ExpectedUnsafeSlotRejection else |_| {}
    try t.expectEqual(.directory, (try tmp.dir.statFile(io, app.resident_state.filename, .{ .follow_symlinks = false })).kind);
    try t.expectEqualSlices(u8, &hash_before, &h.resident.?.selected_hash.?);
}

test "resident controls keyboard Tab and Enter activate actual open and capture once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectState();
    try h.panel();
    for (0..44) |_| {
        if (h.controller.?.dispatcher.focused == @intFromEnum(app.layout.Widget.resident_open)) break;
        try h.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    }
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_open), h.controller.?.dispatcher.focused.?);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try t.expect(h.controller.?.requested == null);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try t.expectEqual(app.controller.Action.resident_open, h.controller.?.requested.?.action);
    try h.controller.?.runRequested(io, .{});
    try h.settle();
    for (0..2) |_| try h.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_capture), h.controller.?.dispatcher.focused.?);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try h.controller.?.runRequested(io, .{});
    try t.expect(h.resident.?.phase == .capturing);
    try h.settle();
    try t.expect(h.resident.?.selected != null);
}

test "resident actual borrowed sound holds cleanup then release permits same owner retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    const session = h.resident.?.session.?;
    const sound = session.provider.loaded.tables.sounds[0].key.id;
    const lease = try session.owner.acquireSoundV1(session.bank.?, sound);
    var released = false;
    defer if (!released) lease.release();
    try t.expectError(error.DrainPending, h.perform(.close));
    try t.expect(h.resident.?.session.? == session);
    try t.expect(h.resident.?.phase == .closing);
    try t.expect(h.resident.?.compiled_bytes != null);
    try t.expect(h.resident.?.last_close == null);
    try t.expectError(error.ResidentCleanupPending, h.resident.?.deinit(io));
    lease.release();
    released = true;
    try h.perform(.close);
    try t.expect(h.resident.?.session == null and h.resident.?.compiled_bytes == null);
    try t.expectEqual(@as(u64, 0), h.resident.?.last_close.?.sample_leases);
    try t.expectEqual(@as(u64, 0), h.resident.?.last_close.?.live_instances);
}

fn expectRequestCreditsReturned(h: *Harness) !void {
    const owner = h.resident.?.session.?.owner;
    const status = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), status.queued_requests);
    try t.expectEqual(@as(u32, 0), status.in_flight_requests);
    const capacity: app.resident_state.music.MusicRuntimeCapacityV1 = .{};
    try t.expectEqual(@as(u32, capacity.receipt_slots), owner.ingress.credits.load(.acquire));
}

test "resident selected compiled State executes an authored transition before reporting success" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStates(tmp.dir, true);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    const desired = try h.selectStateName("alternate");
    var present = false;
    for (m.session.?.provider.loaded.tables.states) |state| if (state.key.id == desired.value()) {
        present = true;
    };
    try t.expect(present);
    try h.perform(.set_state);
    const ticket = m.phase.changing;
    try t.expect(m.request_terminal == null);
    try t.expectError(error.OperationPending, h.perform(.set_state));
    try h.settle();
    try t.expectEqual(ticket, m.request_terminal.?.ticket);
    try t.expect(m.request_terminal.?.event.terminal == .executed);
    try t.expectEqual(desired, (try m.session.?.owner.snapshotV1()).committed_state);
    try t.expect(m.last_pcm_peak > 0);
    try expectRequestCreditsReturned(h);
    var label: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try m.row(5, &label), "state executed") != null);
    // A new capture owns its own fence result; it cannot show a stale State receipt.
    try h.capture();
    try t.expect(m.request_terminal == null and m.selected != null);
    try h.perform(.stop);
    const stop_ticket = m.phase.stopping;
    try h.settle();
    try t.expectEqual(stop_ticket, m.request_terminal.?.ticket);
    try t.expect(m.request_terminal.?.event.terminal == .executed);
    try t.expectEqual(@as(u32, 0), (try m.session.?.owner.drainStatusV1()).active_music_groups);
    try h.perform(.step);
    try t.expectEqual(@as(f32, 0), m.last_pcm_peak);
    try expectRequestCreditsReturned(h);
    try h.perform(.close);
    try t.expectEqual(@as(u64, 0), m.last_close.?.sample_leases);
    try t.expectEqual(@as(u64, 0), m.last_close.?.live_instances);
}

test "resident rejected State keeps the actual old group and rendered PCM" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStates(tmp.dir, false);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    const before = try m.session.?.owner.snapshotV1();
    const group = m.session.?.owner.active_group.?;
    _ = try h.selectStateName("alternate");
    try h.perform(.set_state);
    const ticket = m.phase.changing;
    try t.expectError(error.TransitionNotFound, h.settle());
    try t.expectEqual(ticket, m.request_terminal.?.ticket);
    try t.expectEqual(.transition_not_found, m.request_terminal.?.event.terminal.rejected);
    try t.expectEqual(before.committed_state, (try m.session.?.owner.snapshotV1()).committed_state);
    try t.expect(group.eql(m.session.?.owner.active_group.?));
    try h.perform(.step);
    try t.expect(m.last_pcm_peak > 0);
    try expectRequestCreditsReturned(h);
    var label: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try m.row(5, &label), "transition_not_found") != null);
}

test "resident emergency Stop interrupts pending Open and repeated keyboard activation returns credits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectStateName("idle");
    try h.perform(.open);
    const m = &h.resident.?;
    const initial = m.phase.starting;
    try h.press(.stop);
    try t.expectError(error.OperationPending, h.press(.stop));
    try h.controller.?.runRequested(io, .{});
    const stop_ticket = m.phase.stopping;
    try t.expectEqual(initial, m.interrupted_ticket.?);
    try t.expectError(error.OperationPending, h.perform(.stop));
    try t.expectEqual(stop_ticket, m.phase.stopping);
    try h.settle();
    try t.expectEqual(initial, m.interrupted_terminal.?.ticket);
    try t.expect(m.interrupted_terminal.?.event == .terminal);
    try t.expectEqual(stop_ticket, m.request_terminal.?.ticket);
    try t.expect(m.request_terminal.?.event.terminal != .rejected);
    try expectRequestCreditsReturned(h);
    // Focus the real Stop widget via navigation. Repeats admit no command;
    // another intentional Enter after the terminal is a separate real request.
    for (0..44) |_| {
        if (h.controller.?.dispatcher.focused == @intFromEnum(app.layout.Widget.resident_stop)) break;
        try h.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    }
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_stop), h.controller.?.dispatcher.focused.?);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try t.expect(h.controller.?.requested == null);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try h.controller.?.runRequested(io, .{});
    const repeated = m.phase.stopping;
    try t.expect(repeated.request_id > stop_ticket.request_id);
    try t.expectError(error.RequestRejected, h.settle());
    try t.expectEqual(repeated, m.request_terminal.?.ticket);
    try t.expectEqual(.invalid_state, m.request_terminal.?.event.terminal.rejected);
    try expectRequestCreditsReturned(h);
    try h.perform(.close);
    try t.expect(m.session == null);
    try t.expectEqual(@as(u64, 0), m.last_close.?.sample_leases);
    try t.expectEqual(@as(u64, 0), m.last_close.?.live_instances);
}

test "resident Stop retains both real terminals while an authored State request is pending" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStates(tmp.dir, true);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    _ = try h.selectStateName("alternate");
    try h.perform(.set_state);
    const state_ticket = m.phase.changing;
    // One real public turn admits and plans the cue-bound request; Stop does
    // not merely beat a still-unread ingress cell in this regression.
    try h.controller.?.tickResident();
    try t.expect(m.phase == .changing and m.request_terminal == null);
    try t.expectEqual(@as(u32, 1), (try m.session.?.owner.drainStatusV1()).in_flight_requests);
    try t.expect(m.session.?.owner.pending != null or m.session.?.owner.preparing != null);
    try h.perform(.stop);
    const stop_ticket = m.phase.stopping;
    try t.expectEqual(state_ticket, m.interrupted_ticket.?);
    try h.settle();
    try t.expect(m.interrupted_ticket == null);
    try t.expectEqual(state_ticket, m.interrupted_terminal.?.ticket);
    try t.expectEqual(stop_ticket, m.request_terminal.?.ticket);
    try t.expect(m.request_terminal.?.event.terminal != .rejected);
    try expectRequestCreditsReturned(h);
    try h.perform(.close);
    try t.expectEqual(@as(u64, 0), m.last_close.?.sample_leases);
    try t.expectEqual(@as(u64, 0), m.last_close.?.live_instances);
}

test "resident State keeps queued revision guard and resolves only actual active bank IDs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStates(tmp.dir, true);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    const session = m.session.?;
    const absent = try app.preview.StateId.fromName("not-in-this-bank");
    try t.expectError(error.StateOutsideResidentBank, m.changeState(absent));
    try expectRequestCreditsReturned(h);
    _ = try h.selectStateName("alternate");
    try h.press(.set_state);
    const doc = try h.document();
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# edited after click\n" });
    defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    try t.expectError(error.StaleRevision, h.controller.?.runRequested(io, .{}));
    try t.expect(m.session.? == session and m.phase == .idle);
    try expectRequestCreditsReturned(h);
    const alternate = try app.preview.StateId.fromName("alternate");
    try m.changeState(alternate);
    try t.expect(m.phase == .changing);
    try h.settle();
    try t.expect(m.request_terminal.?.event.terminal == .executed);
    try t.expectEqual(alternate, (try session.owner.snapshotV1()).committed_state);
    try t.expectError(error.StateOutsideResidentBank, m.changeState(absent));
    try expectRequestCreditsReturned(h);
    try h.perform(.stop);
    try h.settle();
    try t.expect(m.request_terminal.?.event.terminal == .executed);
    try expectRequestCreditsReturned(h);
    try h.perform(.close);
    try t.expect(m.session == null);
}

test "resident Close actually drains admitted changing and stopping owners" {
    for ([_]bool{ false, true }) |stop_first| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.createStates(tmp.dir, true);
        defer h.deinit();
        try h.open();
        const m = &h.resident.?;
        _ = try h.selectStateName("alternate");
        try h.perform(.set_state);
        try h.controller.?.tickResident();
        try t.expect(m.phase == .changing);
        try t.expectEqual(@as(u32, 1), (try m.session.?.owner.drainStatusV1()).in_flight_requests);
        if (stop_first) {
            try h.perform(.stop);
            try t.expect(m.phase == .stopping and m.interrupted_ticket != null);
        }
        try h.perform(.close);
        try t.expect(m.session == null and m.compiled_bytes == null and !m.pending());
        try t.expectEqual(@as(u64, 0), m.last_close.?.sample_leases);
        try t.expectEqual(@as(u64, 0), m.last_close.?.live_instances);
    }
}

const resident_runtime = app.resident_state.runtime;
const resident_music = app.resident_state.music;
const PcmQuantum = [resident_runtime.quantum_frames * 2]f32;

fn openStream(h: *Harness) !void {
    try h.perform(.profile);
    try t.expectEqual(.stream_direct_v1, h.resident.?.snapshot_profile);
    try h.open();
    const session = h.resident.?.session.?;
    try t.expectEqual(.stream_direct_v1, session.owned_config.value.snapshot_profile);
    try t.expectEqual(.integrated, session.owned_config.value.control_driver);
    try t.expectEqual(@as(usize, 1), session.provider.stream_count);
    try t.expect(session.provider.counts.opened > 0 and session.provider.counts.read_attempts > 0);
    try t.expectEqual(.streaming, session.provider.loaded.tables.sounds[0].storage);
    try t.expect(session.owner.active_group != null);
    try expectRequestCreditsReturned(h);
}

fn expectStreamClosed(h: *Harness) !void {
    const m = &h.resident.?;
    try t.expect(m.phase == .closed and m.session == null and m.compiled_bytes == null);
    const report = m.last_close.?;
    try t.expect(report.provider.opened > 0 and report.provider.read_attempts > 0);
    try t.expectEqual(report.provider.opened, report.provider.closed);
    try t.expectEqual(@as(usize, 0), report.provider.live);
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
}

fn expectNoSnapshotTransaction(h: *Harness) !void {
    try expectRequestCreditsReturned(h);
    try t.expectEqual(@as(u32, 0), (try h.resident.?.session.?.owner.drainStatusV1()).resident_state_transactions);
}

fn replaceDraft(h: *Harness, old: []const u8, new: []const u8) !void {
    const doc = try h.document();
    const text = try std.mem.replaceOwned(u8, a, doc.source(), old, new);
    defer a.free(text);
    _ = try doc.replace(doc.revision, text);
    h.controller.?.revision = doc.revision;
    try h.controller.?.buffer.set(doc.source());
}

// Keep the actual rendered capture quantum independently of the selected
// encoded bytes. Neither snapshot decoding nor stream-ring internals supply it.
fn captureStreamQuantum(h: *Harness) !PcmQuantum {
    const m = &h.resident.?;
    const fence = try m.session.?.control.residentCaptureFrame();
    try h.perform(.capture);
    try t.expect(m.phase == .capturing);
    var reference: ?PcmQuantum = null;
    for (0..128) |_| {
        if (!m.pending()) break;
        try h.controller.?.tickResident();
        if (m.last_pcm_start_frame == fence) reference = m.last_pcm;
    }
    try t.expect(!m.pending());
    try t.expectEqual(fence, m.last_capture_frame.?);
    try t.expect(reference != null);
    const decoded = try a.create(resident_music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try resident_music.ResidentStateCodecV1.decode(m.selected.?.slice(), decoded);
    try t.expectEqual(@as(u16, 2), decoded.header.profile_version);
    try t.expectEqual(.stream_direct_v1, m.selected_profile.?);
    try t.expectEqual(fence, decoded.header.capture_frame);
    try t.expect(decoded.header.capture_gate != 0 and decoded.header.execution_ordinal != 0);
    try t.expect(decoded.header.mode == .playing and decoded.header.physical_segment != 0);
    var peak: f32 = 0;
    for (reference.?) |sample| peak = @max(peak, @abs(sample));
    try t.expect(peak > 0.001);
    try expectNoSnapshotTransaction(h);
    return reference.?;
}

fn restoreStreamQuantum(h: *Harness, reference: *const PcmQuantum) !void {
    const m = &h.resident.?;
    try h.perform(.restore);
    const ticket = m.phase.restoring;
    try t.expect(m.last_restored == null and m.restore_terminal == null);
    var restored: PcmQuantum = undefined;
    var count: usize = 0;
    // Polling can retire an old stream group after installation. Save the PCM
    // as soon as the real execution receipt identifies the installation frame,
    // rather than using whichever quantum happens to finish acknowledgement.
    for (0..128) |_| {
        if (!m.pending() and count == restored.len) break;
        if (m.pending()) try h.controller.?.tickResident() else try h.perform(.step);
        if (m.restore_receipt) |receipt| {
            const start = m.last_pcm_start_frame.?;
            const wanted = receipt.effective_frame + count / 2;
            if (start <= wanted and wanted < start + resident_runtime.quantum_frames and count < restored.len) {
                const offset: usize = @intCast((wanted - start) * 2);
                const copied = @min(restored.len - count, m.last_pcm.len - offset);
                @memcpy(restored[count..][0..copied], m.last_pcm[offset..][0..copied]);
                count += copied;
            }
        }
    }
    try t.expect(!m.pending());
    try t.expectEqual(restored.len, count);
    try t.expectEqual(ticket, m.restore_accepted.?.ticket);
    try t.expectEqual(ticket, m.restore_terminal.?.ticket);
    try t.expect(m.restore_accepted.?.event == .accepted);
    try t.expect(m.restore_terminal.?.event.terminal == .executed);
    try t.expectEqual(m.last_restored.?, m.restore_terminal.?.event.terminal.executed);
    try t.expectEqual(m.last_restored.?, m.restore_receipt.?);
    for (reference, restored) |expected, sample| try t.expectApproxEqAbs(expected, sample, 0.0001);
    try t.expectError(error.StaleResidentTransaction, m.session.?.owner.pollRestoreStateV1(ticket));
    try expectNoSnapshotTransaction(h);
}

// Deliberately separate real public owners so Cancel can run after publication
// and before Render claims an install. This follows the public stream consumer;
// it does not edit readiness, stream buffers, phases, or scheduler state.
fn controlTurn(session: *resident_runtime.Session) !void {
    _ = try session.owner.controlTickV1(resident_runtime.audio.runtime.max_control_drain);
}

fn workerTurns(session: *resident_runtime.Session) !void {
    for (0..resident_runtime.max_worker_steps) |_| if (!try session.owner.workerOneV1()) break;
}

fn renderTurn(session: *resident_runtime.Session) !void {
    var pcm: PcmQuantum = undefined;
    try session.backend.adapter.renderChecked(&pcm, resident_runtime.quantum_frames);
}

fn publishStreamRestore(h: *Harness) !resident_music.MusicRequestTicketV1 {
    try h.perform(.restore);
    const session = h.resident.?.session.?;
    const ticket = h.resident.?.phase.restoring;
    try controlTurn(session);
    try workerTurns(session);
    try controlTurn(session);
    try renderTurn(session); // Real decoded-window visibility gate.
    try controlTurn(session); // Public Control publishes the installation.
    try t.expectEqual(.pending, try session.owner.pollRestoreStateV1(ticket));
    try t.expectEqual(.published, session.owner.resident_state.?.restore_stage);
    try t.expect(session.owner.resident_state.?.lower != null);
    return ticket;
}

test "snapshot profile pointer and keyboard controls lock the immutable active session" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStream(tmp.dir);
    defer h.deinit();
    const m = &h.resident.?;
    try t.expectEqual(.resident_v1, m.snapshot_profile);
    try t.expect(m.selected_profile == null);
    try h.perform(.profile);
    try t.expectEqual(.stream_direct_v1, m.snapshot_profile);
    for (0..44) |_| {
        if (h.controller.?.dispatcher.focused == @intFromEnum(app.layout.Widget.resident_profile)) break;
        try h.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    }
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_profile), h.controller.?.dispatcher.focused.?);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try t.expect(h.controller.?.requested == null);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try t.expectEqual(app.controller.Action.resident_profile, h.controller.?.requested.?.action);
    try h.controller.?.runRequested(io, .{});
    try t.expectEqual(.resident_v1, m.snapshot_profile);
    try openStream(h);
    const session = m.session.?;
    try t.expectError(error.SnapshotConfigLocked, h.perform(.profile));
    try t.expect(m.session.? == session);
    try t.expectEqual(.stream_direct_v1, m.snapshot_profile);
    try t.expectEqual(.stream_direct_v1, session.owned_config.value.snapshot_profile);
    try h.capture();
    try h.perform(.save);
    try h.perform(.close);
    const selected = m.selected.?;
    const digest = m.selected_hash.?;
    try t.expectError(error.ConfirmResidentOverwrite, h.perform(.save));
    try t.expect(m.overwrite != null);
    try h.perform(.profile);
    try t.expectEqual(.resident_v1, m.snapshot_profile);
    try t.expectEqual(.stream_direct_v1, m.selected_profile.?);
    try t.expect(m.selected.? == selected and m.overwrite == null);
    try t.expectError(error.SnapshotProfileMismatch, h.perform(.save));
    try t.expectError(error.SnapshotProfileMismatch, h.perform(.load));
    try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
    try t.expect(m.selected.? == selected);
    const disk = try tmp.dir.readFileAlloc(io, app.resident_state.filename, a, .limited(resident_music.ResidentStateCodecV1.capacity));
    defer a.free(disk);
    try t.expectEqualSlices(u8, selected.slice(), disk);
}

test "stream app controls capture semantic2 and restore actual PCM in same and reopened sessions" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStream(tmp.dir);
    defer h.deinit();
    try openStream(h);
    try h.perform(.step);
    const reference = try captureStreamQuantum(h);
    const digest = h.resident.?.selected_hash.?;
    var status_label: [160]u8 = undefined;
    var expected_label: [160]u8 = undefined;
    const status = try h.resident.?.session.?.owner.snapshotV1();
    try t.expectEqualStrings(try std.fmt.bufPrint(&expected_label, "Legacy={}; drops={d}; no replay", .{ status.complete, status.dropped_observations }), try h.resident.?.row(3, &status_label));
    try h.perform(.save);
    try h.perform(.step);
    try restoreStreamQuantum(h, &reference);
    try h.perform(.close);
    try expectStreamClosed(h);
    try h.resident.?.deinit(io);
    h.resident = null;
    h.resident = try app.resident_state.Model.init(a, io, &h.workspace, h.id);
    try h.controller.?.attachResident(&h.resident.?);
    try t.expect(h.resident.?.selected == null and h.resident.?.selected_profile == null);
    try h.perform(.profile);
    try h.perform(.load);
    try t.expectEqual(.loaded, h.resident.?.selected_origin);
    try t.expectEqual(.stream_direct_v1, h.resident.?.selected_profile.?);
    try t.expectEqualSlices(u8, &digest, &h.resident.?.selected_hash.?);
    // The loaded owner is independent of later on-disk bytes.
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = "replaced after Load" });
    try h.perform(.open);
    try h.settle();
    try restoreStreamQuantum(h, &reference);
    var label: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try h.resident.?.row(6, &label), "stream_direct_v1") != null);
    try h.perform(.close);
    try expectStreamClosed(h);
}

test "stream corrupt and cross-profile Load and wrong-bank Restore preserve owned selection and old PCM" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var resident_tmp = t.tmpDir(.{});
    defer resident_tmp.cleanup();
    const resident = try Harness.create(resident_tmp.dir, false);
    defer resident.deinit();
    try resident.open();
    try resident.capture();
    const h = try Harness.createStream(tmp.dir);
    defer h.deinit();
    try openStream(h);
    try h.capture();
    const m = &h.resident.?;
    const selected = m.selected.?;
    const digest = m.selected_hash.?;
    const group = m.session.?.owner.active_group.?;
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = resident.resident.?.selected.?.slice() });
    try t.expectError(error.SnapshotProfileMismatch, h.perform(.load));
    const corrupt = try a.dupe(u8, selected.slice());
    defer a.free(corrupt);
    corrupt[corrupt.len - 1] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = app.resident_state.filename, .data = corrupt });
    try t.expectError(error.InvalidSnapshotChecksum, h.perform(.load));
    try t.expect(m.selected.? == selected);
    try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
    try t.expect(group.eql(m.session.?.owner.active_group.?));
    try expectNoSnapshotTransaction(h);
    try h.perform(.step);
    try t.expect(m.last_pcm_peak > 0.001);
    try h.perform(.close);
    try replaceDraft(h, "\"stem\"", "\"different-stream-stem\"");
    try h.open();
    const new_group = m.session.?.owner.active_group.?;
    try t.expectError(error.StaleAssetGeneration, h.perform(.restore));
    // Immediate rejection allocates no transaction and must not leave the UI
    // tagged as busy; the unchanged real Step below must still render old PCM.
    try t.expect(m.phase == .idle and !m.pending());
    try t.expect(m.last_restored == null and m.restore_terminal == null);
    try t.expect(m.selected.? == selected);
    try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
    try t.expect(new_group.eql(m.session.?.owner.active_group.?));
    try expectNoSnapshotTransaction(h);
    try h.perform(.step);
    try t.expect(m.last_pcm_peak > 0.001);
    try h.perform(.close);
    try expectStreamClosed(h);
    // A real resident recompilation admits a new resident session while the
    // old semantic2 selection remains owned. Restore rejects the mismatch
    // before considering this new bank or consuming a request credit.
    try h.perform(.profile);
    try replaceDraft(h, "resident_limit_bytes=1\n", "resident_limit_bytes=9600\n");
    // Required streaming capability requires nonempty chunks/seeks. This new
    // bank is actually all-resident, so author its capability coherently too.
    try replaceDraft(h, "\"multichannel\",\"streaming\"]", "\"multichannel\"]");
    try h.open();
    const resident_group = m.session.?.owner.active_group.?;
    try t.expectError(error.SnapshotProfileMismatch, h.perform(.restore));
    try t.expect(resident_group.eql(m.session.?.owner.active_group.?));
    try t.expect(m.selected.? == selected);
    try expectNoSnapshotTransaction(h);
    try h.perform(.step);
    try t.expect(m.last_pcm_peak > 0.001);
}

test "stream Cancel before admission and during prefetch retains ticket until real acknowledgement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStream(tmp.dir);
    defer h.deinit();
    try openStream(h);
    try h.capture();
    const m = &h.resident.?;
    const digest = m.selected_hash.?;
    const group = m.session.?.owner.active_group.?;
    for ([_]bool{ false, true }) |prefetch| {
        try h.perform(.restore);
        const ticket = m.phase.restoring;
        if (prefetch) try controlTurn(m.session.?);
        try h.perform(.cancel);
        try t.expect(m.phase == .restoring and m.cancelled);
        try t.expectEqual(ticket, m.phase.restoring);
        if (prefetch) try t.expectError(error.DrainPending, m.session.?.owner.acknowledgeRestoreV1(ticket));
        try h.settle();
        try t.expectEqual(ticket, m.restore_accepted.?.ticket);
        try t.expectEqual(ticket, m.restore_terminal.?.ticket);
        try t.expectEqual(.cancelled, m.restore_terminal.?.event.terminal.rejected);
        try t.expect(m.last_restored == null);
        try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
        try t.expect(group.eql(m.session.?.owner.active_group.?));
        try t.expectError(error.StaleResidentTransaction, m.session.?.owner.pollRestoreStateV1(ticket));
        try expectNoSnapshotTransaction(h);
        try h.perform(.step);
        try t.expect(m.last_pcm_peak > 0.001);
    }
    try h.perform(.close);
    try expectStreamClosed(h);
}

test "stream Cancel wins published install but a real executed install remains authoritative" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.createStream(tmp.dir);
    defer h.deinit();
    try openStream(h);
    try h.capture();
    const m = &h.resident.?;
    const group = m.session.?.owner.active_group.?;
    const digest = m.selected_hash.?;
    const cancelled = try publishStreamRestore(h);
    try h.perform(.cancel);
    try controlTurn(m.session.?); // Publish invalidation before Render claims.
    try h.settle();
    try t.expectEqual(cancelled, m.restore_terminal.?.ticket);
    try t.expectEqual(.cancelled, m.restore_terminal.?.event.terminal.rejected);
    try t.expect(m.last_restored == null and group.eql(m.session.?.owner.active_group.?));
    try expectNoSnapshotTransaction(h);
    const installed = try publishStreamRestore(h);
    const lower = m.session.?.owner.resident_state.?.lower.?;
    try renderTurn(m.session.?); // Install wins before the app observes Cancel.
    try t.expectEqual(.executed, (try m.session.?.control.pollResidentTransaction(lower)).?.outcome);
    try h.perform(.cancel);
    try h.settle();
    try t.expectEqual(installed, m.restore_terminal.?.ticket);
    try t.expect(m.restore_terminal.?.event.terminal == .executed);
    try t.expectEqual(m.last_restored.?, m.restore_terminal.?.event.terminal.executed);
    try t.expect(!group.eql(m.session.?.owner.active_group.?));
    try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
    try expectNoSnapshotTransaction(h);
    try h.perform(.close);
    try expectStreamClosed(h);
}

test "stream Close drains a pending restore and preserves failed source-close owner for retry" {
    for ([_]bool{ false, true }) |published| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.createStream(tmp.dir);
        defer h.deinit();
        try openStream(h);
        try h.capture();
        const m = &h.resident.?;
        const selected = m.selected.?;
        if (published) _ = try publishStreamRestore(h) else try h.perform(.restore);
        const session = m.session.?;
        if (published) {
            session.provider.fault.fail_close = true;
            defer session.provider.fault.fail_close = false;
            try t.expectError(error.SourceCloseFailed, h.perform(.close));
            try t.expect(m.session.? == session and m.phase == .closing);
            try t.expect(m.compiled_bytes != null and m.last_close == null);
            try t.expect(session.provider.counts.live > 0);
            try t.expectError(error.ResidentCleanupPending, m.deinit(io));
            try t.expectError(error.SnapshotConfigLocked, m.operate(io, .profile));
            try t.expectError(error.StreamedFillConfigLocked, m.operate(io, .streamed_fills));
            session.provider.fault.fail_close = false;
        }
        try h.perform(.close);
        try expectStreamClosed(h);
        try t.expect(m.selected.? == selected);
    }
}

test "streamed fill selector defaults strict and preserves pointer keyboard modal and revision guards" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    const m = &h.resident.?;
    const c = h.controller.?;
    try t.expectEqual(.full_span, m.streamed_fill_mode);
    try t.expectEqualStrings("Full span", m.streamedFillLabel());
    try h.panel();
    const rect = c.layout.residentButtons()[@intFromEnum(app.resident_state.Operation.streamed_fills)];
    try h.click(8, rect);
    try t.expect(c.requested == null);
    try h.send(7, .{ .focus = false });
    try h.click(7, rect);
    try t.expect(c.requested == null);
    try h.send(7, .{ .focus = true });
    try h.press(.streamed_fills);
    try t.expectEqual(app.controller.Action.resident_streamed_fills, c.requested.?.action);
    try t.expectError(error.OperationPending, h.press(.streamed_fills));
    try t.expectEqual(.full_span, m.streamed_fill_mode);
    try c.runRequested(io, .{});
    try t.expectEqual(.rolling_high_watermark, m.streamed_fill_mode);
    try t.expectEqual(.resident_v1, m.snapshot_profile);
    c.focusSource();
    for (0..45) |_| {
        if (c.dispatcher.focused == @intFromEnum(app.layout.Widget.resident_streamed_fills)) break;
        try h.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    }
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_streamed_fills), c.dispatcher.focused.?);
    try h.send(8, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try t.expect(c.requested == null);
    try h.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try c.runRequested(io, .{});
    try t.expectEqual(.full_span, m.streamed_fill_mode);

    c.focusSource();
    try c.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .verified_native_close);
    try h.send(7, .{ .composition = try ui.input.Text.init("中文") });
    try t.expectError(error.CompositionActive, c.action(.resident_streamed_fills));
    _ = c.dispatcher.cancelComposition();
    try replaceDraft(h, "private production note", "a changed note");
    try c.action(.close);
    try t.expect(c.modal_close);
    try t.expectError(error.ModalCapture, c.action(.resident_streamed_fills));
    try c.action(.cancel_close);
    try h.press(.streamed_fills);
    try replaceDraft(h, "a changed note", "a newer note");
    try t.expectError(error.StaleRevision, c.runRequested(io, .{}));
    try t.expectEqual(.full_span, m.streamed_fill_mode);
    try t.expect(c.requested == null and m.session == null);
}

test "streamed fill mode reaches actual owner while snapshot selection and saved bytes remain independent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open();
    const m = &h.resident.?;
    try t.expectEqual(.full_span, m.session.?.owned_config.value.streamed_fill_mode);
    try t.expectEqual(.full_span, m.session.?.owner.config_v1.streamed_fill_mode);
    try t.expectEqual(.initial_bank_only, m.session.?.owned_config.value.streaming_reservation);
    try h.capture();
    try h.perform(.save);
    try h.perform(.close);
    const selected = m.selected.?;
    const digest = m.selected_hash.?;
    const doc = try h.document();
    const revision = doc.revision;
    const source = try a.dupe(u8, doc.source());
    defer a.free(source);
    try t.expectError(error.ConfirmResidentOverwrite, h.perform(.save));
    try h.perform(.streamed_fills);
    try t.expect(m.overwrite == null and m.selected.? == selected);
    try t.expectEqual(.resident_v1, m.snapshot_profile);
    try t.expectEqual(.resident_v1, m.selected_profile.?);
    try t.expectEqualSlices(u8, &digest, &m.selected_hash.?);
    try t.expectEqual(revision, doc.revision);
    try t.expectEqualStrings(source, doc.source());
    const disk = try tmp.dir.readFileAlloc(io, app.resident_state.filename, a, .limited(resident_music.ResidentStateCodecV1.capacity));
    defer a.free(disk);
    try t.expectEqualSlices(u8, selected.slice(), disk);
    try h.perform(.open);
    try h.settle();
    const session = m.session.?;
    try t.expectEqual(.rolling_high_watermark, session.owned_config.value.streamed_fill_mode);
    try t.expectEqual(.rolling_high_watermark, session.owner.config_v1.streamed_fill_mode);
    try t.expectEqual(.integrated, session.owner.config_v1.control_driver);
    try t.expectEqual(.release_profile, session.owner.config_v1.streaming_reservation);
    try t.expectEqual(.resident_v1, session.owner.config_v1.snapshot_profile);
    try t.expect(session.owner.owned_streaming != null);
    try t.expectEqual(@as(usize, 0), session.provider.stream_count);
    try h.perform(.restore);
    try h.settle();
    try t.expect(m.last_restored != null and m.selected.? == selected);
    try h.perform(.close);
    try m.deinit(io);
    h.resident = null;
    h.resident = try app.resident_state.Model.init(a, io, &h.workspace, h.id);
    try h.controller.?.attachResident(&h.resident.?);
    try t.expectEqual(.full_span, h.resident.?.streamed_fill_mode);
    try t.expectEqual(.resident_v1, h.resident.?.snapshot_profile);
}

test "streamed fill selector refuses queued active stopped retained and failed cleanup owners" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectStateName("idle");
    try h.press(.open);
    try t.expectError(error.OperationPending, h.press(.streamed_fills));
    try h.controller.?.runRequested(io, .{});
    const m = &h.resident.?;
    const session = m.session.?;
    try t.expect(m.pending());
    try t.expectError(error.OperationPending, h.perform(.streamed_fills));
    try t.expectError(error.StreamedFillConfigLocked, m.operate(io, .streamed_fills));
    try h.settle();
    try t.expectError(error.StreamedFillConfigLocked, h.perform(.streamed_fills));
    try h.perform(.capture);
    try t.expectError(error.OperationPending, h.perform(.streamed_fills));
    try h.settle();
    try h.perform(.stop);
    try t.expectError(error.OperationPending, h.perform(.streamed_fills));
    try h.settle();
    try t.expect(m.session.? == session and !m.pending());
    try t.expectEqual(.ready, (try session.owner.snapshotV1()).state);
    try t.expectError(error.StreamedFillConfigLocked, h.perform(.streamed_fills));
    const sound = session.provider.loaded.tables.sounds[0].key.id;
    const lease = try session.owner.acquireSoundV1(session.bank.?, sound);
    var released = false;
    defer if (!released) lease.release();
    try t.expectError(error.DrainPending, h.perform(.close));
    try t.expect(m.phase == .closing and m.session.? == session);
    try t.expectError(error.StreamedFillConfigLocked, m.operate(io, .streamed_fills));
    try t.expectError(error.OperationPending, h.perform(.streamed_fills));
    try t.expectEqual(.full_span, m.streamed_fill_mode);
    lease.release();
    released = true;
    try h.perform(.close);
    try h.perform(.streamed_fills);
    try t.expectEqual(.rolling_high_watermark, m.streamed_fill_mode);
}

// Reuse an ordinary authored multi-stem route and the unchanged long CC0 WAV.
// Only source text changes before the app's real Validate/compiler pipeline.
fn longFillHarness(root: std.Io.Dir) !*Harness {
    const fills = @import("sme-runtime-resident-fills-fixture");
    var source = try fills.sourceText(a, .{ .fills = 1, .sync = .authored_exit_cue });
    defer a.free(source);
    const changes = [_][2][]const u8{
        .{ "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"" },
        .{ "source=\"mono.wav\"", "source=\"audio/private-recording.wav\"" },
        .{ "storage=\"resident\"", "storage=\"streaming\"" },
        .{ "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}" },
        .{ "tick=480", "tick=5760" },
        .{ "\nend_tick=5760\n", "\nend_tick=38400\n" },
        .{ "layers={first=", "loop_end=28800\nlayers={first=" },
    };
    for (changes) |change| {
        try t.expect(std.mem.indexOf(u8, source, change[0]) != null);
        const replaced = try std.mem.replaceOwned(u8, a, source, change[0], change[1]);
        a.free(source);
        source = replaced;
    }
    const h = try Harness.createSource(root, source);
    errdefer h.deinit();
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = @import("sme-planner-compiler-fixture").meter_wav });
    return h;
}

test "app long Opus fill needs explicit rolling and snapshot choices then executes real streamed PCM and drains" {
    const fills = @import("sme-runtime-resident-fills-fixture");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try longFillHarness(tmp.dir);
    defer h.deinit();
    try h.validate();
    _ = try h.selectStateName("source-state");
    const m = &h.resident.?;
    // Rolling changes no snapshot profile and performs no storage conversion.
    try h.perform(.streamed_fills);
    try t.expectError(error.UnsupportedResidentProfile, h.perform(.open));
    try t.expect(m.session == null and m.snapshot_profile == .resident_v1);
    try h.perform(.streamed_fills);
    try h.perform(.profile);
    try t.expectEqual(.full_span, m.streamed_fill_mode);
    try t.expectError(error.LoadFailed, h.perform(.open));
    try t.expectEqual(.unsupported_capability, m.failure_reason.?);
    try t.expectEqual(@as(usize, 0), m.session.?.provider.counts.opened);
    try t.expectEqual(@as(usize, 0), m.session.?.provider.counts.read_attempts);
    try h.perform(.close);
    try h.perform(.streamed_fills);
    try h.perform(.open);
    try h.settle();
    const session = m.session.?;
    try t.expectEqual(.rolling_high_watermark, session.owner.config_v1.streamed_fill_mode);
    try t.expectEqual(.stream_direct_v1, session.owner.config_v1.snapshot_profile);
    try t.expectEqual(.release_profile, session.owner.config_v1.streaming_reservation);
    try t.expect(session.provider.counts.opened > 0 and session.provider.counts.read_attempts > 0);
    try t.expectEqual(.ogg_opus, session.provider.loaded.tables.codecs[session.provider.loaded.tables.sounds[0].codec].kind);
    try t.expectEqual(@as(u64, 192000), session.provider.loaded.tables.sounds[0].frames);
    while (try session.owner.pollPhaseReceiptV1() != null) {}
    _ = try h.selectStateName("target-state");
    try h.perform(.set_state);
    const ticket = m.phase.changing;
    var first_fill: ?resident_music.PhaseReceipt = null;
    var first_reads: usize = 0;
    var wrapped_pcm = false;
    var capture_refused = false;
    for (0..512) |_| {
        if (!m.pending()) break;
        try h.controller.?.tickResident();
        while (try session.owner.pollPhaseReceiptV1()) |receipt| {
            try t.expectEqual(.executed, receipt.outcome);
            if (first_fill == null) {
                first_fill = receipt;
                first_reads = session.provider.counts.read_attempts;
            }
        }
        if (first_fill) |phase| {
            if (session.renderer.renderFrame() > phase.effective_frame + 8192 and m.pending()) {
                try t.expect(m.last_pcm_peak > 0.001);
                try t.expect(session.provider.counts.read_attempts > first_reads);
                wrapped_pcm = true;
                if (!capture_refused) {
                    try t.expectError(error.OperationPending, h.perform(.capture));
                    try t.expectError(error.UnsupportedCapability, session.owner.captureStateV1(session.bank.?));
                    try t.expect(m.selected == null);
                    capture_refused = true;
                }
            }
        }
        try t.expectEqual(@as(u64, 0), (try session.owner.snapshotV1()).stream_fault_count);
    }
    try t.expect(!m.pending() and wrapped_pcm and capture_refused);
    const terminal = m.request_terminal.?;
    try t.expectEqual(ticket, terminal.ticket);
    try t.expect(terminal.event.terminal == .executed);
    try t.expectEqual(first_fill.?.effective_frame + 28800, terminal.event.terminal.executed.effective_frame);
    try t.expectEqual(fills.state_target, (try session.owner.snapshotV1()).committed_state);
    try t.expect(m.last_pcm_peak > 0.001);
    try expectRequestCreditsReturned(h);
    try h.perform(.close);
    try expectStreamClosed(h);
}
