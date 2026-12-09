//! Typed author requests through the real Workspace/Controller/V2 owner.
//! All PCM uses the original four-stem Opus fixture and an independent complete
//! decoder. Seek completion is the actual receipt plus transient retirement;
//! no snapshot, readiness, source cursor, or scheduler result is fabricated.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const f = @import("sme-stream-reload-fixture");
const resident = app.resident_state;
const music = resident.music;
const runtime = resident.runtime;
const t = std.testing;
const a = t.allocator;
const io = t.io;
const max_turns = 1024;
const Pcm = [runtime.quantum_frames * 2]f32;
const segment: music.SegmentId = @enumFromInt(f.segment_id);
const other_segment = music.SegmentId.fromName("tension-loop") catch unreachable;
const entry_cue = music.CueId.fromName("explore-entry") catch unreachable;
const context_key = music.MusicContextId.fromName("author-seek-probe") catch unreachable;
const non_grid: u64 = 12_345;
const stem_names = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
const extra_source =
    \\[[parameters]]
    \\id="author-seek-unused-parameter"
    \\[[contexts]]
    \\id="author-seek-probe"
    \\kind="boolean"
    \\initial_integer=0
    \\[[logic]]
    \\id="author-seek-probe-logic"
    \\instructions={first=0,count=2}
    \\[[instructions]]
    \\id="author-seek-probe-load"
    \\op="load_context"
    \\reference="author-seek-probe"
    \\[[instructions]]
    \\id="author-seek-probe-return"
    \\op="return_bool"
    \\
;

fn original(path: []const u8) ![]u8 {
    const full = try std.mem.concat(a, u8, &.{ "tests/fixtures/sme/readiness_causal/four_stem/", path });
    defer a.free(full);
    return std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(1024 * 1024));
}
fn setup(root: std.Io.Dir) !void {
    const capable = try std.mem.replaceOwned(u8, a, f.authored_source, "\"selection\",\"bus\"", "\"selection\",\"logic\",\"bus\"");
    defer a.free(capable);
    const source = try std.mem.concat(a, u8, &.{ capable, "\n", extra_source });
    defer a.free(source);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    for ([_][]const u8{ "explore", "tension", "combat", "dialogue" }) |state| for (stem_names) |stem| {
        const path = try std.fmt.allocPrint(a, "audio/{s}-{s}.wav", .{ state, stem });
        defer a.free(path);
        const bytes = try original(path);
        defer a.free(bytes);
        try t.expectEqual(@as(usize, 44 + f.loop_frames * 2), bytes.len);
        try root.writeFile(io, .{ .sub_path = path, .data = bytes });
    };
}

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    model: ?resident.Model = null,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    start_frame: u64 = 0,

    fn create(root: std.Io.Dir) !*Harness {
        try setup(root);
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
            model.close() catch @panic("author seek cleanup retained an owner");
            model.deinit(io) catch @panic("author seek owner is still live");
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
        const doc = try self.document();
        if (doc.validation == .failed) return doc.validation.failed.cause;
        try t.expect(self.inspector.product != null and self.inspector.product.?.current(doc));
    }
    fn openConfigured(self: *Harness) !void {
        try self.validate();
        try self.model.?.open(&self.inspector.product.?, f.state);
        try self.settle();
        const model = &self.model.?;
        try t.expectEqual(.playing, (try model.session.?.owner.snapshotV1()).state);
        self.start_frame = model.start_receipt.?.event.terminal.executed.effective_frame;
        try self.clearPhases();
    }
    fn open(self: *Harness) !void {
        try self.model.?.setSourceMode(.stream_reload_v2);
        try self.model.?.setPreviewSeek(.stream_same_segment_v1);
        try self.openConfigured();
        try t.expectEqual(.stream_same_segment_v1, self.model.?.session.?.owned_config.value.preview_seek.?);
        try expectDrained(&self.model.?);
    }
    fn settle(self: *Harness) !void {
        for (0..max_turns) |_| {
            if (!self.model.?.pending()) return;
            try self.controller.?.tickResident();
        }
        return error.AuthorSeekDidNotSettle;
    }
    fn clearPhases(self: *Harness) !void {
        for (0..32) |_| {
            if ((try self.model.?.session.?.owner.pollPhaseReceiptV1()) == null) return;
        }
        return error.AuthorSeekPhaseDrainExceeded;
    }
    fn step(self: *Harness) !void {
        try self.model.?.operate(io, .step);
    }
    fn replace(self: *Harness, old: []const u8, new: []const u8) !void {
        const doc = try self.document();
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, doc.source(), old));
        const changed = try std.mem.replaceOwned(u8, a, doc.source(), old, new);
        defer a.free(changed);
        _ = try doc.replace(doc.revision, changed);
        self.controller.?.revision = doc.revision;
        try self.controller.?.buffer.set(doc.source());
    }
    fn stageChangedMedia(self: *Harness, root: std.Io.Dir) !void {
        // An ordinary source/media edit, followed by the real author compiler.
        const path = "audio/explore-harmony.wav";
        const bytes = try original(path);
        defer a.free(bytes);
        var before: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &before, .{});
        for (0..@as(usize, @intCast(f.loop_frames))) |frame| {
            const sample = bytes[44 + 2 * frame ..][0..2];
            std.mem.writeInt(i16, sample, @divTrunc(std.mem.readInt(i16, sample, .little), 2), .little);
        }
        var after: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &after, .{});
        try root.writeFile(io, .{ .sub_path = path, .data = bytes });
        const old_hex = std.fmt.bytesToHex(before, .lower);
        const new_hex = std.fmt.bytesToHex(after, .lower);
        try self.replace(&old_hex, &new_hex);
        try self.validate();
    }
};

const Evidence = struct {
    phase: resident.Phase,
    seek: ?music.MusicRequestTicketV1,
    context: ?music.MusicRequestTicketV1,
    accepted: ?music.MusicRuntimeReceiptV1,
    terminal: ?music.MusicRuntimeReceiptV1,
    kind: @FieldType(resident.Model, "request_kind"),
    failure: ?music.MusicRuntimeFailureV1,
    last_error: ?anyerror,
    fn read(model: *const resident.Model) Evidence {
        return .{ .phase = model.phase, .seek = model.seek_ticket, .context = model.context_ticket, .accepted = model.request_accepted, .terminal = model.request_terminal, .kind = model.request_kind, .failure = model.failure_reason, .last_error = model.last_error };
    }
    fn expect(self: Evidence, model: *const resident.Model) !void {
        try t.expectEqual(self, read(model));
    }
};
const Timeline = struct {
    install: u64,
    target: u64 = 0,
    fn cursor(self: Timeline, frame: u64) u64 {
        std.debug.assert(frame >= self.install);
        return (self.target + frame - self.install) % f.loop_frames;
    }
    fn expectPcm(self: Timeline, oracle: *const f.Oracle, model: *const resident.Model) !void {
        const first = model.last_pcm_start_frame orelse return error.MissingRenderedQuantum;
        for (0..runtime.quantum_frames) |offset| {
            const frame = first + offset;
            const want = if (frame < self.install) @as(f32, 0) else oracle.sampleAt(self.cursor(frame));
            for (model.last_pcm[offset * 2 ..][0..2]) |sample| try t.expectApproxEqAbs(want, sample, f.Oracle.tolerance);
        }
    }
};
fn expectDrained(model: *const resident.Model) !void {
    const owner = model.session.?.owner;
    const status = try owner.drainStatusV1();
    try t.expectEqual(@as(u32, 0), status.preview_seek_transactions);
    try t.expectEqual(@as(u32, 0), status.queued_requests);
    try t.expectEqual(@as(u32, 0), status.in_flight_requests);
    try t.expectEqual(@as(u32, 0), status.retired_music_groups);
    try t.expectEqual(@as(u32, 0), status.pending_plans);
    try t.expectEqual(@as(u32, f.stem_count), status.prepared_stream_windows);
    try t.expectEqual(@as(u32, 1), status.active_music_groups);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    try t.expect((try owner.pollReceiptV1()) == null);
    try t.expect(model.seek_ticket == null and !model.pending());
}
fn expectClosed(model: *const resident.Model) !void {
    try t.expect(model.session == null and model.phase == .closed and !model.pending());
    try t.expect(model.seek_ticket == null and model.context_ticket == null and model.reload == null and model.active_slot == null);
    for (model.catalogs) |record| try t.expect(record == null);
    const report = model.last_close orelse return error.MissingShutdownReport;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqual(@as(usize, 0), report.provider.live);
    try t.expectEqual(report.provider.opened, report.provider.closed);
    try t.expectEqual(@as(usize, 0), report.released_v2.counts.live);
    try t.expectEqual(report.released_v2.counts.opened, report.released_v2.counts.closed);
    try t.expectEqual(report.released_v2.counts.binds, report.released_v2.counts.unbound);
    try t.expectEqual(@as(usize, 0), model.released_v2.counts.live);
    try t.expectEqual(model.released_v2.counts.opened, model.released_v2.counts.closed);
    try t.expectEqual(model.released_v2.counts.binds, model.released_v2.counts.unbound);
}
fn receiptPair(model: *const resident.Model, ticket: music.MusicRequestTicketV1) !void {
    const accepted = model.request_accepted orelse return error.MissingSeekAccepted;
    const terminal = model.request_terminal orelse return error.MissingSeekTerminal;
    try t.expectEqual(ticket, accepted.ticket);
    try t.expectEqual(ticket, terminal.ticket);
    try t.expectEqual(@as(u16, 1), accepted.version);
    try t.expectEqual(@as(u16, 1), terminal.version);
    try t.expect(accepted.event == .accepted and terminal.event == .terminal);
    try t.expectEqual(.seek, model.request_kind);
}
fn submit(h: *Harness, target: resident.SeekTarget) !music.MusicRequestTicketV1 {
    const model = &h.model.?;
    try h.controller.?.requestResidentSeek(segment, target);
    const queued = h.controller.?.requested.?.seek.?;
    try t.expectEqual(segment, queued.segment);
    try t.expectEqual(target, queued.target);
    try t.expectEqual(model.session.?.bank.?, queued.bank);
    try t.expectEqual(model, queued.model);
    try t.expectEqual(h.controller.?.resident_attachment_epoch, queued.attachment_epoch);
    try h.controller.?.runRequested(io, .{});
    try t.expect(model.phase == .seeking and model.pending());
    const ticket = model.phase.seeking;
    try t.expectEqual(ticket, model.seek_ticket.?);
    try t.expect(model.request_accepted == null and model.request_terminal == null);
    try t.expectEqual(@as(u32, 1), (try model.session.?.owner.drainStatusV1()).queued_requests);
    return ticket;
}

fn seekPcm(h: *Harness, oracle: *const f.Oracle, before: Timeline, target: resident.SeekTarget, target_frame: u64) !Timeline {
    const model = &h.model.?;
    const session = model.session.?;
    const old = try session.owner.snapshotV1();
    const group = session.owner.active_group.?;
    const provider = session.initial_provider_v2.?;
    const opens = provider.counts.opened;
    const binding = provider.binding.?.token;
    const ticket = try submit(h, target);
    const Quantum = struct { frame: u64, pcm: Pcm };
    const trace = try a.alloc(Quantum, max_turns);
    defer a.free(trace);
    var count: usize = 0;
    var saw_terminal_retirement = false;
    for (0..max_turns) |_| {
        if (!model.pending()) break;
        const first = session.renderer.renderFrame();
        try h.controller.?.tickResident();
        const after = session.renderer.renderFrame();
        if (after != first) {
            try t.expectEqual(first + runtime.quantum_frames, after);
            try t.expectEqual(first, model.last_pcm_start_frame.?);
            trace[count] = .{ .frame = first, .pcm = model.last_pcm };
            count += 1;
        }
        // A terminal alone cannot free the author ticket while real transient
        // resources still belong to this operation.
        if (model.request_terminal != null) {
            const drain = try session.owner.drainStatusV1();
            if (drain.preview_seek_transactions != 0 or drain.retired_music_groups != 0) {
                saw_terminal_retirement = true;
                try t.expect(model.pending() and model.seek_ticket != null);
            }
        }
    }
    try t.expect(!model.pending() and count > 0);
    try t.expect(saw_terminal_retirement);
    try receiptPair(model, ticket);
    const terminal = model.request_terminal.?.event.terminal;
    try t.expect(terminal == .executed);
    const phase = terminal.executed;
    const after: Timeline = .{ .install = phase.effective_frame, .target = target_frame };
    try t.expectEqual(.executed, phase.outcome);
    try t.expectEqual(old.transport_epoch + 1, phase.token.transport_epoch.value());
    try t.expectEqual(ticket.context, phase.token.context.value());
    try t.expectEqual(ticket.bank.asset_generation, phase.token.asset_generation.value());
    try t.expect(phase.effective_frame >= model.request_accepted.?.event.accepted.render_frame);
    try t.expect(trace[0].frame < phase.effective_frame);
    try t.expect(trace[count - 1].frame + runtime.quantum_frames > phase.effective_frame);
    for (trace[0..count]) |quantum| for (0..runtime.quantum_frames) |offset| {
        const frame = quantum.frame + offset;
        const want = oracle.sampleAt(if (frame < after.install) before.cursor(frame) else after.cursor(frame));
        for (quantum.pcm[offset * 2 ..][0..2]) |sample| try t.expectApproxEqAbs(want, sample, f.Oracle.tolerance);
    };
    try t.expectEqual(phase, (try session.owner.pollPhaseReceiptV1()).?);
    try t.expect((try session.owner.pollPhaseReceiptV1()) == null);
    const snapshot = try session.owner.snapshotV1();
    try t.expectEqual(.playing, snapshot.state);
    try t.expectEqual(old.bank, snapshot.bank);
    try t.expectEqual(old.committed_state, snapshot.committed_state);
    try t.expectEqual(segment, snapshot.committed_segment);
    try t.expectEqual(old.source_incarnation, snapshot.source_incarnation);
    try t.expect(!session.owner.active_group.?.eql(group));
    const physical = try session.control.musicVoiceObservation(session.owner.active_group.?);
    try t.expectEqual(@as(u16, f.stem_count), physical.layer_count);
    try t.expectEqual(after.cursor(session.renderer.renderFrame()), physical.cursor);
    try t.expectEqual((target_frame + session.renderer.renderFrame() - after.install) / f.loop_frames, physical.loop_epoch);
    try t.expectEqual(opens, provider.counts.opened);
    try t.expectEqual(binding, provider.binding.?.token);
    try t.expect(model.selected == null and model.selected_hash == null and model.selected_origin == .none);
    try expectDrained(model);
    return after;
}

test "author typed seek exact frame and cue retain four-stem PCM and real terminal retirement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    var oracle = try f.Oracle.decode(model.compiled_bytes.?);
    defer oracle.deinit();
    var timeline: Timeline = .{ .install = h.start_frame };
    try timeline.expectPcm(&oracle, model);
    const targets = [_]resident.SeekTarget{ .{ .frame = non_grid }, .{ .cue = entry_cue }, .{ .frame = f.loop_frames - 1024 } };
    const frames = [_]u64{ non_grid, 0, f.loop_frames - 1024 };
    for (targets, frames) |target, frame| {
        timeline = try seekPcm(h, &oracle, timeline, target, frame);
        // Two genuine ring wraps, with the final target also crossing the
        // authored loop seam. Expected cursor derives only from the receipt.
        const turns = (2 * f.rt.streaming.release_profile.ring_frames + runtime.quantum_frames) / runtime.quantum_frames;
        for (0..turns) |_| {
            try h.step();
            try timeline.expectPcm(&oracle, model);
        }
        try expectDrained(model);
    }
    try model.close();
    try expectClosed(model);
    try t.expectEqual(@as(usize, 1), model.last_close.?.released_v2.providers);
    try t.expectEqual(@as(usize, f.resource_count), model.last_close.?.released_v2.counts.opened);
}

test "author seek opt-in is closed-only and default and legacy source paths reject" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const model = &h.model.?;
    try t.expect(model.preview_seek == null);
    try t.expectError(error.UnsupportedStreamSeek, model.setPreviewSeek(.stream_same_segment_v1));
    try model.operate(io, .profile); // Genuine legacy streaming profile.
    try h.openConfigured();
    const legacy = Evidence.read(model);
    try t.expectError(error.UnsupportedOperation, model.seekPreview(segment, .{ .frame = non_grid }));
    try legacy.expect(model);
    try t.expectError(error.UnsupportedOperation, h.controller.?.requestResidentSeek(segment, .{ .frame = non_grid }));
    try t.expect(h.controller.?.requested == null);
    try t.expectError(error.PreviewSeekConfigLocked, model.setPreviewSeek(.stream_same_segment_v1));
    try model.close();
    try model.setSourceMode(.stream_reload_v2);
    try h.openConfigured();
    try t.expect(model.session.?.owned_config.value.preview_seek == null);
    const disabled = Evidence.read(model);
    try t.expectError(error.UnsupportedOperation, model.seekPreview(segment, .{ .frame = non_grid }));
    try disabled.expect(model);
    try t.expect((try model.session.?.owner.pollReceiptV1()) == null);
    try model.close();
    try model.setPreviewSeek(.stream_same_segment_v1);
    try t.expectError(error.UnsupportedStreamSeek, model.setSourceMode(.legacy_v1));
    try model.setPreviewSeek(null);
    try model.setSourceMode(.legacy_v1);
    try expectClosed(model);
}

test "author seek invalid targets preserve prior context evidence and never enqueue" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    try model.setContext(context_key, .{ .boolean = true });
    try h.settle();
    try t.expect(model.request_terminal.?.event.terminal == .control_applied);
    const prior = Evidence.read(model);
    const cases = [_]struct { segment_id: music.SegmentId, target: resident.SeekTarget, err: anyerror }{
        .{ .segment_id = @enumFromInt(0), .target = .{ .frame = 0 }, .err = error.InvalidState },
        .{ .segment_id = music.SegmentId.fromName("missing-segment") catch unreachable, .target = .{ .frame = 0 }, .err = error.SegmentOutsideResidentBank },
        .{ .segment_id = other_segment, .target = .{ .frame = 0 }, .err = error.SeekOutsideActiveSegment },
        .{ .segment_id = segment, .target = .{ .frame = f.loop_frames }, .err = error.SeekFrameOutsideSegment },
        .{ .segment_id = segment, .target = .{ .frame = std.math.maxInt(u64) }, .err = error.SeekFrameOutsideSegment },
        .{ .segment_id = segment, .target = .{ .cue = @enumFromInt(0) }, .err = error.InvalidState },
        .{ .segment_id = segment, .target = .{ .cue = music.CueId.fromName("missing-cue") catch unreachable }, .err = error.CueOutsideResidentBank },
        .{ .segment_id = segment, .target = .{ .cue = music.CueId.fromName("tension-entry") catch unreachable }, .err = error.CueOutsideSeekSegment },
        .{ .segment_id = segment, .target = .{ .cue = music.CueId.fromName("explore-exit") catch unreachable }, .err = error.SeekFrameOutsideSegment },
    };
    for (cases) |invalid| {
        try t.expectError(invalid.err, model.seekPreview(invalid.segment_id, invalid.target));
        try prior.expect(model);
        try t.expectError(invalid.err, h.controller.?.requestResidentSeek(invalid.segment_id, invalid.target));
        try prior.expect(model);
        try t.expect(h.controller.?.requested == null);
        try expectDrained(model);
    }
    try t.expectError(error.TypedSeekRequired, h.controller.?.action(.resident_seek_preview));
    try prior.expect(model);
    const next = try submit(h, .{ .frame = 0 });
    try t.expectEqual(prior.terminal.?.ticket.request_id + 1, next.request_id);
    try h.settle();
    try receiptPair(model, next);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
}

test "author queued seek rejects reopened BankRef and same-pointer or different attachments" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const controller = h.controller.?;
    try controller.requestResidentSeek(segment, .{ .frame = non_grid });
    const old_bank = model.session.?.bank.?;
    try model.close();
    try model.open(&h.inspector.product.?, f.state);
    try h.settle();
    try h.clearPhases();
    try t.expect(!std.meta.eql(old_bank, model.session.?.bank.?));
    const reopened = Evidence.read(model);
    try t.expectError(error.StaleResidentGeneration, controller.runRequested(io, .{}));
    try reopened.expect(model);
    try controller.requestResidentSeek(segment, .{ .cue = entry_cue });
    const epoch = controller.resident_attachment_epoch;
    try controller.attachResident(model);
    try t.expectEqual(epoch + 1, controller.resident_attachment_epoch);
    try t.expectError(error.StaleResidentAttachment, controller.runRequested(io, .{}));
    try reopened.expect(model);
    var other = try resident.Model.init(a, io, &h.workspace, h.id);
    defer other.deinit(io) catch @panic("unused author model did not deinitialize");
    try controller.requestResidentSeek(segment, .{ .frame = non_grid });
    try controller.attachResident(&other);
    try t.expectError(error.StaleResidentAttachment, controller.runRequested(io, .{}));
    try reopened.expect(model);
    try controller.attachResident(model);
    try expectDrained(model);
}

test "author seek preserves context and reload tickets and rejects queued old generation after Publish" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const controller = h.controller.?;
    try controller.action(.validate);
    const queued = controller.requested.?;
    try t.expectError(error.OperationPending, controller.requestResidentSeek(segment, .{ .frame = non_grid }));
    try t.expectEqual(queued, controller.requested.?);
    try controller.runRequested(io, .{});
    try controller.requestResidentSeek(segment, .{ .frame = non_grid });
    try model.setContext(context_key, .{ .boolean = true });
    const context_ticket = model.context_ticket.?;
    const context_evidence = Evidence.read(model);
    try t.expectError(error.OperationPending, controller.runRequested(io, .{}));
    try context_evidence.expect(model);
    try t.expectError(error.OperationPending, model.seekPreview(segment, .{ .frame = 0 }));
    try context_evidence.expect(model);
    try h.settle();
    try t.expectEqual(context_ticket, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .control_applied);
    try h.stageChangedMedia(tmp.dir);
    const bank = model.session.?.bank.?;
    try controller.requestResidentSeek(segment, .{ .frame = non_grid });
    try model.publish(&h.inspector.product.?);
    const reload = model.reload.?;
    const reloading = Evidence.read(model);
    try t.expectError(error.OperationPending, model.seekPreview(segment, .{ .frame = 0 }));
    try reloading.expect(model);
    try t.expectEqual(reload, model.reload.?);
    try h.settle();
    try t.expect(model.last_reload.? == .activated);
    try t.expect(model.session.?.bank.?.asset_generation > bank.asset_generation);
    const published = Evidence.read(model);
    const terminal = model.reload_terminal.?;
    try t.expectError(error.StaleResidentGeneration, controller.runRequested(io, .{}));
    try published.expect(model);
    try t.expectEqual(terminal, model.reload_terminal.?);
    try h.clearPhases();
    const seek_ticket = try submit(h, .{ .frame = non_grid });
    const seeking = Evidence.read(model);
    try t.expectError(error.OperationPending, model.setContext(context_key, .{ .boolean = false }));
    try seeking.expect(model);
    try t.expectError(error.OperationPending, model.publish(&h.inspector.product.?));
    try seeking.expect(model);
    try t.expectError(error.OperationPending, model.operate(io, .stop));
    var stop_refused = Evidence.read(model);
    stop_refused.last_error = seeking.last_error;
    try t.expectEqual(seeking, stop_refused);
    try h.settle();
    try receiptPair(model, seek_ticket);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    try expectDrained(model);
    try model.close();
    try expectClosed(model);
}

test "author seek actual paused rejection keeps its real accepted and terminal evidence" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const session = model.session.?;
    // Pause has no author binding. Establish this negative precondition through
    // the public runtime and the normal real author Step path, never a flag edit.
    _ = try session.owner.submitV1(session.bank.?, .pause);
    for (0..max_turns) |_| {
        if ((try session.owner.snapshotV1()).state == .paused) break;
        try h.step();
    }
    try t.expectEqual(.paused, (try session.owner.snapshotV1()).state);
    try h.clearPhases();
    const ticket = try submit(h, .{ .frame = non_grid });
    var rejected = false;
    for (0..max_turns) |_| {
        if (!model.pending()) break;
        h.controller.?.tickResident() catch |err| {
            if (err != error.RequestRejected) return err;
            rejected = true;
        };
    }
    try t.expect(rejected and !model.pending());
    try receiptPair(model, ticket);
    try t.expect(model.request_terminal.?.event.terminal == .rejected);
    try t.expectEqual(.invalid_state, model.request_terminal.?.event.terminal.rejected);
    try t.expectEqual(.invalid_state, model.failure_reason.?);
    try t.expectEqual(.paused, (try session.owner.snapshotV1()).state);
    try t.expect((try session.owner.pollPhaseReceiptV1()) == null);
    try t.expectEqual(@as(u32, 0), (try session.owner.drainStatusV1()).preview_seek_transactions);
    try model.close();
    try expectClosed(model);
    try receiptPair(model, ticket);
}

test "author seek early Cancel accepted cancellation and Close preserve true outcomes and release resources" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const session = model.session.?;
    var oracle = try f.Oracle.decode(model.compiled_bytes.?);
    defer oracle.deinit();
    const timeline: Timeline = .{ .install = h.start_frame };
    const group = session.owner.active_group.?;
    const before = try session.owner.snapshotV1();
    const cancelled = try submit(h, .{ .frame = non_grid });
    const queued = Evidence.read(model);
    try t.expectError(error.InvalidState, model.operate(io, .cancel));
    var after = Evidence.read(model);
    after.last_error = queued.last_error;
    try t.expectEqual(queued, after);
    try t.expectEqual(@as(u32, 1), (try session.owner.drainStatusV1()).queued_requests);
    // Real public Control acceptance, deliberately before any new Worker job.
    _ = try session.owner.controlTickV1(f.rt.max_control_drain);
    try t.expectEqual(@as(u32, 1), (try session.owner.drainStatusV1()).preview_seek_transactions);
    try t.expectEqual(@as(u32, 2 * f.stem_count), (try session.owner.drainStatusV1()).prepared_stream_windows);
    try model.operate(io, .cancel);
    for (0..max_turns) |_| {
        if (!model.pending()) break;
        try h.controller.?.tickResident();
        try timeline.expectPcm(&oracle, model);
    }
    try receiptPair(model, cancelled);
    try t.expect(model.request_terminal.?.event.terminal == .rejected);
    try t.expectEqual(.cancelled, model.request_terminal.?.event.terminal.rejected);
    try t.expectEqual(group, session.owner.active_group.?);
    try t.expectEqual(before.transport_epoch, (try session.owner.snapshotV1()).transport_epoch);
    try t.expect((try session.owner.pollPhaseReceiptV1()) == null);
    try expectDrained(model);
    const closing = try submit(h, .{ .frame = non_grid });
    _ = try session.owner.controlTickV1(f.rt.max_control_drain);
    try model.close();
    try expectClosed(model);
    try receiptPair(model, closing);
    try t.expect(model.request_terminal.?.event.terminal == .rejected);
    try t.expectEqual(.cancelled, model.request_terminal.?.event.terminal.rejected);
    try t.expectEqual(@as(usize, 1), model.last_close.?.released_v2.providers);
    try t.expectEqual(@as(usize, f.resource_count), model.last_close.?.released_v2.counts.opened);
    // Reopened queued seek has not reached Control. Shutdown still emits and
    // collects its genuine receipt pair before destroying the owner.
    try model.open(&h.inspector.product.?, f.state);
    try h.settle();
    try h.clearPhases();
    const not_accepted = try submit(h, .{ .cue = entry_cue });
    try model.close();
    try expectClosed(model);
    try receiptPair(model, not_accepted);
    try t.expect(model.request_terminal.?.event.terminal == .rejected);
    try t.expectEqual(.runtime_stopped, model.request_terminal.?.event.terminal.rejected);
}

test "author execution wins Cancel and Close collects its queued actual executed seek receipt" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const session = model.session.?;
    var oracle = try f.Oracle.decode(model.compiled_bytes.?);
    defer oracle.deinit();
    const old: Timeline = .{ .install = h.start_frame };
    const epoch = (try session.owner.snapshotV1()).transport_epoch;
    const ticket = try submit(h, .{ .frame = non_grid });
    const Quantum = struct { frame: u64, pcm: Pcm };
    const trace = try a.alloc(Quantum, max_turns);
    defer a.free(trace);
    var count: usize = 0;
    // Exercise the genuine public Worker/Control/Render progression but leave
    // request receipts queued. Close owns their first host-side collection.
    for (0..max_turns) |_| {
        for (0..runtime.max_worker_steps) |_| if (!try session.owner.workerOneV1()) break;
        _ = try session.owner.controlTickV1(f.rt.max_control_drain);
        const first = session.renderer.renderFrame();
        try session.backend.adapter.renderChecked(&trace[count].pcm, runtime.quantum_frames);
        trace[count].frame = first;
        count += 1;
        _ = try session.owner.controlTickV1(f.rt.max_control_drain);
        if ((try session.owner.snapshotV1()).transport_epoch == epoch + 1) break;
    }
    try t.expectEqual(epoch + 1, (try session.owner.snapshotV1()).transport_epoch);
    try t.expect(model.request_accepted == null and model.request_terminal == null);
    try t.expectEqual(ticket, model.seek_ticket.?);
    const executed_group = session.owner.active_group.?;
    const uncollected = Evidence.read(model);
    try t.expectError(error.AlreadyExecuted, model.operate(io, .cancel));
    var cancel_refused = Evidence.read(model);
    cancel_refused.last_error = uncollected.last_error;
    try t.expectEqual(uncollected, cancel_refused);
    try t.expect(!model.cancelled);
    try t.expectEqual(executed_group, session.owner.active_group.?);
    const phase = (try session.owner.pollPhaseReceiptV1()) orelse return error.MissingActualSeekPhase;
    try t.expectEqual(.executed, phase.outcome);
    const fresh: Timeline = .{ .install = phase.effective_frame, .target = non_grid };
    for (trace[0..count]) |quantum| for (0..runtime.quantum_frames) |offset| {
        const frame = quantum.frame + offset;
        const want = oracle.sampleAt(if (frame < fresh.install) old.cursor(frame) else fresh.cursor(frame));
        for (quantum.pcm[offset * 2 ..][0..2]) |sample| try t.expectApproxEqAbs(want, sample, f.Oracle.tolerance);
    };
    try model.close();
    try expectClosed(model);
    try receiptPair(model, ticket);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    try t.expectEqual(phase, model.request_terminal.?.event.terminal.executed);
    try t.expect(model.selected == null and model.selected_hash == null);
    try t.expectEqual(@as(usize, 1), model.last_close.?.released_v2.providers);
    try t.expectEqual(@as(usize, f.resource_count), model.last_close.?.released_v2.counts.opened);
}
