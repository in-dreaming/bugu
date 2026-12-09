//! Actual shared compiler + finite V1 runtime consumers. Synthetic UI events do
//! not qualify native window, IME, device, replay, observer or whole-bank review.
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
    fn create(root: std.Io.Dir, streaming: bool) !*Harness {
        var source = try fixture.source(a, if (streaming) 1 else 9600, 1, "mono", 4);
        defer a.free(source);
        if (streaming) {
            const declared = try std.mem.replaceOwned(u8, a, source, "\"multichannel\"]", "\"multichannel\",\"streaming\"]");
            a.free(source);
            source = declared;
        }
        try root.createDir(io, "audio", .default_dir);
        try root.createDir(io, "markers", .default_dir);
        try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
        try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
        const self = try a.create(Harness);
        self.* = .{ .workspace = work.Workspace.init(a), .inspector = app.inspector.Model.init(a), .preview = app.preview.Model.init(a) };
        errdefer self.deinit();
        self.id = try self.workspace.open(io, root, .{});
        self.controller = try a.create(app.Controller);
        self.controller.?.* = try app.Controller.init(&self.workspace, self.id, 7, 960, 640);
        try self.controller.?.attachInspector(&self.inspector);
        try self.controller.?.attachPreview(&self.preview);
        self.controller.?.dispatcher.window_focused = true;
        self.controller.?.focusSource();
        try self.controller.?.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        self.preview.frame_count = 2048;
        return self;
    }
    fn deinit(self: *Harness) void {
        // Remove only this test's explicit public provider fault so real cleanup
        // can finish even if an assertion exits before its normal retry step.
        if (self.preview.owner.failure.retained_session) |retained| {
            retained.provider.fault.fail_close = false;
            self.preview.retryCleanup() catch @panic("real preview cleanup did not complete");
        }
        self.preview.deinit() catch @panic("retained preview owner");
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
    fn retainedFailure(self: *Harness) !void {
        try self.validate();
        const state = try self.selectState();
        const product = if (self.inspector.product) |*value| value else unreachable;
        try std.testing.expectError(error.SourceCloseFailed, self.preview.render(try self.document(), product, state, .{ .frame_count = 2048, .source_fault = .{ .fail_close = true } }));
        try std.testing.expect(self.preview.cleanupPending());
    }
};

test "actual pointer Render consumes retained shared compiler product and real V1 PCM tickets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectState();
    const doc = try h.document();
    const revision = doc.revision;
    try h.click(7, h.controller.?.layout.preview_buttons[0]);
    try std.testing.expect(h.controller.?.requested != null);
    try h.controller.?.runRequested(io, .{});
    const product = if (h.inspector.product) |*value| value else unreachable;
    const result = try h.preview.owner.result(doc, product);
    var peak: f32 = 0;
    for (result.capture.pcm) |sample| peak = @max(peak, @abs(sample));
    try std.testing.expect(peak > 0.001);
    try std.testing.expectEqual(@as(usize, 1), result.capture.submissions.len);
    try std.testing.expect(result.capture.receipts.len >= 2);
    try std.testing.expectEqualDeep(result.capture.submissions[0].ticket, result.capture.receipts[0].ticket);
    try std.testing.expect(!result.complete_recording and !result.replay_verified);
    try std.testing.expect(!h.preview.cleanupPending());
    try std.testing.expectEqual(revision, doc.revision);
    var label: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Offline V1: finite, render-only", try h.preview.row(doc, product, 0, &label));
}

test "queued preview rejects a later source revision before entering the renderer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    _ = try h.selectState();
    try h.click(7, h.controller.?.layout.preview_buttons[0]);
    const doc = try h.document();
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# new revision\n" });
    defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    try std.testing.expectError(error.StaleRevision, h.controller.?.runRequested(io, .{}));
    try std.testing.expect(h.preview.owner.identity == null and h.preview.owner.product == null);
}

test "retained close failure survives source and inspector replacement and blocks dirty discard" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    var recovery = try app.recovery_coordinator.Model.init(a, io, &h.workspace, h.id, 0, 10);
    defer recovery.deinit();
    try h.controller.?.attachRecovery(&recovery);
    try h.retainedFailure();
    const retained = h.preview.owner.failure.retained_session.?;
    const identity = h.preview.owner.identity.?;
    const doc = try h.document();
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# revision while cleanup pending\n" });
    defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    if (h.inspector.product) |*product| product.deinit();
    h.inspector.product = null;
    h.inspector.refresh(doc);
    try recovery.tick(10);
    try std.testing.expect(recovery.autosave.?.payload_present);
    try std.testing.expectError(error.PreviewCleanupPending, h.preview.deinit());
    try std.testing.expectError(error.PreviewCleanupPending, h.preview.discard());
    try h.controller.?.action(.close);
    try std.testing.expect(h.controller.?.modal_close);
    try std.testing.expectError(error.SourceCloseFailed, h.controller.?.action(.discard_close));
    try std.testing.expect(!h.controller.?.quit_requested);
    var preserved = try app.recovery.read(a, io, tmp.dir, &recovery.autosave.?.name);
    defer preserved.deinit();
    try std.testing.expectEqualStrings(changed, preserved.source);
    try std.testing.expectEqual(retained, h.preview.owner.failure.retained_session.?);
    try std.testing.expectEqualDeep(identity, h.preview.owner.identity.?);
    try std.testing.expect(h.preview.owner.compiled_bytes.?.len > 0);
    retained.provider.fault.fail_close = false;
    try h.controller.?.action(.discard_close);
    try std.testing.expect(h.controller.?.quit_requested and !h.preview.cleanupPending());
    try std.testing.expect(!recovery.autosave.?.payload_present);
    try std.testing.expectError(error.FileNotFound, recovery.autosave.?.session.statFile(io, "draft.sme-recovery", .{}));
    try std.testing.expectEqual(error.SourceCloseFailed, h.preview.owner.failure.first_error.?);
    try std.testing.expectEqualStrings(changed, doc.source());
}

test "faulted input retains unsafe edit block but matching-window cleanup button can close owner" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    try h.retainedFailure();
    const doc = try h.document();
    const revision = doc.revision;
    _ = h.controller.?.dispatcher.inputFault();
    h.preview.owner.failure.retained_session.?.provider.fault.fail_close = false;
    try h.click(8, h.controller.?.layout.preview_buttons[1]);
    try std.testing.expect(h.preview.cleanupPending());
    try std.testing.expectError(error.CompositionActive, h.controller.?.action(.save));
    try h.click(7, h.controller.?.layout.preview_buttons[1]);
    try std.testing.expect(!h.preview.cleanupPending());
    try std.testing.expect(h.controller.?.dispatcher.faulted);
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(!h.controller.?.quit_requested);
}

test "render selection refuses non-state source records without inventing a default request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    const parsed = if (h.inspector.parsed) |*value| value else unreachable;
    for (parsed.sourceAST().authors, 0..) |author, index| {
        if (author.table != .states) {
            h.inspector.selected = index;
            break;
        }
    }
    try std.testing.expectError(error.SelectStateForPreview, h.controller.?.action(.preview_render));
    try std.testing.expect(h.controller.?.requested == null and h.preview.owner.identity == null);
}

test "real compiler artifact identity is checked and completed result becomes stale after edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.validate();
    const state = try h.selectState();
    const doc = try h.document();
    const product = if (h.inspector.product) |*value| value else unreachable;
    product.receipt.artifact_hash[0] ^= 1;
    try std.testing.expectError(error.CompiledIdentityMismatch, h.preview.render(doc, product, state, .{ .frame_count = 2048 }));
    try std.testing.expect(h.preview.owner.identity == null);
    product.receipt.artifact_hash[0] ^= 1;
    try h.preview.render(doc, product, state, .{ .frame_count = 2048 });
    const hash = (try h.preview.owner.result(doc, product)).capture.pcmHash();
    const changed = try std.mem.concat(a, u8, &.{ doc.source(), "\n# after render\n" });
    defer a.free(changed);
    _ = try doc.replace(doc.revision, changed);
    try std.testing.expectError(error.StaleRevision, h.preview.owner.result(doc, product));
    try std.testing.expectEqualDeep(hash, h.preview.owner.product.?.capture.pcmHash());
    try h.preview.discard();
    try std.testing.expect(h.preview.owner.product == null and h.preview.owner.compiled_bytes == null);
}
