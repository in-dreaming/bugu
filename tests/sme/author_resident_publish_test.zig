//! Ordinary author project -> Controller Publish/Rollback -> real offline PCM.
//! This headless bounded resident consumer does not qualify streaming reload,
//! device/SDL/UI presentation, complete recording/replay or full runtime v1.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const resident = app.resident_state;
const music = resident.music;
const runtime = resident.runtime;
const a = std.testing.allocator;
const io = std.testing.io;
const t = std.testing;
const Pcm = [runtime.quantum_frames * 2]f32;

fn sourceText() ![]u8 {
    var text = try fixture.source(a, 9600, 1, "mono", 4);
    errdefer a.free(text);
    // One exact 2400-frame bar and a matching looping tempo. The ordinary media
    // producer supplies the segment's full-span loop, rather than a patched bank.
    for ([_][2][]const u8{
        .{ "ppq=960\n", "ppq=960\nloop_present=true\nloop_start_tick=0\nloop_end_tick=480\n" },
        .{ "end_tick=800", "end_tick=480" },
        .{ "start_milli_bpm=1000000", "start_milli_bpm=600000" },
        .{ "end_milli_bpm=1000000", "end_milli_bpm=600000\nnumerator=1\ndenominator=8" },
        .{ "tick=800", "tick=480" },
    }) |change| {
        const next = try std.mem.replaceOwned(u8, a, text, change[0], change[1]);
        a.free(text);
        text = next;
    }
    return text;
}

fn writeProject(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const text = try sourceText();
    defer a.free(text);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.mono });
    const half = try a.dupe(u8, media.mono);
    defer a.free(half);
    // The existing original CC0 fixture is ordinary PCM16 with a 44-byte header.
    // Scale source bytes before the real importer/quality/compiler pipeline.
    try t.expectEqualStrings("data", half[36..40]);
    var offset: usize = 44;
    while (offset + 2 <= half.len) : (offset += 2) {
        const sample = std.mem.readInt(i16, half[offset..][0..2], .little);
        std.mem.writeInt(i16, half[offset..][0..2], @divTrunc(sample, 2), .little);
    }
    try root.writeFile(io, .{ .sub_path = "audio/half.wav", .data = half });
}

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    model: ?resident.Model = null,
    controller: ?*app.Controller = null,
    id: u64 = 0,

    fn create(root: std.Io.Dir) !*Harness {
        try writeProject(root);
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
        self.model = try resident.Model.init(a, io, &self.workspace, self.id);
        try controller.attachResident(&self.model.?);
        controller.dispatcher.window_focused = true;
        controller.focusSource();
        try controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        return self;
    }

    fn deinit(self: *Harness) void {
        if (self.model) |*model| {
            model.close() catch @panic("publish test resident cleanup retained an owner");
            model.deinit(io) catch @panic("publish test resident owner is still live");
        }
        self.inspector.deinit();
        if (self.controller) |controller| a.destroy(controller);
        self.workspace.deinit();
        a.destroy(self);
    }

    fn document(self: *Harness) !*work.Document {
        return self.workspace.get(self.id);
    }

    fn perform(self: *Harness, action: app.controller.Action) !void {
        try self.controller.?.action(action);
        try self.controller.?.runRequested(io, .{});
    }

    fn validate(self: *Harness) !void {
        try self.perform(.validate);
        const doc = try self.document();
        if (doc.validation == .failed) return doc.validation.failed.cause;
        try t.expect(self.inspector.product != null);
        try t.expect(self.inspector.product.?.current(doc));
    }

    fn panel(self: *Harness) !void {
        for (0..4) |_| {
            if (self.inspector.page == .resident) return;
            try self.controller.?.action(.inspect_page);
        }
        return error.ResidentPanelUnavailable;
    }

    fn settle(self: *Harness) !void {
        for (0..128) |_| {
            if (!self.model.?.pending()) return;
            try self.controller.?.tickResident();
        }
        return error.TestResidentPending;
    }

    fn open(self: *Harness) !void {
        try self.validate();
        try t.expect(self.inspector.selectRecord(try self.document(), .{ .table = .states, .id = "idle" }));
        try self.panel();
        try self.perform(.resident_open);
        try self.settle();
        const model = &self.model.?;
        try t.expect(model.phase == .idle);
        const catalog = model.session.?.provider.loaded;
        try t.expectEqual(@as(usize, 1), catalog.tables.states.len);
        try t.expectEqual(@as(usize, 1), catalog.tables.segments.len);
        try t.expectEqual(@as(usize, 1), catalog.tables.layers.len);
        try t.expectEqual(@as(usize, 0), model.session.?.provider.stream_count);
        try t.expectEqual(.resident, catalog.tables.sounds[0].storage);
        try t.expectEqual(@as(u64, 2400), catalog.tables.segments[0].loop_end);
        try t.expectEqual(@as(u64, 0), catalog.tables.segments[0].loop_start);
        try t.expectEqual(.playing, (try model.session.?.owner.snapshotV1()).state);
    }

    fn replace(self: *Harness, old: []const u8, new: []const u8) !void {
        const doc = try self.document();
        try t.expect(std.mem.indexOf(u8, doc.source(), old) != null);
        const changed = try std.mem.replaceOwned(u8, a, doc.source(), old, new);
        defer a.free(changed);
        _ = try doc.replace(doc.revision, changed);
        self.controller.?.revision = doc.revision;
        try self.controller.?.buffer.set(doc.source());
    }
};

const Quantum = struct { frame: u64, actual: Pcm, baseline: Pcm };
const Trace = struct {
    quanta: []Quantum,
    count: usize = 0,
    fn deinit(self: *Trace) void {
        a.free(self.quanta);
    }
};

// This second owner never reloads. Its actual PCM is an independently retained
// uninterrupted A timeline; neither candidate tables nor receipts supply PCM.
fn collectPending(h: *Harness, baseline: *Harness) !Trace {
    var trace: Trace = .{ .quanta = try a.alloc(Quantum, 128) };
    errdefer trace.deinit();
    const model = &h.model.?;
    const reference = &baseline.model.?;
    for (0..128) |_| {
        if (!model.pending()) return trace;
        const before = model.session.?.renderer.renderFrame();
        try h.controller.?.tickResident();
        const after = model.session.?.renderer.renderFrame();
        if (before == after) continue;
        try t.expectEqual(before + runtime.quantum_frames, after);
        while (reference.session.?.renderer.renderFrame() < after) try baseline.perform(.resident_step);
        try t.expectEqual(after, reference.session.?.renderer.renderFrame());
        try t.expectEqual(model.last_pcm_start_frame.?, reference.last_pcm_start_frame.?);
        trace.quanta[trace.count] = .{ .frame = model.last_pcm_start_frame.?, .actual = model.last_pcm, .baseline = reference.last_pcm };
        trace.count += 1;
    }
    return error.TestResidentPending;
}

fn expectPcmSwitch(trace: *const Trace, frame: u64, before_scale: f32, after_scale: f32) !void {
    var before_samples: usize = 0;
    var after_samples: usize = 0;
    var peak: f32 = 0;
    for (trace.quanta[0..trace.count]) |quantum| {
        for (quantum.actual, quantum.baseline, 0..) |actual, baseline, sample| {
            const before = quantum.frame + sample / 2 < frame;
            if (before) before_samples += 1 else after_samples += 1;
            peak = @max(peak, @abs(baseline));
            // Source PCM16 integer division introduces at most half one LSB.
            try t.expectApproxEqAbs(baseline * (if (before) before_scale else after_scale), actual, 0.0001);
        }
    }
    try t.expect(before_samples > 0 and after_samples > 0);
    try t.expect(peak > 0.001);
}

fn expectSettled(h: *Harness) !void {
    const model = &h.model.?;
    try t.expect(!model.pending());
    const owner = model.session.?.owner;
    const status = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), status.queued_requests);
    try t.expectEqual(@as(u32, 0), status.in_flight_requests);
    try t.expectEqual(@as(u32, 0), status.resident_reload_transactions);
    const capacity: music.MusicRuntimeCapacityV1 = .{};
    try t.expectEqual(@as(u32, capacity.receipt_slots), owner.ingress.credits.load(.acquire));
}

fn activation(h: *Harness, previous: music.MusicBankRefV1) !music.PhaseReceipt {
    const model = &h.model.?;
    const poll = model.last_reload orelse return error.MissingReloadResult;
    try t.expect(poll == .activated);
    const accepted = model.reload_accepted orelse return error.MissingAcceptedReceipt;
    const terminal = model.reload_terminal orelse return error.MissingTerminalReceipt;
    try t.expect(accepted.event == .accepted and terminal.event == .terminal);
    try t.expect(terminal.event.terminal == .executed);
    try t.expectEqual(accepted.ticket, terminal.ticket);
    try t.expectEqual(previous, accepted.ticket.bank);
    try t.expectEqual(previous.asset_generation, poll.activated.previous_generation);
    try t.expectEqual(poll.activated.phase, terminal.event.terminal.executed);
    try t.expectEqual(poll.activated.bank, model.session.?.bank.?);
    try t.expect(poll.activated.bank.asset_generation > previous.asset_generation);
    const snapshot = try model.session.?.owner.snapshotV1();
    try t.expectEqual(poll.activated.bank, snapshot.bank.?);
    try t.expectEqualSlices(u8, &poll.activated.content_hash, &snapshot.bank_content_hash);
    try t.expectEqual(poll.activated.bank.asset_generation, poll.activated.phase.token.asset_generation.value());
    try expectSettled(h);
    return poll.activated.phase;
}

fn expectClosed(h: *Harness) !void {
    const model = &h.model.?;
    try h.perform(.resident_close);
    try t.expect(model.session == null and model.compiled_bytes == null and !model.pending());
    const report = model.last_close orelse return error.MissingCloseReport;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqual(@as(usize, 0), report.provider.live);
    try t.expectEqual(report.provider.opened, report.provider.closed);
}

test "author Controller publishes real resident A B and rolls back fresh A with exact receipts and PCM" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var baseline_tmp = t.tmpDir(.{});
    defer baseline_tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const baseline = try Harness.create(baseline_tmp.dir);
    defer baseline.deinit();
    try h.open();
    try baseline.open();
    const model = &h.model.?;
    const session = model.session.?;
    const control = session.control;
    const renderer = session.renderer;
    const initial = session.bank.?;
    const before = try session.owner.snapshotV1();
    try t.expectEqual(renderer.renderFrame(), baseline.model.?.session.?.renderer.renderFrame());

    try h.replace("audio/private-recording.wav", "audio/half.wav");
    try h.validate();
    const doc = try h.document();
    const draft = try a.dupe(u8, doc.source());
    defer a.free(draft);
    const draft_revision = doc.revision;
    const candidate_hash = h.inspector.product.?.product.report().content_hash.?;
    try t.expect(!std.mem.eql(u8, &before.bank_content_hash, &candidate_hash));
    try t.expectEqual(initial, session.bank.?);
    try h.perform(.resident_publish);
    try t.expect(model.pending());
    try t.expectEqual(initial, session.bank.?);
    try t.expectEqual(before.transport_epoch, (try session.owner.snapshotV1()).transport_epoch);
    try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
    var published = try collectPending(h, baseline);
    defer published.deinit();
    const publication = try activation(h, initial);
    try expectPcmSwitch(&published, publication.effective_frame, 1, 0.5);
    try t.expectEqualSlices(u8, &candidate_hash, &(try session.owner.snapshotV1()).bank_content_hash);
    try t.expectEqual(before.transport_epoch + 1, (try session.owner.snapshotV1()).transport_epoch);
    try t.expect(model.session.? == session and session.control == control and session.renderer == renderer);

    const b = session.bank.?;
    try t.expectEqual(initial.asset_generation, try model.rollbackTarget());
    var retained: [4]music.MusicRetainedGenerationV1 = undefined;
    const retained_count = try session.owner.retainedGenerationsV1(&retained);
    var found_original = false;
    for (retained[0..retained_count]) |value| {
        if (value.generation != initial.asset_generation) continue;
        try t.expect(!value.active);
        try t.expectEqualSlices(u8, &before.bank_content_hash, &value.content_hash);
        found_original = true;
    }
    try t.expect(found_original);
    try h.perform(.resident_rollback);
    try t.expect(model.pending());
    try t.expectEqual(b, session.bank.?);
    var rolled_back = try collectPending(h, baseline);
    defer rolled_back.deinit();
    const rollback = try activation(h, b);
    try expectPcmSwitch(&rolled_back, rollback.effective_frame, 0.5, 1);
    const after = try session.owner.snapshotV1();
    try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
    try t.expectEqual(before.transport_epoch + 2, after.transport_epoch);
    try t.expectEqual(doc.revision, draft_revision);
    try t.expectEqualSlices(u8, draft, doc.source());
    try t.expect(model.session.? == session and session.control == control and session.renderer == renderer);
    try expectClosed(h);
    try expectClosed(baseline);
}

fn writeScaled(root: std.Io.Dir, path: []const u8, divisor: i16) !void {
    const bytes = try a.dupe(u8, media.mono);
    defer a.free(bytes);
    var offset: usize = 44;
    while (offset + 2 <= bytes.len) : (offset += 2) {
        const sample = std.mem.readInt(i16, bytes[offset..][0..2], .little);
        std.mem.writeInt(i16, bytes[offset..][0..2], @divTrunc(sample, divisor), .little);
    }
    try root.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn expectPcmScale(trace: *const Trace, scale: f32) !void {
    var peak: f32 = 0;
    try t.expect(trace.count > 0);
    for (trace.quanta[0..trace.count]) |quantum| {
        for (quantum.actual, quantum.baseline) |actual, baseline| {
            peak = @max(peak, @abs(baseline));
            try t.expectApproxEqAbs(baseline * scale, actual, 0.0001);
        }
    }
    try t.expect(peak > 0.001);
}

test "author same-content Publish has real unchanged receipts and progressing uninterrupted PCM" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var reference_tmp = t.tmpDir(.{});
    defer reference_tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const reference = try Harness.create(reference_tmp.dir);
    defer reference.deinit();
    try h.open();
    try reference.open();
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const group = session.owner.active_group.?;
    var inventory: [4]music.MusicRetainedGenerationV1 = undefined;
    const retained_count = try session.owner.retainedGenerationsV1(&inventory);
    try h.perform(.resident_publish);
    var trace = try collectPending(h, reference);
    defer trace.deinit();
    try expectPcmScale(&trace, 1);
    const result = model.last_reload orelse return error.MissingReloadResult;
    try t.expect(result == .unchanged);
    try t.expect(model.reload_accepted.?.event == .accepted);
    try t.expect(model.reload_terminal.?.event.terminal == .unchanged);
    try t.expectEqual(model.reload_accepted.?.ticket, model.reload_terminal.?.ticket);
    const after = try session.owner.snapshotV1();
    try t.expectEqual(before.bank, after.bank);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
    try t.expect(after.render_frame > before.render_frame);
    try t.expectEqual(group, session.owner.active_group.?);
    try t.expectEqual(retained_count, try session.owner.retainedGenerationsV1(&inventory));
    try expectSettled(h);
    // The no-op returned every real transaction credit; a later publish works.
    try h.replace("audio/private-recording.wav", "audio/half.wav");
    try h.validate();
    try h.perform(.resident_publish);
    try h.settle();
    _ = try activation(h, before.bank.?);
    try expectClosed(h);
    try expectClosed(reference);
}

test "author queued Publish rejects a newer draft or genuine same-revision rebuilt artifact" {
    for ([_]bool{ false, true }) |artifact_change| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        try h.replace("audio/private-recording.wav", "audio/half.wav");
        try h.validate();
        const model = &h.model.?;
        const owner = model.session.?.owner;
        const before = try owner.snapshotV1();
        const next_ticket = owner.ingress.next_ticket.load(.acquire);
        try h.controller.?.action(.resident_publish);
        if (artifact_change) {
            const queued_hash = h.inspector.product.?.receipt.artifact_hash;
            // An ordinary recompilation of externally changed media can replace
            // the product without changing the source document revision.
            try writeScaled(tmp.dir, "audio/half.wav", 4);
            const doc = try h.document();
            var request = try h.workspace.begin(h.id, doc.revision, .validate);
            defer request.deinit();
            try request.runForInspection(io, .{});
            _ = try h.workspace.finish(&request);
            try h.inspector.adopt(&request, doc);
            try t.expect(!std.mem.eql(u8, &queued_hash, &h.inspector.product.?.receipt.artifact_hash));
            try t.expectError(error.CompiledIdentityMismatch, h.controller.?.runRequested(io, .{}));
        } else {
            try h.replace("private production note", "newer draft after Publish click");
            try t.expectError(error.StaleRevision, h.controller.?.runRequested(io, .{}));
        }
        try t.expect(h.controller.?.requested == null and !model.pending());
        try t.expectEqual(next_ticket, owner.ingress.next_ticket.load(.acquire));
        const after = try owner.snapshotV1();
        try t.expectEqual(before.bank, after.bank);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
        try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
        try expectSettled(h);
        try h.perform(.resident_step);
        try t.expect(model.last_pcm_peak > 0.001);
        try expectClosed(h);
    }
}

test "author streaming candidate refuses before admission and leaves resident ownership audible" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
    const provider_counts = session.provider.counts;
    try h.replace("resident_limit_bytes=9600", "resident_limit_bytes=1");
    try h.replace("\"multichannel\"]", "\"multichannel\",\"streaming\"]");
    try h.validate();
    try t.expectEqual(.streaming, h.inspector.product.?.product.report().tables.sounds[0].storage);
    try t.expectError(error.UnsupportedResidentPublish, h.perform(.resident_publish));
    try t.expect(model.session.? == session and !model.pending());
    try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(provider_counts, session.provider.counts);
    try t.expectEqual(@as(usize, 0), session.provider.stream_count);
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqualSlices(u8, &before.bank_content_hash, &(try session.owner.snapshotV1()).bank_content_hash);
    try expectSettled(h);
    try h.perform(.resident_step);
    try t.expect(model.last_pcm_peak > 0.001);
    try expectClosed(h);
}

test "author admitted B owns its artifact while Validate C advances draft and later C rollback uses real B" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var reference_tmp = t.tmpDir(.{});
    defer reference_tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const reference = try Harness.create(reference_tmp.dir);
    defer reference.deinit();
    try h.open();
    try reference.open();
    const model = &h.model.?;
    const session = model.session.?;
    const a_bank = session.bank.?;
    try h.replace("audio/private-recording.wav", "audio/half.wav");
    try h.validate();
    const b_hash = h.inspector.product.?.product.report().content_hash.?;
    const b_revision = (try h.document()).revision;
    try h.perform(.resident_publish);
    try t.expect(model.pending());
    try writeScaled(tmp.dir, "audio/quarter.wav", 4);
    try h.replace("audio/half.wav", "audio/quarter.wav");
    try h.validate();
    const c_hash = h.inspector.product.?.product.report().content_hash.?;
    const c_revision = (try h.document()).revision;
    try t.expect(!std.mem.eql(u8, &b_hash, &c_hash));
    try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
    try t.expectError(error.OperationPending, h.controller.?.action(.resident_rollback));
    var b_trace = try collectPending(h, reference);
    defer b_trace.deinit();
    const b_phase = try activation(h, a_bank);
    try expectPcmSwitch(&b_trace, b_phase.effective_frame, 1, 0.5);
    try t.expectEqualSlices(u8, &b_hash, &(try session.owner.snapshotV1()).bank_content_hash);
    try t.expectEqual(b_revision, model.identity.?.revision);
    try t.expectEqual(c_revision, (try h.document()).revision);
    try t.expect(!try model.draftMatchesActive());

    const b_bank = session.bank.?;
    try h.perform(.resident_publish);
    var c_trace = try collectPending(h, reference);
    defer c_trace.deinit();
    const c_phase = try activation(h, b_bank);
    try expectPcmSwitch(&c_trace, c_phase.effective_frame, 0.5, 0.25);
    try t.expectEqualSlices(u8, &c_hash, &(try model.activeCatalog()).content_hash);
    try t.expectEqual(c_revision, model.identity.?.revision);
    try t.expectEqual(b_bank.asset_generation, try model.rollbackTarget());

    const c_bank = session.bank.?;
    try h.perform(.resident_rollback);
    var rollback_trace = try collectPending(h, reference);
    defer rollback_trace.deinit();
    const rollback_phase = try activation(h, c_bank);
    try expectPcmSwitch(&rollback_trace, rollback_phase.effective_frame, 0.25, 0.5);
    try t.expectEqualSlices(u8, &b_hash, &(try model.activeCatalog()).content_hash);
    try t.expectEqual(b_revision, model.identity.?.revision);
    try t.expectEqual(c_revision, (try h.document()).revision);
    try t.expect(!try model.draftMatchesActive());
    try expectClosed(h);
    try expectClosed(reference);
}

test "author Cancel before Worker or after preparation drains real terminal and permits another Publish" {
    for ([_]bool{ false, true }) |prepare_first| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        const model = &h.model.?;
        const session = model.session.?;
        const before = try session.owner.snapshotV1();
        try h.replace("audio/private-recording.wav", "audio/half.wav");
        try h.validate();
        try h.perform(.resident_publish);
        const ticket = model.phase.publishing;
        if (prepare_first) {
            try h.controller.?.tickResident();
            try t.expect(model.pending() and session.owner.live_reload.?.lower != null);
            try t.expectEqual(before.bank, (try session.owner.snapshotV1()).bank);
        }
        try t.expectError(error.OperationPending, h.perform(.resident_stop));
        try h.perform(.resident_cancel);
        try h.settle();
        try t.expect(model.last_reload.? == .failed and model.last_reload.?.failed == .cancelled);
        try t.expectEqual(ticket, model.reload_accepted.?.ticket);
        try t.expectEqual(ticket, model.reload_terminal.?.ticket);
        try t.expect(model.reload_accepted.?.event == .accepted);
        try t.expectEqual(.cancelled, model.reload_terminal.?.event.terminal.rejected);
        try t.expectEqual(before.bank, session.bank);
        try t.expectEqual(before.transport_epoch, (try session.owner.snapshotV1()).transport_epoch);
        try expectSettled(h);
        try h.perform(.resident_step);
        try t.expect(model.last_pcm_peak > 0.001);
        try h.perform(.resident_publish);
        try h.settle();
        _ = try activation(h, before.bank.?);
        try expectClosed(h);
    }
}

test "author Close during queued or prepared Publish retains same owner until actual reader release" {
    for ([_]bool{ false, true }) |prepare_first| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        const model = &h.model.?;
        const session = model.session.?;
        const reader = session.control.acquireSnapshot();
        var released = false;
        defer if (!released) reader.release();
        try h.replace("audio/private-recording.wav", "audio/half.wav");
        try h.validate();
        try h.perform(.resident_publish);
        if (prepare_first) {
            try h.controller.?.tickResident();
            try t.expect(model.pending());
        }
        try t.expectError(error.DrainPending, h.perform(.resident_close));
        try t.expect(model.session.? == session and model.compiled_bytes != null);
        try t.expect(model.last_close == null and model.pending());
        try t.expectError(error.ResidentCleanupPending, model.deinit(io));
        reader.release();
        released = true;
        try expectClosed(h);
    }
}

test "author first Publish host allocation failures preserve old audio then retry and release all records" {
    // Only Model-owned initial active/candidate catalogs and identity maps use
    // this injected allocator. Runtime Worker/preparation OOM is not covered.
    var reference_tmp = t.tmpDir(.{});
    defer reference_tmp.cleanup();
    const reference = try Harness.create(reference_tmp.dir);
    defer reference.deinit();
    try reference.open();
    try reference.perform(.resident_step);
    const expected_frame = reference.model.?.last_pcm_start_frame.?;
    const expected_pcm = reference.model.?.last_pcm;
    var failures: usize = 0;
    var succeeded = false;
    for (0..256) |failure_index| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        try h.replace("audio/private-recording.wav", "audio/half.wav");
        try h.validate();
        const model = &h.model.?;
        const session = model.session.?;
        const owner_allocator = session.owner.allocator;
        const before = try session.owner.snapshotV1();
        const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
        const original_pcm = model.last_pcm;
        const original_frame = session.renderer.renderFrame();
        var before_inventory: [4]music.MusicRetainedGenerationV1 = undefined;
        const before_count = try session.owner.retainedGenerationsV1(&before_inventory);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = failure_index });
        var closed = false;
        // The successful lazy initial/candidate Records retain their creating
        // allocator. Keep it alive through actual activation and final close.
        defer {
            model.allocator = a;
            failing.fail_index = std.math.maxInt(usize);
            if (!closed) model.close() catch @panic("host OOM fixture cleanup retained an owner");
        }
        model.allocator = failing.allocator();
        const admitted = if (h.perform(.resident_publish)) |_| true else |err| blk: {
            model.allocator = a;
            try t.expectEqual(error.OutOfMemory, err);
            try t.expect(failing.has_induced_failure);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try t.expectEqual(failing.allocations, failing.deallocations);
            try t.expect(!model.pending() and h.controller.?.requested == null);
            try t.expect(model.session.? == session);
            try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
            try t.expectEqual(original_frame, session.renderer.renderFrame());
            try t.expectEqualSlices(f32, &original_pcm, &model.last_pcm);
            const after = try session.owner.snapshotV1();
            try t.expectEqual(before.bank, after.bank);
            try t.expectEqual(before.transport_epoch, after.transport_epoch);
            try t.expectEqual(before.committed_state, after.committed_state);
            try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
            var after_inventory: [4]music.MusicRetainedGenerationV1 = undefined;
            const after_count = try session.owner.retainedGenerationsV1(&after_inventory);
            try t.expectEqual(before_count, after_count);
            for (before_inventory[0..before_count], after_inventory[0..after_count]) |old, current| {
                try t.expectEqual(old.generation, current.generation);
                try t.expectEqual(old.active, current.active);
                try t.expectEqualSlices(u8, &old.content_hash, &current.content_hash);
            }
            try expectSettled(h);
            try h.perform(.resident_step);
            try t.expectEqual(expected_frame, model.last_pcm_start_frame.?);
            try t.expectEqualSlices(f32, &expected_pcm, &model.last_pcm);
            try t.expect(model.last_pcm_peak > 0.001);
            failures += 1;
            break :blk false;
        };
        model.allocator = a;
        try t.expectEqual(owner_allocator.ptr, session.owner.allocator.ptr);
        try t.expectEqual(owner_allocator.vtable, session.owner.allocator.vtable);
        // Each failed preparation can retry on the exact original runtime,
        // without close/reopen or losing the validated candidate.
        if (!admitted) try h.perform(.resident_publish);
        try t.expect(model.pending());
        try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
        try h.settle();
        _ = try activation(h, before.bank.?);
        try t.expect(model.session.? == session);
        try expectClosed(h);
        closed = true;
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqual(failing.allocations, failing.deallocations);
        if (admitted) {
            try t.expect(!failing.has_induced_failure);
            succeeded = true;
            break;
        }
    }
    try t.expect(succeeded and failures > 0);
    try expectClosed(reference);
}

fn openStreamedPublishFixture(h: *Harness) !void {
    try h.replace("resident_limit_bytes=9600", "resident_limit_bytes=1");
    try h.replace("\"multichannel\"]", "\"multichannel\",\"streaming\"]");
    try h.validate();
    try t.expect(h.inspector.selectRecord(try h.document(), .{ .table = .states, .id = "idle" }));
    try h.panel();
    try h.perform(.resident_profile);
    try t.expectEqual(.stream_direct_v1, h.model.?.snapshot_profile);
    try h.perform(.resident_open);
    try h.settle();
    const session = h.model.?.session.?;
    try t.expectEqual(.stream_direct_v1, session.owned_config.value.snapshot_profile);
    try t.expectEqual(.integrated, session.owned_config.value.control_driver);
    try t.expectEqual(@as(usize, 1), session.provider.stream_count);
    try t.expectEqual(.streaming, session.provider.loaded.tables.sounds[0].storage);
    try t.expect(session.provider.counts.opened > 0 and session.provider.counts.read_attempts > 0);
    try t.expectEqual(.playing, (try session.owner.snapshotV1()).state);
    try expectSettled(h);
}

test "author publish boundary actual streamed owner refuses Publish and Rollback before admission with audible cleanup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var reference_tmp = t.tmpDir(.{});
    defer reference_tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const reference = try Harness.create(reference_tmp.dir);
    defer reference.deinit();
    try openStreamedPublishFixture(h);
    try openStreamedPublishFixture(reference);
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const group = session.owner.active_group.?;
    const provider_counts = session.provider.counts;
    const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
    const frame = session.renderer.renderFrame();
    const pcm = model.last_pcm;
    // A genuinely resident candidate isolates refusal of the actual streamed
    // session. The authored stream is never silently reloaded as resident PCM.
    try h.replace("resident_limit_bytes=1", "resident_limit_bytes=9600");
    try h.replace("\"multichannel\",\"streaming\"]", "\"multichannel\"]");
    try h.validate();
    try t.expectEqual(.resident, h.inspector.product.?.product.report().tables.sounds[0].storage);
    try t.expectError(error.UnsupportedResidentPublish, h.perform(.resident_publish));
    try t.expectError(error.UnsupportedResidentPublish, h.perform(.resident_rollback));
    try t.expectError(error.UnsupportedResidentPublish, model.rollback(before.bank.?.asset_generation));
    try t.expect(model.session.? == session and !model.pending());
    try t.expect(h.controller.?.requested == null and model.reload == null);
    try t.expect(model.reload_accepted == null and model.reload_terminal == null and model.last_reload == null);
    try t.expect(model.active_slot == null);
    try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(provider_counts, session.provider.counts);
    try t.expectEqual(frame, session.renderer.renderFrame());
    try t.expectEqualSlices(f32, &pcm, &model.last_pcm);
    const after = try session.owner.snapshotV1();
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqual(before.bank, after.bank);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
    try t.expectEqual(group, session.owner.active_group.?);
    try t.expectEqual(@as(usize, 1), session.provider.stream_count);
    try t.expectEqual(.streaming, (try model.activeCatalog()).tables.sounds[0].storage);
    try expectSettled(h);
    for (0..3) |_| {
        try h.perform(.resident_step);
        try reference.perform(.resident_step);
        try t.expectEqual(reference.model.?.last_pcm_start_frame.?, model.last_pcm_start_frame.?);
        try t.expectEqualSlices(f32, &reference.model.?.last_pcm, &model.last_pcm);
        try t.expect(model.last_pcm_peak > 0.001);
    }
    try expectClosed(h);
    try t.expect(model.last_close.?.provider.opened > 0 and model.last_close.?.provider.read_attempts > 0);
    try expectClosed(reference);
}

test "author publish boundary same ID gain topology reaches real reload rejection and preserves old PCM with retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var reference_tmp = t.tmpDir(.{});
    defer reference_tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const reference = try Harness.create(reference_tmp.dir);
    defer reference.deinit();
    try h.open();
    try reference.open();
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const old_identity = model.identity.?;
    const group = session.owner.active_group.?;
    var old_inventory: [4]music.MusicRetainedGenerationV1 = undefined;
    const old_count = try session.owner.retainedGenerationsV1(&old_inventory);
    // This is valid ordinary authored content with identical IDs. The host's
    // same-ID map succeeds; the public runtime rejects the changed layer gain.
    try h.replace("sound=\"stem\"\n", "sound=\"stem\"\ngain_db=-6\n");
    try h.validate();
    const candidate = h.inspector.product.?.product.report().tables;
    const active = (try model.activeCatalog()).tables;
    inline for (.{ "states", "segments", "selectors", "layers" }) |field| {
        const old = @field(active, field);
        const fresh = @field(candidate, field);
        try t.expectEqual(old.len, fresh.len);
        for (old, fresh) |left, right| try t.expectEqual(left.key.id, right.key.id);
    }
    try t.expectEqual(@as(f32, -6), candidate.layers[0].gain_db);
    try t.expect(candidate.layers[0].gain_db != active.layers[0].gain_db);
    try h.perform(.resident_publish);
    try t.expect(model.pending());
    const ticket = model.phase.publishing;
    var trace: Trace = .{ .quanta = try a.alloc(Quantum, 128) };
    defer trace.deinit();
    var failures: usize = 0;
    for (0..128) |_| {
        if (!model.pending()) break;
        const first = session.renderer.renderFrame();
        h.controller.?.tickResident() catch |err| {
            try t.expectEqual(error.ReloadFailed, err);
            failures += 1;
        };
        const end = session.renderer.renderFrame();
        if (first == end) continue;
        try t.expectEqual(first + runtime.quantum_frames, end);
        while (reference.model.?.session.?.renderer.renderFrame() < end) try reference.perform(.resident_step);
        try t.expectEqual(end, reference.model.?.session.?.renderer.renderFrame());
        try t.expectEqual(model.last_pcm_start_frame.?, reference.model.?.last_pcm_start_frame.?);
        trace.quanta[trace.count] = .{ .frame = model.last_pcm_start_frame.?, .actual = model.last_pcm, .baseline = reference.model.?.last_pcm };
        trace.count += 1;
    }
    try t.expectEqual(@as(usize, 1), failures);
    try expectPcmScale(&trace, 1);
    try expectSettled(h);
    try t.expectEqual(error.ReloadFailed, model.last_error.?);
    try t.expectEqual(error.ReloadFailed, h.controller.?.status.failed);
    try t.expect(model.last_reload.? == .failed);
    try t.expectEqual(.unsupported_capability, model.last_reload.?.failed);
    try t.expectEqual(.unsupported_capability, model.failure_reason.?);
    try t.expectEqual(ticket, model.reload_accepted.?.ticket);
    try t.expectEqual(ticket, model.reload_terminal.?.ticket);
    try t.expect(model.reload_accepted.?.event == .accepted);
    try t.expectEqual(.unsupported_capability, model.reload_terminal.?.event.terminal.rejected);
    try t.expectError(error.StaleResidentTransaction, session.owner.pollReloadV1(ticket));
    const after = try session.owner.snapshotV1();
    try t.expect(model.session.? == session);
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqual(before.bank, after.bank);
    try t.expectEqual(before.transport_epoch, after.transport_epoch);
    try t.expectEqual(before.committed_state, after.committed_state);
    try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
    try t.expectEqual(group, session.owner.active_group.?);
    try t.expectEqual(old_identity, model.identity.?);
    try t.expect(!try model.draftMatchesActive());
    var inventory: [4]music.MusicRetainedGenerationV1 = undefined;
    const count = try session.owner.retainedGenerationsV1(&inventory);
    try t.expectEqual(old_count, count);
    for (old_inventory[0..old_count], inventory[0..count]) |old, current| {
        try t.expectEqual(old.generation, current.generation);
        try t.expectEqual(old.active, current.active);
        try t.expectEqualSlices(u8, &old.content_hash, &current.content_hash);
    }
    try t.expectError(error.NoResidentRollback, model.rollbackTarget());
    // A valid candidate reuses this exact owner after the real rejection/ack.
    try h.replace("gain_db=-6\n", "");
    try h.replace("audio/private-recording.wav", "audio/half.wav");
    try h.validate();
    try h.perform(.resident_publish);
    var retry_trace = try collectPending(h, reference);
    defer retry_trace.deinit();
    const phase = try activation(h, before.bank.?);
    try expectPcmSwitch(&retry_trace, phase.effective_frame, 1, 0.5);
    try expectClosed(h);
    try expectClosed(reference);
}
