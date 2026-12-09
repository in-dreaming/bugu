//! Bounded headless author Controller -> real four-stem V2 Publish/Rollback.
//! Uses ordinary temporary TOML/WAV projects and the real Workspace compiler.
//! No table patching, fabricated readiness, substitute PCM, device/UI claims.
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
const Pcm = [runtime.quantum_frames * 2]f32;
// One bar needs 375 normal author quanta. Allow two full bars plus preparation
// and acknowledgement; this is a timeout bound, never a scheduling oracle.
const max_turns = 1024;
const original_root = "tests/fixtures/sme/readiness_causal/four_stem/";
const project_path = "tests/fixtures/sme/stream_reload/project.toml";
const state_names = [_][]const u8{ "explore", "tension", "combat", "dialogue" };
const stem_names = [_][]const u8{ "harmony", "bass", "motif", "percussion" };
const divisors = [_]i16{ 2, 3, 4, 5 };

fn readOriginal(path: []const u8) ![]u8 {
    const full = try std.mem.concat(a, u8, &.{ original_root, path });
    defer a.free(full);
    return std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(1024 * 1024));
}
fn sourceText() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, project_path, a, .limited(1024 * 1024));
}
fn writeProject(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const text = try sourceText();
    defer a.free(text);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    var copied: usize = 0;
    for (state_names) |state| for (stem_names) |stem| {
        const path = try std.fmt.allocPrint(a, "audio/{s}-{s}.wav", .{ state, stem });
        defer a.free(path);
        const bytes = try readOriginal(path);
        defer a.free(bytes);
        try t.expectEqual(@as(usize, 44 + f.loop_frames * 2), bytes.len);
        try root.writeFile(io, .{ .sub_path = path, .data = bytes });
        copied += 1;
    };
    try t.expectEqual(@as(usize, f.resource_count), copied);
}
fn scaleWav(bytes: []u8, divisor: i16) !void {
    try t.expectEqual(@as(usize, 44 + f.loop_frames * 2), bytes.len);
    try t.expectEqualStrings("RIFF", bytes[0..4]);
    try t.expectEqualStrings("data", bytes[36..40]);
    try t.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    var offset: usize = 44;
    while (offset < bytes.len) : (offset += 2) {
        const sample = std.mem.readInt(i16, bytes[offset..][0..2], .little);
        std.mem.writeInt(i16, bytes[offset..][0..2], @divTrunc(sample, divisor), .little);
    }
}

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    model: ?resident.Model = null,
    controller: ?*app.Controller = null,
    id: u64 = 0,
    start_frame: u64 = 0,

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
            model.close() catch @panic("author stream fixture cleanup retained custody");
            model.deinit(io) catch @panic("author stream fixture owner is still live");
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
        for (0..max_turns) |_| {
            if (!self.model.?.pending()) return;
            try self.controller.?.tickResident();
        }
        return error.AuthorStreamDidNotSettle;
    }
    fn open(self: *Harness) !void {
        try self.model.?.setSourceMode(.stream_reload_v2);
        try self.validate();
        try t.expect(self.inspector.selectRecord(try self.document(), .{ .table = .states, .id = "explore" }));
        try self.panel();
        try self.perform(.resident_open);
        try self.settle();
        const model = &self.model.?;
        const session = model.session.?;
        try t.expectEqual(.stream_reload_v2, session.source_mode);
        try t.expectEqual(.stream_direct_v1, session.owned_config.value.snapshot_profile);
        try t.expectEqual(.full_span, session.owned_config.value.streamed_fill_mode);
        try t.expectEqual(.integrated, session.owned_config.value.control_driver);
        try t.expectEqual(.release_profile, session.owned_config.value.streaming_reservation);
        try t.expect(session.owner.owned_streaming != null);
        const provider = session.initial_provider_v2.?;
        try t.expectEqual(@as(usize, f.resource_count), provider.stream_count);
        try t.expectEqual(@as(usize, 1), provider.counts.binds);
        try t.expectEqual(@as(usize, f.resource_count), provider.counts.live);
        try t.expect(provider.counts.read_attempts > 0 and provider.binding != null);
        try t.expectEqual(session.bank.?.asset_generation, provider.binding.?.identity.runtime_generation);
        // Legacy provider owns metadata only in this explicit branch.
        try t.expectEqual(@as(usize, 0), session.provider.counts.opened);
        const catalog = try model.activeCatalog();
        try t.expectEqual(@as(usize, f.resource_count), catalog.tables.sounds.len);
        try t.expectEqual(@as(usize, 0), catalog.tables.fills.len);
        try t.expectEqual(@as(usize, 0), catalog.tables.transitions.len);
        for (catalog.tables.sounds) |sound| {
            try t.expectEqual(.streaming, sound.storage);
            try t.expectEqual(f.loop_frames, sound.frames);
        }
        const start = model.start_receipt orelse return error.MissingInitialStartReceipt;
        try t.expect(start.event == .terminal and start.event.terminal == .executed);
        self.start_frame = start.event.terminal.executed.effective_frame;
        try t.expectEqual(.playing, (try session.owner.snapshotV1()).state);
        const observed = try session.control.musicVoiceObservation(session.owner.active_group.?);
        try t.expectEqual(@as(u16, f.stem_count), observed.layer_count);
        try self.expectPosition();
        try expectSettled(self);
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
    fn stageB(self: *Harness, root: std.Io.Dir) !void {
        // Real PCM16 file edits precede ordinary compiler import. The paths and
        // all unused resources stay unchanged; authored hashes change exactly.
        for (stem_names, divisors) |stem, divisor| {
            const path = try std.fmt.allocPrint(a, "audio/explore-{s}.wav", .{stem});
            defer a.free(path);
            const bytes = try readOriginal(path);
            defer a.free(bytes);
            var old_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &old_hash, .{});
            try scaleWav(bytes, divisor);
            var new_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &new_hash, .{});
            const old_hex = std.fmt.bytesToHex(old_hash, .lower);
            const new_hex = std.fmt.bytesToHex(new_hash, .lower);
            try t.expectEqual(@as(usize, 1), std.mem.count(u8, (try self.document()).source(), &old_hex));
            try root.writeFile(io, .{ .sub_path = path, .data = bytes });
            try self.replace(&old_hex, &new_hex);
        }
        try self.validate();
    }
    fn oracle(self: *Harness) !f.Oracle {
        return f.Oracle.decode(self.inspector.product.?.product.bytes.?);
    }
    fn activeProvider(self: *Harness) *music.BankSourceProviderV2 {
        const model = &self.model.?;
        if (model.active_slot) |slot| return model.catalogs[slot].?.provider_v2.?;
        return model.session.?.initial_provider_v2.?;
    }
    fn candidateProvider(self: *Harness) *music.BankSourceProviderV2 {
        const model = &self.model.?;
        return model.catalogs[model.reload.?.candidate_slot].?.provider_v2.?;
    }
    fn expectPosition(self: *Harness) !void {
        const session = self.model.?.session.?;
        const physical = try session.control.musicVoiceObservation(session.owner.active_group.?);
        const elapsed = session.renderer.renderFrame() - self.start_frame;
        try t.expectEqual(elapsed % f.loop_frames, physical.cursor);
        try t.expectEqual(elapsed / f.loop_frames, physical.loop_epoch);
        try t.expectEqual(@as(u16, f.stem_count), physical.layer_count);
    }
};

fn expectedBoundary(start: u64, accepted: u64) u64 {
    // Independent arithmetic: no transport strictNext/barAt/frozen_frame read.
    const p = f.rt.scheduler.default_profile;
    const earliest = accepted + p.min_plan_lead_frames + p.late_race_budget_frames;
    var target = start + ((accepted - start) / f.bar_frames + 1) * f.bar_frames;
    while (target < earliest) target += f.bar_frames;
    return target;
}
const Quantum = struct { frame: u64, pcm: Pcm };
const Trace = struct {
    quanta: []Quantum,
    count: usize = 0,
    saw_activated_unacknowledged: bool = false,
    max_preack_inventory: usize = 0,
    fn init() !Trace {
        return .{ .quanta = try a.alloc(Quantum, max_turns) };
    }
    fn deinit(self: *Trace) void {
        a.free(self.quanta);
    }
    fn capture(self: *Trace, h: *Harness, before: u64) !void {
        const model = &h.model.?;
        const after = model.session.?.renderer.renderFrame();
        if (before == after) return;
        try t.expectEqual(before + runtime.quantum_frames, after);
        try t.expectEqual(before, model.last_pcm_start_frame.?);
        if (self.count == self.quanta.len) return error.AuthorStreamTraceFull;
        self.quanta[self.count] = .{ .frame = before, .pcm = model.last_pcm };
        self.count += 1;
    }
    fn observeCustody(self: *Trace, h: *Harness) !void {
        const model = &h.model.?;
        const transaction = model.reload orelse return;
        if (!transaction.promoted or transaction.acknowledged) return;
        const outgoing = model.catalogs[transaction.outgoing_slot].?.provider_v2 orelse return error.OutgoingProviderReleasedBeforeAcknowledgement;
        if (!self.saw_activated_unacknowledged) {
            // The first actual activation still owns the outgoing context.
            try t.expect(outgoing.binding != null);
            try t.expect(outgoing.counts.live > 0);
        }
        try t.expect(h.activeProvider() != outgoing);
        self.saw_activated_unacknowledged = true;
        var inventory: [8]music.MusicRetainedGenerationV1 = undefined;
        self.max_preack_inventory = @max(self.max_preack_inventory, try model.session.?.owner.retainedGenerationsV1(&inventory));
    }
    fn extendAfterGate(self: *Trace, h: *Harness) !void {
        const result = h.model.?.last_reload orelse return;
        if (result != .activated) return;
        const end = result.activated.phase.effective_frame + 1024;
        // The complete discrimination window below must be actual captured PCM,
        // including any samples after the public transaction has settled.
        while (h.model.?.session.?.renderer.renderFrame() < end) {
            const before = h.model.?.session.?.renderer.renderFrame();
            try h.perform(.resident_step);
            try self.capture(h, before);
        }
    }
    fn expectSwitch(self: *const Trace, start: u64, gate: u64, old: *const f.Oracle, fresh: *const f.Oracle) !f.Oracle.Evidence {
        var evidence: f.Oracle.Evidence = .{};
        var before_count: usize = 0;
        var after_count: usize = 0;
        var last_outgoing = false;
        var first_incoming = false;
        for (self.quanta[0..self.count]) |quantum| {
            for (0..runtime.quantum_frames) |offset| {
                const frame = quantum.frame + offset;
                const oracle = if (frame < gate) old else fresh;
                try evidence.expectPcm(oracle, frame, start, quantum.pcm[offset * 2 ..][0..2]);
                if (frame < gate) before_count += 1 else after_count += 1;
                if (frame + 1 == gate) last_outgoing = true;
                if (frame == gate) first_incoming = true;
            }
        }
        try t.expect(before_count > 0 and after_count >= 1024);
        try t.expect(last_outgoing and first_incoming);
        try t.expect(evidence.nonzero > 1024);
        try fresh.distinguish(old, (gate - start) % f.loop_frames);
        return evidence;
    }
    fn expectOnly(self: *const Trace, start: u64, oracle: *const f.Oracle) !void {
        var evidence: f.Oracle.Evidence = .{};
        for (self.quanta[0..self.count]) |quantum| try evidence.expectPcm(oracle, quantum.frame, start, &quantum.pcm);
        try t.expect(evidence.frames > 0 and evidence.nonzero > 0);
    }
};
fn collectPending(h: *Harness, allow_failed: bool) !Trace {
    var trace = try Trace.init();
    errdefer trace.deinit();
    for (0..max_turns) |_| {
        if (!h.model.?.pending()) {
            try trace.extendAfterGate(h);
            return trace;
        }
        const before = h.model.?.session.?.renderer.renderFrame();
        h.controller.?.tickResident() catch |err| {
            if (!allow_failed or err != error.ReloadFailed) return err;
        };
        try trace.capture(h, before);
        try trace.observeCustody(h);
    }
    return error.AuthorStreamDidNotSettle;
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
    try t.expectEqual(expectedBoundary(h.start_frame, accepted.event.accepted.render_frame), poll.activated.phase.effective_frame);
    try t.expectEqual(poll.activated.bank, model.session.?.bank.?);
    try t.expect(poll.activated.bank.asset_generation > previous.asset_generation);
    const snapshot = try model.session.?.owner.snapshotV1();
    try t.expectEqual(poll.activated.bank, snapshot.bank.?);
    try t.expectEqualSlices(u8, &poll.activated.content_hash, &snapshot.bank_content_hash);
    try t.expectEqual(poll.activated.bank.asset_generation, poll.activated.phase.token.asset_generation.value());
    try t.expectError(error.StaleAssetGeneration, model.session.?.owner.submitV1(previous, .pause));
    try t.expectError(error.StaleResidentTransaction, model.session.?.owner.pollReloadV1(accepted.ticket));
    try h.expectPosition();
    try expectSettled(h);
    return poll.activated.phase;
}
fn expectReleased(report: runtime.ProviderReleaseV2) !void {
    try t.expectEqual(@as(usize, 0), report.counts.live);
    try t.expectEqual(report.counts.opened, report.counts.closed);
    try t.expectEqual(report.counts.binds, report.counts.unbound);
}
fn expectClosed(h: *Harness) !void {
    try h.perform(.resident_close);
    const model = &h.model.?;
    try t.expect(model.session == null and model.compiled_bytes == null and !model.pending());
    try t.expect(model.active_slot == null and model.reload == null);
    for (model.catalogs) |record| try t.expect(record == null);
    const report = model.last_close orelse return error.MissingCloseReport;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try expectReleased(model.released_v2);
    try expectReleased(report.released_v2);
    try t.expect(model.released_v2.providers + report.released_v2.providers > 0);
    // The existing V1 report cannot stand in for V2 custody evidence.
    try t.expectEqual(@as(usize, 0), report.provider.opened);
}
fn expectColdHistory(h: *Harness) !usize {
    const model = &h.model.?;
    var inventory: [8]music.MusicRetainedGenerationV1 = undefined;
    const count = try model.session.?.owner.retainedGenerationsV1(&inventory);
    try t.expect(count <= resident.publish_support.record_capacity - 1);
    var records: usize = 0;
    for (model.catalogs, 0..) |entry, slot| if (entry) |record| {
        records += 1;
        if (slot == model.active_slot.?) try t.expect(record.provider_v2 != null) else try t.expect(record.provider_v2 == null);
        const actual = for (inventory[0..count]) |value| {
            if (value.generation == record.generation.?) break value;
        } else return error.UnretainedHostRecord;
        try t.expectEqualSlices(u8, &actual.content_hash, &record.loaded.content_hash);
    };
    try t.expectEqual(count, records);
    return count;
}

// Narrow default/admission assertions accompany, rather than replace, the real
// streamed lifecycle tests below. No default constructor creates a V2 provider.
test "author streamed reload mode is explicit closed-session configuration" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const model = &h.model.?;
    try t.expectEqual(.legacy_v1, model.source_mode);
    try t.expectEqual(.resident_v1, model.snapshot_profile);
    try t.expectEqual(.full_span, model.streamed_fill_mode);
    try t.expect(model.session == null and model.active_slot == null);
    try model.setSourceMode(.stream_reload_v2);
    try t.expectEqual(.stream_direct_v1, model.snapshot_profile);
    try t.expectEqual(.full_span, model.streamed_fill_mode);
    try h.open();
    const session = model.session.?;
    try t.expectError(error.SourceConfigLocked, model.setSourceMode(.legacy_v1));
    try t.expectEqual(.stream_reload_v2, model.source_mode);
    try t.expect(model.session.? == session);
    try expectClosed(h);
    try t.expectEqual(@as(usize, 0), model.released_v2.providers);
    try t.expectEqual(@as(usize, 1), model.last_close.?.released_v2.providers);
}

test "author real streamed A B fresh A exact next-bar PCM keeps one owner and evicts cold history after ack" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle_a = try h.oracle();
    defer oracle_a.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const control = session.control;
    const renderer = session.renderer;
    const owner = session.owner;
    const service = owner.owned_streaming.?;
    const initial = session.bank.?;
    const initial_binding = h.activeProvider().binding.?.token;
    const original = try owner.snapshotV1();
    try h.stageB(tmp.dir);
    var oracle_b = try h.oracle();
    defer oracle_b.deinit();
    for (oracle_a.hashes, oracle_b.hashes) |old, fresh| try t.expect(!std.mem.eql(u8, &old, &fresh));
    const doc = try h.document();
    const draft = try a.dupe(u8, doc.source());
    defer a.free(draft);
    const revision = doc.revision;
    const b_hash = h.inspector.product.?.product.report().content_hash.?;
    try t.expect(!std.mem.eql(u8, &original.bank_content_hash, &b_hash));
    var maximum_preack: usize = 0;
    var evidence: f.Oracle.Evidence = .{};
    // A -> B -> fresh A -> fresh B -> fresh A. The third activation creates
    // four pre-ack runtime generations and must evict the original history.
    for (0..4) |round| {
        const previous = session.bank.?;
        const old = if (round % 2 == 0) &oracle_a else &oracle_b;
        const fresh = if (round % 2 == 0) &oracle_b else &oracle_a;
        const released_before = model.released_v2.providers;
        const old_binding = h.activeProvider().binding.?.token;
        if (round % 2 == 0) try h.perform(.resident_publish) else {
            if (round == 1) try t.expectEqual(initial.asset_generation, try model.rollbackTarget());
            try h.perform(.resident_rollback);
        }
        if (round == 0) {
            // Neither the admitted B nor retained A may borrow source-file
            // handles. Later Publish reuses the already validated artifact.
            for (stem_names) |stem| {
                const path = try std.fmt.allocPrint(a, "audio/explore-{s}.wav", .{stem});
                defer a.free(path);
                try tmp.dir.deleteFile(io, path);
            }
        }
        try t.expect(model.pending() and session.initial_provider_v2 == null);
        try t.expectEqual(previous, session.bank.?);
        try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
        var trace = try collectPending(h, false);
        defer trace.deinit();
        try t.expect(trace.saw_activated_unacknowledged);
        maximum_preack = @max(maximum_preack, trace.max_preack_inventory);
        const phase = try activation(h, previous);
        const measured = try trace.expectSwitch(h.start_frame, phase.effective_frame, old, fresh);
        evidence.frames += measured.frames;
        evidence.nonzero += measured.nonzero;
        evidence.max_error = @max(evidence.max_error, measured.max_error);
        try t.expectEqual(released_before + 1, model.released_v2.providers);
        try expectReleased(model.released_v2);
        const incoming = h.activeProvider();
        try t.expect(incoming.binding != null);
        try t.expectEqual(@as(usize, 1), incoming.counts.binds);
        try t.expectEqual(@as(usize, f.resource_count), incoming.counts.live);
        try t.expect(!std.meta.eql(old_binding, incoming.binding.?.token));
        try t.expect(!std.meta.eql(initial_binding, incoming.binding.?.token));
        try t.expectEqual(session.bank.?.asset_generation, incoming.binding.?.identity.runtime_generation);
        try t.expect(model.session.? == session and session.owner == owner and session.control == control and session.renderer == renderer);
        try t.expect(owner.owned_streaming.? == service);
        const snapshot = try owner.snapshotV1();
        try t.expectEqual(original.transport_epoch + round + 1, snapshot.transport_epoch);
        const expected_hash = if (round % 2 == 0) b_hash else original.bank_content_hash;
        try t.expectEqualSlices(u8, &expected_hash, &snapshot.bank_content_hash);
        try t.expectEqual(revision, doc.revision);
        try t.expectEqualSlices(u8, draft, doc.source());
        _ = try expectColdHistory(h);
    }
    try t.expectEqual(@as(usize, 4), maximum_preack);
    var inventory: [8]music.MusicRetainedGenerationV1 = undefined;
    const count = try owner.retainedGenerationsV1(&inventory);
    for (inventory[0..count]) |value| try t.expect(value.generation != initial.asset_generation);
    try t.expectError(error.NoResidentRollback, model.rollback(initial.asset_generation));
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    try t.expect(evidence.nonzero > 10000);
    std.debug.print("author stream PCM: {d} frames, max absolute error {e}, tolerance {e}\n", .{ evidence.frames, evidence.max_error, f.Oracle.tolerance });
    try expectClosed(h);
    try t.expectEqual(@as(usize, 5), model.released_v2.providers);
    try t.expectEqual(@as(usize, 5), model.released_v2.counts.binds);
}

test "author streamed unchanged releases only never-bound candidate and preserves actual A PCM" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle = try h.oracle();
    defer oracle.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const old = try session.owner.snapshotV1();
    const provider = h.activeProvider();
    const binding = provider.binding.?.token;
    try h.perform(.resident_publish);
    const candidate = h.candidateProvider();
    try t.expect(candidate != provider and candidate.binding == null);
    var trace = try collectPending(h, false);
    defer trace.deinit();
    try trace.expectOnly(h.start_frame, &oracle);
    try t.expect(model.last_reload.? == .unchanged);
    try t.expect(model.reload_accepted.?.event == .accepted);
    try t.expect(model.reload_terminal.?.event.terminal == .unchanged);
    try t.expectEqual(model.reload_accepted.?.ticket, model.reload_terminal.?.ticket);
    try t.expect(h.activeProvider() == provider);
    try t.expectEqual(binding, provider.binding.?.token);
    try t.expectEqual(@as(usize, 1), model.released_v2.providers);
    try t.expectEqual(@as(usize, 0), model.released_v2.counts.binds);
    const after = try session.owner.snapshotV1();
    try t.expectEqual(old.bank, after.bank);
    try t.expectEqual(old.transport_epoch, after.transport_epoch);
    try t.expectEqualSlices(u8, &old.bank_content_hash, &after.bank_content_hash);
    try t.expect(after.render_frame > old.render_frame);
    try expectSettled(h);
    try expectClosed(h);
    try t.expectEqual(@as(usize, 2), model.released_v2.providers);
    try t.expectEqual(@as(usize, 1), model.released_v2.counts.binds);
}

test "author streamed mode rejects conflicting profile and mixed candidate before runtime admission" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    const model = &h.model.?;
    try model.setSourceMode(.stream_reload_v2);
    try h.validate();
    try t.expect(h.inspector.selectRecord(try h.document(), .{ .table = .states, .id = "explore" }));
    try h.panel();
    try t.expectError(error.SourceConfigLocked, h.perform(.resident_profile));
    // Guard against callers supplying an inconsistent public configuration.
    model.snapshot_profile = .resident_v1;
    try t.expectError(error.UnsupportedStreamPublish, h.perform(.resident_open));
    try t.expect(model.session == null and model.compiled_bytes == null);
    model.snapshot_profile = .stream_direct_v1;
    model.streamed_fill_mode = .rolling_high_watermark;
    try t.expectError(error.UnsupportedStreamPublish, h.perform(.resident_open));
    try t.expect(model.session == null and model.compiled_bytes == null);
    model.streamed_fill_mode = .full_span;
    try h.open();
    var oracle = try h.oracle();
    defer oracle.deinit();
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
    const provider = h.activeProvider();
    const counts = provider.counts;
    try h.replace("storage=\"streaming\"\nlayers={first=0,count=4}", "storage=\"resident\"\nlayers={first=0,count=4}");
    try h.validate();
    var residents: usize = 0;
    for (h.inspector.product.?.product.report().tables.sounds) |sound| if (sound.storage == .resident) {
        residents += 1;
    };
    try t.expectEqual(@as(usize, f.stem_count), residents);
    try t.expectError(error.UnsupportedStreamPublish, h.perform(.resident_publish));
    try t.expect(model.session.? == session and !model.pending() and model.active_slot == null);
    try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(counts, provider.counts);
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqualSlices(u8, &before.bank_content_hash, &(try session.owner.snapshotV1()).bank_content_hash);
    try h.perform(.resident_step);
    var evidence: f.Oracle.Evidence = .{};
    try evidence.expectPcm(&oracle, model.last_pcm_start_frame.?, h.start_frame, &model.last_pcm);
    try expectClosed(h);
}

fn awaitBound(h: *Harness, oracle: *const f.Oracle) !void {
    var evidence: f.Oracle.Evidence = .{};
    for (0..64) |_| {
        const candidate = h.candidateProvider();
        if (candidate.binding != null) {
            try t.expectEqual(@as(usize, 1), candidate.counts.binds);
            try t.expectEqual(@as(usize, f.resource_count), candidate.counts.live);
            return;
        }
        try h.controller.?.tickResident();
        try evidence.expectPcm(oracle, h.model.?.last_pcm_start_frame.?, h.start_frame, &h.model.?.last_pcm);
        try t.expect(h.model.?.pending() and !h.model.?.reload.?.promoted);
    }
    return error.CandidateDidNotBind;
}

test "author streamed Cancel after real bind releases candidate and leaves A audible on same owner" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle = try h.oracle();
    defer oracle.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const provider = h.activeProvider();
    const binding = provider.binding.?.token;
    try h.stageB(tmp.dir);
    try h.perform(.resident_publish);
    const ticket = model.reload.?.ticket;
    try awaitBound(h, &oracle);
    try t.expectError(error.OperationPending, h.perform(.resident_stop));
    try h.perform(.resident_cancel);
    var trace = try collectPending(h, false);
    defer trace.deinit();
    try trace.expectOnly(h.start_frame, &oracle);
    try t.expect(model.last_reload.? == .failed and model.last_reload.?.failed == .cancelled);
    try t.expectEqual(ticket, model.reload_accepted.?.ticket);
    try t.expectEqual(ticket, model.reload_terminal.?.ticket);
    try t.expectEqual(.cancelled, model.reload_terminal.?.event.terminal.rejected);
    try t.expect(h.activeProvider() == provider and model.session.? == session);
    try t.expectEqual(binding, provider.binding.?.token);
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqual(before.transport_epoch, (try session.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(usize, 1), model.released_v2.providers);
    try t.expectEqual(@as(usize, 1), model.released_v2.counts.binds);
    try t.expectEqual(@as(usize, f.resource_count), model.released_v2.counts.opened);
    try expectReleased(model.released_v2);
    try expectSettled(h);
    // Same validated candidate and same playing owner remain usable.
    try h.perform(.resident_publish);
    try h.settle();
    _ = try activation(h, before.bank.?);
    try expectClosed(h);
}

test "author streamed real candidate open failure drains admitted custody without changing A" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle = try h.oracle();
    defer oracle.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const before = try session.owner.snapshotV1();
    const provider = h.activeProvider();
    try h.stageB(tmp.dir);
    try h.perform(.resident_publish);
    const ticket = model.reload.?.ticket;
    h.candidateProvider().fault.fail_open_call = 2;
    var trace = try collectPending(h, true);
    defer trace.deinit();
    try trace.expectOnly(h.start_frame, &oracle);
    try t.expect(model.last_reload.? == .failed);
    try t.expectEqual(.source_unavailable, model.last_reload.?.failed);
    try t.expectEqual(ticket, model.reload_accepted.?.ticket);
    try t.expectEqual(ticket, model.reload_terminal.?.ticket);
    try t.expectEqual(.source_unavailable, model.reload_terminal.?.event.terminal.rejected);
    try t.expect(h.activeProvider() == provider and model.session.? == session);
    try t.expectEqual(before.bank, session.bank);
    try t.expectEqual(before.transport_epoch, (try session.owner.snapshotV1()).transport_epoch);
    try t.expectEqual(@as(usize, 1), model.released_v2.providers);
    try t.expectEqual(@as(usize, 1), model.released_v2.counts.binds);
    try t.expectEqual(@as(usize, 1), model.released_v2.counts.opened);
    try expectReleased(model.released_v2);
    try expectSettled(h);
    try expectClosed(h);
}

test "author streamed outgoing close and unbind faults retain truthful activation until retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle_a = try h.oracle();
    defer oracle_a.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const previous = session.bank.?;
    const outgoing = h.activeProvider();
    const binding = outgoing.binding.?.token;
    outgoing.fault = .{ .fail_close_call = 1, .fail_unbind_call = 1 };
    try h.stageB(tmp.dir);
    var oracle_b = try h.oracle();
    defer oracle_b.deinit();
    try h.perform(.resident_publish);
    const ticket = model.reload.?.ticket;
    var trace = try Trace.init();
    defer trace.deinit();
    var failures: usize = 0;
    for (0..max_turns) |_| {
        if (!model.pending()) break;
        const before = session.renderer.renderFrame();
        h.controller.?.tickResident() catch |err| {
            try t.expectEqual(error.SourceCloseFailed, err);
            failures += 1;
            try t.expect(model.reload.?.promoted and !model.reload.?.acknowledged);
            try t.expectEqual(@as(usize, 0), model.released_v2.providers);
            try t.expectEqual(binding, outgoing.binding.?.token);
            try t.expect(model.last_reload.? == .activated);
            try t.expect((try session.owner.pollReloadV1(ticket)) == .activated);
            try t.expectError(error.DrainPending, session.owner.acknowledgeReloadV1(ticket));
        };
        try trace.capture(h, before);
        try trace.observeCustody(h);
    }
    try t.expectEqual(@as(usize, 2), failures);
    try trace.extendAfterGate(h);
    const phase = try activation(h, previous);
    _ = try trace.expectSwitch(h.start_frame, phase.effective_frame, &oracle_a, &oracle_b);
    try t.expectEqual(@as(usize, 1), model.released_v2.providers);
    try t.expectEqual(model.released_v2.counts.closed + 1, model.released_v2.counts.close_attempts);
    try t.expectEqual(model.released_v2.counts.unbound + 1, model.released_v2.counts.unbind_attempts);
    try expectReleased(model.released_v2);
    try expectClosed(h);
}

test "author streamed Close during bound candidate or after activation drains same owner" {
    for ([_]bool{ false, true }) |after_activation| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        var oracle = try h.oracle();
        defer oracle.deinit();
        const model = &h.model.?;
        const session = model.session.?;
        try h.stageB(tmp.dir);
        try h.perform(.resident_publish);
        try awaitBound(h, &oracle);
        if (after_activation) {
            for (0..max_turns) |_| {
                try h.controller.?.tickResident();
                if (model.reload) |transaction| {
                    if (transaction.promoted) break;
                } else return error.MissingUnacknowledgedActivation;
            }
            try t.expect(model.reload != null and model.reload.?.promoted);
            try t.expect(model.last_reload.? == .activated);
        }
        const reader = session.control.acquireSnapshot();
        var released = false;
        defer if (!released) reader.release();
        try t.expectError(error.DrainPending, h.perform(.resident_close));
        try t.expect(model.session.? == session and model.compiled_bytes != null);
        try t.expect(model.last_close == null and model.pending());
        try t.expectError(error.ResidentCleanupPending, model.deinit(io));
        if (after_activation) try t.expect(model.last_reload.? == .activated);
        reader.release();
        released = true;
        try expectClosed(h);
        try t.expectEqual(@as(usize, 2), model.released_v2.providers);
        if (after_activation) try t.expect(model.last_reload.? == .activated) else try t.expect(model.last_reload.? == .failed);
    }
}

fn expectSameInventory(owner: *music.MusicRuntime, old: []const music.MusicRetainedGenerationV1) !void {
    var values: [8]music.MusicRetainedGenerationV1 = undefined;
    const count = try owner.retainedGenerationsV1(&values);
    try t.expectEqual(old.len, count);
    for (old, values[0..count]) |before, after| {
        try t.expectEqual(before.generation, after.generation);
        try t.expectEqual(before.active, after.active);
        try t.expectEqualSlices(u8, &before.content_hash, &after.content_hash);
    }
}

test "author streamed first Publish and rollback host allocation failures preserve custody and retry" {
    // The real media compiles once per scenario. Every failing host allocation
    // retries on that same live Session and exact validated/retained artifact.
    // MusicRuntime's allocator is never changed; this is host OOM coverage.
    for ([_]bool{ false, true }) |rollback| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        try h.open();
        var oracle_a = try h.oracle();
        defer oracle_a.deinit();
        try h.stageB(tmp.dir);
        var oracle_b = try h.oracle();
        defer oracle_b.deinit();
        if (rollback) {
            const previous = h.model.?.session.?.bank.?;
            try h.perform(.resident_publish);
            try h.settle();
            _ = try activation(h, previous);
        }
        const model = &h.model.?;
        const session = model.session.?;
        const owner_allocator = session.owner.allocator;
        const provider = h.activeProvider();
        const binding = provider.binding.?.token;
        const playing = if (rollback) &oracle_b else &oracle_a;
        var failures: usize = 0;
        var succeeded = false;
        for (0..256) |failure_index| {
            const before = try session.owner.snapshotV1();
            const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
            const frame = session.renderer.renderFrame();
            const pcm = model.last_pcm;
            const released = model.released_v2;
            const counts = provider.counts;
            var inventory: [8]music.MusicRetainedGenerationV1 = undefined;
            const retained = try session.owner.retainedGenerationsV1(&inventory);
            var failing = t.FailingAllocator.init(a, .{ .fail_index = failure_index });
            var closed = false;
            var owns_allocations = false;
            // A successful Record/provider owns this allocator until released.
            // Keep its context alive through real ack and final shutdown.
            defer {
                model.allocator = a;
                failing.fail_index = std.math.maxInt(usize);
                if (!closed and owns_allocations) model.close() catch @panic("author stream OOM cleanup retained owner");
            }
            model.allocator = failing.allocator();
            const admitted = if (h.perform(if (rollback) .resident_rollback else .resident_publish)) |_| blk: {
                owns_allocations = true;
                break :blk true;
            } else |err| blk: {
                model.allocator = a;
                try t.expectEqual(error.OutOfMemory, err);
                try t.expect(failing.has_induced_failure);
                try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                try t.expectEqual(failing.allocations, failing.deallocations);
                try t.expect(!model.pending() and model.reload == null and h.controller.?.requested == null);
                try t.expect(model.session.? == session and h.activeProvider() == provider);
                try t.expectEqual(binding, provider.binding.?.token);
                try t.expectEqual(counts, provider.counts);
                try t.expectEqual(released, model.released_v2);
                try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
                try t.expectEqual(frame, session.renderer.renderFrame());
                try t.expectEqualSlices(f32, &pcm, &model.last_pcm);
                try t.expectEqual(before.bank, session.bank);
                const after = try session.owner.snapshotV1();
                try t.expectEqual(before.transport_epoch, after.transport_epoch);
                try t.expectEqualSlices(u8, &before.bank_content_hash, &after.bank_content_hash);
                try expectSameInventory(session.owner, inventory[0..retained]);
                try expectSettled(h);
                try h.perform(.resident_step);
                var evidence: f.Oracle.Evidence = .{};
                try evidence.expectPcm(playing, model.last_pcm_start_frame.?, h.start_frame, &model.last_pcm);
                failures += 1;
                break :blk false;
            };
            model.allocator = a;
            try t.expectEqual(owner_allocator.ptr, session.owner.allocator.ptr);
            try t.expectEqual(owner_allocator.vtable, session.owner.allocator.vtable);
            if (!admitted) continue;
            succeeded = true;
            try t.expect(!failing.has_induced_failure);
            try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
            try h.settle();
            _ = try activation(h, before.bank.?);
            try t.expect(model.session.? == session);
            try expectClosed(h);
            closed = true;
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try t.expectEqual(failing.allocations, failing.deallocations);
            break;
        }
        try t.expect(succeeded and failures > 0);
    }
}

test "author streamed acknowledged host finalization and Session-null close retry never reuse dead ticket owner" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    const model = &h.model.?;
    const session = model.session.?;
    const previous = session.bank.?;
    try h.stageB(tmp.dir);
    try h.perform(.resident_publish);
    const ticket = model.reload.?.ticket;
    const released_before = model.released_v2.providers;
    // Checked host evidence accounting supplies a reversible post-ack failure.
    // No provider status, rendered PCM or readiness is manufactured.
    model.released_v2.providers = std.math.maxInt(usize);
    defer model.released_v2.providers = if (model.released_v2.providers == std.math.maxInt(usize)) released_before else model.released_v2.providers;
    var reached = false;
    for (0..max_turns) |_| {
        h.controller.?.tickResident() catch |err| {
            try t.expectEqual(error.Overflow, err);
            reached = true;
            break;
        };
    }
    try t.expect(reached and model.pending());
    const transaction = model.reload.?;
    try t.expect(transaction.promoted and transaction.acknowledged);
    try t.expect(model.last_reload.? == .activated);
    try t.expectEqual(model.last_reload.?.activated.bank, session.bank.?);
    try t.expectError(error.StaleResidentTransaction, session.owner.pollReloadV1(ticket));
    try t.expect(model.catalogs[transaction.outgoing_slot].?.provider_v2 != null);
    try t.expectError(error.OperationPending, h.controller.?.action(.resident_publish));
    model.released_v2.providers = released_before;
    try h.settle();
    _ = try activation(h, previous);
    try t.expectEqual(released_before + 1, model.released_v2.providers);
    const released_after = model.released_v2.providers;
    model.released_v2.providers = std.math.maxInt(usize);
    try t.expectError(error.Overflow, h.perform(.resident_close));
    try t.expect(model.session == null and model.last_close != null);
    try t.expect(model.pending() and model.phase == .closing);
    try t.expect(model.catalogs[model.active_slot.?].?.provider_v2 != null);
    try t.expectError(error.ResidentCleanupPending, model.deinit(io));
    try t.expectError(error.OperationPending, h.controller.?.action(.resident_open));
    try t.expectError(error.ResidentCleanupPending, model.open(&h.inspector.product.?, f.state));
    model.released_v2.providers = released_after;
    try expectClosed(h);
    try t.expectEqual(released_after + 1, model.released_v2.providers);
}

// Additional headless input-boundary evidence: these helpers emit ordinary UI
// events and never assign requested, focus, runtime readiness, receipts or PCM.
const ui = @import("sme-ui");
const Pointer = struct {
    h: *Harness,
    sequence: u64 = 0,

    fn send(self: *Pointer, window: u32, payload: @FieldType(ui.input.Event, "payload")) !void {
        self.sequence += 1;
        const event: ui.input.Event = .{
            .window_id = window,
            .timestamp_ns = self.sequence,
            .sequence = self.sequence,
            .session_epoch = self.h.controller.?.dispatcher.epoch,
            .payload = payload,
        };
        try self.h.controller.?.handle(&event);
    }
    fn click(self: *Pointer, window: u32, click_rect: ui.geometry.Rect) !void {
        const point: ui.geometry.Point = .{ .x = click_rect.x + 2, .y = click_rect.y + 2 };
        try self.send(window, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try self.send(window, .{ .pointer_up = .{ .point = point, .button = 1 } });
    }
    fn rect(self: *const Pointer, widget: app.layout.Widget) !ui.geometry.Rect {
        for (app.layout.resident_widgets, self.h.controller.?.layout.residentButtons()) |id, value| {
            if (id == widget) return value;
        }
        return error.ResidentWidgetUnavailable;
    }
    fn press(self: *Pointer, widget: app.layout.Widget) !void {
        try self.click(7, try self.rect(widget));
    }
    fn expectInactiveInputs(self: *Pointer, widget: app.layout.Widget) !void {
        const c = self.h.controller.?;
        const button_rect = try self.rect(widget);
        try self.click(8, button_rect);
        try t.expect(c.requested == null);
        try self.send(7, .{ .focus = false });
        try self.click(7, button_rect);
        try t.expect(c.requested == null);
        try self.send(7, .{ .focus = true });
        c.focusSource();
        for (0..48) |_| {
            if (c.dispatcher.focused == @intFromEnum(widget)) break;
            try self.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
        }
        try t.expectEqual(@intFromEnum(widget), c.dispatcher.focused.?);
        try self.send(8, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
        try self.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
        try self.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = false, .repeat = false } });
        try t.expect(c.requested == null);
    }
    fn perform(self: *Pointer, widget: app.layout.Widget, expected: app.controller.Action) !void {
        try self.press(widget);
        try t.expectEqual(expected, self.h.controller.?.requested.?.action);
        try self.h.controller.?.runRequested(io, .{});
        try t.expect(self.h.controller.?.requested == null);
    }
    fn panel(self: *Pointer) !void {
        for (0..4) |_| {
            if (self.h.inspector.page == .resident) return;
            try self.click(7, self.h.controller.?.layout.inspector_buttons[2]);
        }
        return error.ResidentPanelUnavailable;
    }
    fn open(self: *Pointer) !void {
        const h = self.h;
        const model = &h.model.?;
        try h.validate();
        try t.expect(h.inspector.selectRecord(try h.document(), .{ .table = .states, .id = "explore" }));
        try self.panel();
        try t.expectEqual(.legacy_v1, model.source_mode);
        try self.press(.resident_source_mode);
        try t.expectEqual(.resident_source_mode, h.controller.?.requested.?.action);
        try t.expectEqualStrings("Source change queued", h.controller.?.residentRequestLabel().?);
        try t.expectEqual(.legacy_v1, model.source_mode);
        try t.expect(model.session == null);
        try h.controller.?.runRequested(io, .{});
        try t.expectEqual(.stream_reload_v2, model.source_mode);
        try t.expectEqual(.stream_direct_v1, model.snapshot_profile);
        try t.expectEqual(.full_span, model.streamed_fill_mode);
        try self.press(.resident_open);
        try t.expectEqual(.resident_open, h.controller.?.requested.?.action);
        try t.expect(model.session == null);
        try h.controller.?.runRequested(io, .{});
        try h.settle();
        const session = model.session.?;
        try t.expectEqual(.stream_reload_v2, session.source_mode);
        try t.expectEqual(.release_profile, session.owned_config.value.streaming_reservation);
        const start = model.start_receipt orelse return error.MissingInitialStartReceipt;
        try t.expect(start.event == .terminal and start.event.terminal == .executed);
        h.start_frame = start.event.terminal.executed.effective_frame;
        try t.expectEqual(.playing, (try session.owner.snapshotV1()).state);
        try t.expectEqual(@as(usize, f.resource_count), h.activeProvider().counts.live);
        try t.expectEqual(@as(usize, 1), h.activeProvider().counts.binds);
        try t.expectEqual(@as(usize, 0), session.provider.counts.opened);
        try h.expectPosition();
        try expectSettled(h);
    }
};

test "author pointer source Open Publish Rollback preserve exact real A B fresh A PCM and provider custody" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    var pointer: Pointer = .{ .h = h };
    try pointer.open();
    var oracle_a = try h.oracle();
    defer oracle_a.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const owner = session.owner;
    const renderer = session.renderer;
    const control = session.control;
    const service = owner.owned_streaming.?;
    const initial = session.bank.?;
    const original = try owner.snapshotV1();
    try h.stageB(tmp.dir);
    var oracle_b = try h.oracle();
    defer oracle_b.deinit();
    const b_hash = h.inspector.product.?.product.report().content_hash.?;
    const doc = try h.document();
    const draft = try a.dupe(u8, doc.source());
    defer a.free(draft);
    const revision = doc.revision;
    for (0..2) |round| {
        const previous = session.bank.?;
        const outgoing = h.activeProvider();
        const binding = outgoing.binding.?.token;
        const released_before = model.released_v2.providers;
        const widget: app.layout.Widget = if (round == 0) .resident_publish else .resident_rollback;
        const action_value: app.controller.Action = if (round == 0) .resident_publish else .resident_rollback;
        if (round == 1) try t.expectEqual(initial.asset_generation, try model.rollbackTarget());
        try pointer.expectInactiveInputs(widget);
        try t.expect(!model.pending());
        try t.expectEqual(previous, session.bank.?);
        try t.expect(h.activeProvider() == outgoing);
        try pointer.press(widget);
        try t.expectEqual(action_value, h.controller.?.requested.?.action);
        try t.expectEqualStrings(if (round == 0) "Publish queued" else "Rollback queued", h.controller.?.residentRequestLabel().?);
        try t.expect(!model.pending());
        try t.expectEqual(previous, session.bank.?);
        try t.expect(h.activeProvider() == outgoing);
        try t.expectError(error.OperationPending, pointer.press(widget));
        try t.expectEqual(action_value, h.controller.?.requested.?.action);
        try h.controller.?.runRequested(io, .{});
        try t.expect(model.pending());
        try t.expectEqual(previous, session.bank.?);
        try t.expectError(error.OperationPending, pointer.press(widget));
        var trace = try collectPointerPending(h, round == 1);
        defer trace.deinit();
        try t.expect(trace.saw_activated_unacknowledged);
        const phase = try activation(h, previous);
        _ = try trace.expectSwitch(h.start_frame, phase.effective_frame, if (round == 0) &oracle_a else &oracle_b, if (round == 0) &oracle_b else &oracle_a);
        try t.expectEqual(released_before + 1, model.released_v2.providers);
        try expectReleased(model.released_v2);
        try t.expect(h.activeProvider().binding != null);
        try t.expect(!std.meta.eql(binding, h.activeProvider().binding.?.token));
        try t.expectEqual(@as(usize, f.resource_count), h.activeProvider().counts.live);
        try t.expectEqual(@as(usize, 1), h.activeProvider().counts.binds);
        try t.expectEqual(session.bank.?.asset_generation, h.activeProvider().binding.?.identity.runtime_generation);
        try t.expect(model.session.? == session and session.owner == owner and session.renderer == renderer and session.control == control);
        try t.expect(owner.owned_streaming.? == service);
        const snapshot = try owner.snapshotV1();
        try t.expectEqual(original.transport_epoch + round + 1, snapshot.transport_epoch);
        const expected_hash = if (round == 0) b_hash else original.bank_content_hash;
        try t.expectEqualSlices(u8, &expected_hash, &snapshot.bank_content_hash);
        try t.expectEqual(revision, doc.revision);
        try t.expectEqualSlices(u8, draft, doc.source());
        _ = try expectColdHistory(h);
    }
    try t.expect(session.bank.?.asset_generation > initial.asset_generation);
    try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
    try expectClosed(h);
    try t.expectEqual(@as(usize, 3), model.released_v2.providers);
    try t.expectEqual(@as(usize, 3), model.released_v2.counts.binds);
}

fn collectPointerPending(h: *Harness, rollback: bool) !Trace {
    var trace = try Trace.init();
    errdefer trace.deinit();
    var saw_waiting = false;
    for (0..max_turns) |_| {
        const model = &h.model.?;
        if (!model.pending()) {
            try t.expect(saw_waiting);
            var label: [180]u8 = undefined;
            const completed = try model.row(5, &label);
            try t.expect(std.mem.startsWith(u8, completed, "Activated generation "));
            try t.expect(std.mem.indexOf(u8, completed, "real frame") != null);
            try trace.extendAfterGate(h);
            return trace;
        }
        const transaction = model.reload orelse return error.MissingPointerReload;
        var label: [180]u8 = undefined;
        const text = try model.row(5, &label);
        if (transaction.promoted and !transaction.acknowledged) {
            try t.expectEqualStrings("Activated; awaiting ack", text);
            try t.expect(model.last_reload.? == .activated);
            saw_waiting = true;
        } else if (transaction.acknowledged) {
            try t.expectEqualStrings(if (rollback) "Rollback finalizing" else "Publish finalizing", text);
        } else {
            try t.expectEqualStrings(if (rollback) "Rollback pending" else "Publish pending", text);
        }
        const before = model.session.?.renderer.renderFrame();
        try h.controller.?.tickResident();
        try trace.capture(h, before);
        try trace.observeCustody(h);
    }
    return error.AuthorPointerReloadDidNotSettle;
}

test "author pointer source mode stays unchanged while running and real cleanup retains a reader" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    var pointer: Pointer = .{ .h = h };
    try pointer.open();
    const model = &h.model.?;
    const session = model.session.?;
    const provider = h.activeProvider();
    const bank = session.bank.?;
    const before = try session.owner.snapshotV1();
    const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
    try pointer.press(.resident_source_mode);
    try t.expectEqual(.resident_source_mode, h.controller.?.requested.?.action);
    try t.expectError(error.SourceConfigLocked, h.controller.?.runRequested(io, .{}));
    try t.expectEqual(.stream_reload_v2, model.source_mode);
    try t.expectEqual(.stream_direct_v1, model.snapshot_profile);
    try t.expectEqual(.full_span, model.streamed_fill_mode);
    try t.expect(model.session.? == session and h.activeProvider() == provider);
    try t.expectEqual(bank, session.bank.?);
    try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(before, try session.owner.snapshotV1());
    const reader = session.control.acquireSnapshot();
    var released = false;
    defer if (!released) reader.release();
    try t.expectError(error.DrainPending, pointer.perform(.resident_close, .resident_close));
    try t.expect(model.session.? == session and model.phase == .closing and model.pending());
    try t.expectError(error.OperationPending, pointer.press(.resident_source_mode));
    try t.expect(h.controller.?.requested == null);
    try t.expectEqual(.stream_reload_v2, model.source_mode);
    try t.expectEqual(.stream_direct_v1, model.snapshot_profile);
    try t.expectEqual(.full_span, model.streamed_fill_mode);
    try t.expect(model.session.? == session and h.activeProvider() == provider);
    reader.release();
    released = true;
    try expectClosed(h);
    try pointer.perform(.resident_source_mode, .resident_source_mode);
    try t.expectEqual(.legacy_v1, model.source_mode);
    try t.expect(model.session == null);
}

test "author source pointer and keyboard honor window focus repetition IME modal and queued revision guards" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    var pointer: Pointer = .{ .h = h };
    const c = h.controller.?;
    const model = &h.model.?;
    try pointer.panel();
    const source_rect = try pointer.rect(.resident_source_mode);
    try pointer.click(8, source_rect);
    try t.expect(c.requested == null);
    try pointer.send(7, .{ .focus = false });
    try pointer.click(7, source_rect);
    try t.expect(c.requested == null);
    try pointer.send(7, .{ .focus = true });
    try pointer.press(.resident_source_mode);
    try t.expectEqual(.resident_source_mode, c.requested.?.action);
    try t.expectError(error.OperationPending, pointer.press(.resident_source_mode));
    try t.expectEqual(.legacy_v1, model.source_mode);
    try c.runRequested(io, .{});
    try t.expectEqual(.stream_reload_v2, model.source_mode);
    c.focusSource();
    for (0..48) |_| {
        if (c.dispatcher.focused == @intFromEnum(app.layout.Widget.resident_source_mode)) break;
        try pointer.send(7, .{ .key = .{ .code = 43, .scan = 43, .modifiers = .{}, .down = true, .repeat = false } });
    }
    try t.expectEqual(@intFromEnum(app.layout.Widget.resident_source_mode), c.dispatcher.focused.?);
    try pointer.send(8, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try pointer.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try t.expect(c.requested == null);
    try pointer.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try t.expectEqual(.resident_source_mode, c.requested.?.action);
    try c.runRequested(io, .{});
    try t.expectEqual(.legacy_v1, model.source_mode);
    c.focusSource();
    try c.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .verified_native_close);
    try pointer.send(7, .{ .composition = try ui.input.Text.init("中文") });
    for ([_]app.controller.Action{ .resident_source_mode, .resident_publish, .resident_rollback }) |action_value| {
        try t.expectError(error.CompositionActive, c.action(action_value));
    }
    try t.expect(c.requested == null);
    _ = c.dispatcher.cancelComposition();
    try h.replace("# Stable four-stem reload A", "# Edited four-stem reload A");
    try c.action(.close);
    try t.expect(c.modal_close);
    for ([_]app.layout.Widget{ .resident_source_mode, .resident_publish, .resident_rollback }, [_]app.controller.Action{ .resident_source_mode, .resident_publish, .resident_rollback }) |widget, action_value| {
        try pointer.press(widget);
        try t.expect(c.requested == null);
        try t.expectError(error.ModalCapture, c.action(action_value));
    }
    try c.action(.cancel_close);
    try pointer.press(.resident_source_mode);
    try h.replace("# Edited four-stem reload A", "# Newer four-stem reload A");
    try t.expectError(error.StaleRevision, c.runRequested(io, .{}));
    try t.expectEqual(.legacy_v1, model.source_mode);
    try t.expect(c.requested == null and model.session == null);
    const revision = (try h.document()).revision;
    try pointer.press(.resident_source_mode);
    try t.expectEqual(.legacy_v1, c.requested.?.expected_source_mode.?);
    try t.expectEqual(.stream_reload_v2, c.requested.?.source_mode.?);
    // A second legitimate closed-session configuration caller changes the
    // mode after queueing. Use the public setter, never mutate request/state.
    try model.setSourceMode(.stream_reload_v2);
    try t.expectError(error.StaleSourceMode, c.runRequested(io, .{}));
    try t.expectEqual(.stream_reload_v2, model.source_mode);
    try t.expectEqual(.stream_direct_v1, model.snapshot_profile);
    try t.expectEqual(.full_span, model.streamed_fill_mode);
    try t.expectEqual(revision, (try h.document()).revision);
    try t.expect(c.requested == null and model.session == null);
    try pointer.perform(.resident_source_mode, .resident_source_mode);
    try t.expectEqual(.legacy_v1, model.source_mode);
}

test "author pointer Publish rejects stale draft and genuine same revision recompiled artifact before admission" {
    for ([_]bool{ false, true }) |artifact_change| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const h = try Harness.create(tmp.dir);
        defer h.deinit();
        var pointer: Pointer = .{ .h = h };
        try pointer.open();
        var oracle_a = try h.oracle();
        defer oracle_a.deinit();
        try h.stageB(tmp.dir);
        const model = &h.model.?;
        const session = model.session.?;
        const before = try session.owner.snapshotV1();
        const provider = h.activeProvider();
        const counts = provider.counts;
        const next_ticket = session.owner.ingress.next_ticket.load(.acquire);
        try pointer.press(.resident_publish);
        try t.expectEqual(.resident_publish, h.controller.?.requested.?.action);
        if (artifact_change) {
            const queued_hash = h.inspector.product.?.receipt.artifact_hash;
            const doc = try h.document();
            const revision = doc.revision;
            // Ordinary compiler options change the serialized seek table. The
            // real pinned WAVs and source document are completely unchanged.
            var request = try h.workspace.begin(h.id, revision, .validate);
            defer request.deinit();
            try request.runForInspection(io, .{ .seek_interval_frames = 24_000 });
            _ = try h.workspace.finish(&request);
            try h.inspector.adopt(&request, doc);
            try t.expectEqual(revision, doc.revision);
            try t.expect(h.inspector.product.?.current(doc));
            try t.expect(!std.mem.eql(u8, &queued_hash, &h.inspector.product.?.receipt.artifact_hash));
            try t.expectError(error.CompiledIdentityMismatch, h.controller.?.runRequested(io, .{}));
        } else {
            try h.replace("# Stable four-stem reload A", "# New draft after pointer Publish");
            try t.expectError(error.StaleRevision, h.controller.?.runRequested(io, .{}));
            // A new click cannot queue the previous revision's compiled bank.
            try t.expectError(error.StaleRevision, pointer.press(.resident_publish));
        }
        try t.expect(h.controller.?.requested == null and !model.pending());
        try t.expect(model.session.? == session and h.activeProvider() == provider);
        try t.expectEqual(counts, provider.counts);
        try t.expectEqual(next_ticket, session.owner.ingress.next_ticket.load(.acquire));
        try t.expectEqual(before, try session.owner.snapshotV1());
        try expectSettled(h);
        try pointer.perform(.resident_step, .resident_step);
        var evidence: f.Oracle.Evidence = .{};
        try evidence.expectPcm(&oracle_a, model.last_pcm_start_frame.?, h.start_frame, &model.last_pcm);
        try expectClosed(h);
    }
}

test "author real frame preserves offline controls and disabled appended selector within complete geometry and budget" {
    const render = @import("sme-ui-renderer");
    const view = @import("sme-author-app-host").view;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    var pointer: Pointer = .{ .h = h };
    try h.validate();
    try t.expect(h.inspector.selectRecord(try h.document(), .{ .table = .states, .id = "explore" }));
    try pointer.panel();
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
    var frame: view.Frame = .{
        .atlas = &atlas,
        .quads = quads,
        .hits = hits,
        .metrics = try ui.geometry.Metrics.init(.{ .x = 960, .y = 640 }, .{ .x = 960, .y = 640 }, 1),
    };
    try t.expectEqual(@as(usize, 16), app.layout.resident_widgets.len);
    try t.expectEqual(.resident_source_mode, app.layout.resident_widgets[12]);
    try t.expectEqual(.resident_publish, app.layout.resident_widgets[13]);
    try t.expectEqual(.resident_rollback, app.layout.resident_widgets[14]);
    try t.expectEqual(.resident_session_mode, app.layout.resident_widgets[15]);
    try t.expect(@intFromEnum(app.layout.Widget.resident_source_mode) > @intFromEnum(app.layout.Widget.state_delete));
    try t.expect(@intFromEnum(app.layout.Widget.resident_session_mode) > @intFromEnum(app.layout.Widget.resident_rollback));
    const minimum_height = app.layout.resident_state_y + 26 + 100;
    try t.expectEqual(@as(f32, 612), minimum_height);
    for ([_]ui.geometry.Point{ .{ .x = 960, .y = 640 }, .{ .x = 720, .y = minimum_height } }) |size| {
        try pointer.send(7, .{ .resize = size });
        frame.metrics = try ui.geometry.Metrics.init(size, size, 1);
        _ = try frame.buildRecovering(c, "headless pointer controls");
        try t.expect(frame.resident_budget_complete and !c.resident_render_suspended);
        try t.expect(c.layout.residentFits());
        try t.expectEqual(@as(usize, 24), c.registry.len);
        const rects = c.layout.residentButtons();
        for (app.layout.resident_widgets, rects, 0..) |widget, rect, index| {
            const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
            // This offline harness has no attached live model. Only the new
            // selector lacks a hit target; all fifteen old controls remain.
            if (widget == .resident_session_mode) {
                try t.expect(c.live == null and c.registry.hit(point) == null);
            } else try t.expectEqual(@intFromEnum(widget), c.registry.hit(point).?);
            try t.expect(rect.x >= c.layout.inspector.x and rect.y >= c.layout.inspector.y);
            try t.expect(rect.x + rect.w <= c.layout.inspector.x + c.layout.inspector.w);
            try t.expect(rect.y + rect.h <= c.layout.inspector.y + c.layout.inspector.h);
            if (index < 12) {
                const width = (c.layout.inspector.w - 16) / 3;
                const original: ui.geometry.Rect = .{
                    .x = c.layout.inspector.x + @as(f32, @floatFromInt(index % 3)) * (width + 8),
                    .y = c.layout.inspector.y + 38 + @as(f32, @floatFromInt(index / 3)) * 34,
                    .w = width,
                    .h = 30,
                };
                try t.expectEqual(original, rect);
                try t.expectEqual(@intFromEnum(app.layout.Widget.resident_open) + index, @intFromEnum(widget));
            }
        }
        try t.expectEqual(c.layout.inspector.w, rects[12].w);
        try t.expectEqual(c.layout.inspector.y + 174, rects[12].y);
        // Source and Publish/Rollback retain their original 0..14 positions.
        const publish_width = (c.layout.inspector.w - 8) / 2;
        for (rects[13..15], 0..) |rect, index| {
            const original: ui.geometry.Rect = .{
                .x = c.layout.inspector.x + @as(f32, @floatFromInt(index)) * (publish_width + 8),
                .y = c.layout.inspector.y + 208,
                .w = publish_width,
                .h = 30,
            };
            try t.expectEqual(original, rect);
        }
        try t.expectEqual(rects[13].y, rects[14].y);
        try t.expect(rects[12].y + rects[12].h <= rects[13].y);
        try t.expect(rects[13].x + rects[13].w < rects[14].x);
        try t.expect(rects[14].y + rects[14].h <= rects[15].y);
        try t.expectEqual(c.layout.inspector.w, rects[15].w);
        try t.expect(rects[15].y + rects[15].h <= c.layout.inspector.y + app.layout.resident_rows_y);
        var scratch: [ui.font.max_raster_bytes]u8 = undefined;
        for ([_][]const u8{ "Source: Legacy V1", "Source: Stream V2", "Publish", "Rollback" }, [_]usize{ 12, 12, 13, 14 }) |text, index| {
            var width: f32 = 0;
            for (text) |byte| width += (try font.rasterize(byte, 16, &scratch)).advance;
            try t.expect(width <= rects[index].w - 6);
        }
        var label: [160]u8 = undefined;
        for ([_][]const u8{ try h.model.?.row(7, &label), "Activated; awaiting ack", "Rollback finalizing", "Source change queued" }) |text| {
            var width: f32 = 0;
            for (text) |byte| width += (try font.rasterize(byte, 16, &scratch)).advance;
            try t.expect(width <= c.layout.inspector.w - 8);
        }
    }
    try t.expectEqual(@as(f32, 512), c.layout.inspector.h);
    // A press started before the panel disappears must not activate when a
    // later frame restores its rectangle and the pointer is finally released.
    for ([_]app.layout.Widget{ .resident_source_mode, .resident_publish, .resident_rollback }) |widget| {
        const rect = try pointer.rect(widget);
        const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
        try pointer.send(7, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
        try t.expectEqual(@intFromEnum(widget), c.pressed.?);
        frame.quads = quads[0..1024];
        _ = try frame.buildRecovering(c, "headless pointer controls");
        try t.expect(c.resident_render_suspended and !frame.resident_budget_complete);
        try t.expect(c.pressed == null);
        try t.expect(c.dispatcher.focused != @intFromEnum(widget));
        for (app.layout.resident_widgets) |id| {
            for (c.registry.nodes[0..c.registry.len]) |node| try t.expect(node.id != @intFromEnum(id));
        }
        try t.expect(c.registry.hit(point) == null);
        frame.quads = quads;
        _ = try frame.buildRecovering(c, "headless pointer controls");
        try t.expect(frame.resident_budget_complete and !c.resident_render_suspended);
        try pointer.send(7, .{ .pointer_up = .{ .point = point, .button = 1 } });
        try pointer.send(7, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
        try t.expect(c.requested == null);
    }
    for ([_]ui.geometry.Point{ .{ .x = 720, .y = minimum_height - 1 }, .{ .x = 719, .y = minimum_height } }) |size| {
        try pointer.send(7, .{ .resize = size });
        frame.metrics = try ui.geometry.Metrics.init(size, size, 1);
        _ = try frame.buildRecovering(c, "headless pointer controls");
        try t.expect(!c.layout.residentFits());
        for (app.layout.resident_widgets) |id| {
            for (c.registry.nodes[0..c.registry.len]) |node| try t.expect(node.id != @intFromEnum(id));
        }
        for ([_]app.controller.Action{ .resident_source_mode, .resident_publish, .resident_rollback }) |action_value| {
            try t.expectError(error.ResidentPanelHidden, c.action(action_value));
        }
        try t.expect(c.requested == null and h.model.?.session == null);
    }
}

// One finite, continuously playing author session. Fault retries below delay
// outgoing retirement; they do not simulate slow reads or decoder latency.
const SustainedStream = struct {
    ticks: usize = 0,
    operation_ticks: usize = 0,
    measured_start: u64 = 0,
    next_frame: u64 = 0,
    stable_quanta: usize = 0,
    tickets: usize = 0,
    activations: usize = 0,
    previous_ticket: ?music.MusicRequestTicketV1 = null,
    retirement_failures: usize = 0,
    max_catalog_bytes: u64 = 0,
    max_inventory: usize = 0,
    max_bound_providers: usize = 0,
    max_live_sources: usize = 0,
    evidence: f.Oracle.Evidence = .{},
    const tick_limit = 12000 + 16 * max_turns + 8 * 4;
    const frame_limit: u64 = 28416 * runtime.quantum_frames;
    const Sample = struct {
        owner_bytes: u64,
        catalog_bytes: u64,
        service_bytes: u64,
        native_bytes: u64,
        inventory: usize,
    };
    fn resources(self: *SustainedStream, h: *Harness) !void {
        const model = &h.model.?;
        var bytes: u64 = 0;
        var bound_providers: usize = 0;
        var live_sources: usize = 0;
        if (model.session.?.initial_provider_v2) |provider| {
            bound_providers += @intFromBool(provider.binding != null);
            live_sources += provider.counts.live;
        }
        for (model.catalogs) |entry| if (entry) |record| {
            bytes = try std.math.add(u64, bytes, try record.storageBytesForMode(.stream_reload_v2));
            if (record.provider_v2) |provider| {
                bound_providers += @intFromBool(provider.binding != null);
                live_sources += provider.counts.live;
            }
        };
        // This is the actual author catalog/provider subset, not process RSS,
        // scratch allocation peaks or the compatibility metadata provider.
        try t.expect(bytes <= resident.publish_support.host_byte_limit);
        self.max_catalog_bytes = @max(self.max_catalog_bytes, bytes);
        try t.expect(bound_providers <= 2 and live_sources <= 2 * f.resource_count);
        self.max_bound_providers = @max(self.max_bound_providers, bound_providers);
        self.max_live_sources = @max(self.max_live_sources, live_sources);
        var inventory: [8]music.MusicRetainedGenerationV1 = undefined;
        const count = try model.session.?.owner.retainedGenerationsV1(&inventory);
        try t.expect(count <= resident.publish_support.record_capacity);
        self.max_inventory = @max(self.max_inventory, count);
    }
    fn budget(self: *SustainedStream, h: *Harness, operation: bool) !void {
        self.ticks += 1;
        try t.expect(self.ticks <= tick_limit);
        if (operation) {
            self.operation_ticks += 1;
            try t.expect(self.operation_ticks <= max_turns);
        }
        const after = h.model.?.session.?.renderer.renderFrame();
        if (after != self.next_frame) {
            try t.expectEqual(self.next_frame + runtime.quantum_frames, after);
            try t.expectEqual(self.next_frame, h.model.?.last_pcm_start_frame.?);
            self.next_frame = after;
        }
        try t.expect(after - self.measured_start <= frame_limit);
        try self.resources(h);
    }
    fn sample(self: *SustainedStream, h: *Harness) !Sample {
        try expectSettled(h);
        try expectReleased(h.model.?.released_v2);
        try self.resources(h);
        const owner = h.model.?.session.?.owner;
        const usage = try owner.memoryUsageV1();
        try t.expect(!usage.worker_allocations_unobserved);
        var bytes: u64 = 0;
        for (h.model.?.catalogs) |entry| if (entry) |record| {
            bytes += try record.storageBytesForMode(.stream_reload_v2);
        };
        const count = try expectColdHistory(h);
        const provider = h.activeProvider();
        try t.expect(provider.binding != null);
        try t.expectEqual(@as(usize, f.resource_count), provider.counts.live);
        try t.expectEqual(@as(usize, 1), provider.counts.binds);
        try t.expectEqual(@as(u64, 0), (try owner.snapshotV1()).stream_fault_count);
        try h.expectPosition();
        return .{ .owner_bytes = usage.observedRetainedBytes(), .catalog_bytes = bytes, .service_bytes = usage.stream_service_bytes, .native_bytes = usage.stream_native_bytes, .inventory = count };
    }
    fn stableLoop(self: *SustainedStream, h: *Harness, oracle: *const f.Oracle) !void {
        const began = h.model.?.session.?.renderer.renderFrame();
        const end = began + f.loop_frames;
        while (h.model.?.session.?.renderer.renderFrame() < end) {
            const before = h.model.?.session.?.renderer.renderFrame();
            try h.perform(.resident_step);
            try t.expectEqual(before + runtime.quantum_frames, h.model.?.session.?.renderer.renderFrame());
            try self.budget(h, false);
            self.stable_quanta += 1;
            try self.evidence.expectPcm(oracle, h.model.?.last_pcm_start_frame.?, h.start_frame, &h.model.?.last_pcm);
            try h.expectPosition();
        }
        try t.expectEqual(end, h.model.?.session.?.renderer.renderFrame());
    }
    fn bound(self: *SustainedStream, h: *Harness, oracle: *const f.Oracle) !void {
        for (0..64) |_| {
            if (h.candidateProvider().binding != null) {
                try t.expectEqual(@as(usize, f.resource_count), h.candidateProvider().counts.live);
                return;
            }
            const before = h.model.?.session.?.renderer.renderFrame();
            try h.controller.?.tickResident();
            try self.budget(h, true);
            if (h.model.?.session.?.renderer.renderFrame() != before)
                try self.evidence.expectPcm(oracle, h.model.?.last_pcm_start_frame.?, h.start_frame, &h.model.?.last_pcm);
            try t.expect(h.model.?.pending() and !h.model.?.reload.?.promoted);
        }
        return error.CandidateDidNotBind;
    }
    fn collect(self: *SustainedStream, h: *Harness, trace: *Trace, allow_open_failure: bool, allow_retirement_failure: bool) !void {
        const released_before = h.model.?.released_v2.providers;
        trace.count = 0;
        trace.saw_activated_unacknowledged = false;
        trace.max_preack_inventory = 0;
        for (0..max_turns) |_| {
            if (!h.model.?.pending()) break;
            const before = h.model.?.session.?.renderer.renderFrame();
            h.controller.?.tickResident() catch |err| {
                if (allow_open_failure and err == error.ReloadFailed) {} else if (allow_retirement_failure and err == error.SourceCloseFailed) {
                    self.retirement_failures += 1;
                    const transaction = h.model.?.reload.?;
                    try t.expect(transaction.promoted and !transaction.acknowledged);
                    try t.expect(h.model.?.last_reload.? == .activated);
                    const outgoing = h.model.?.catalogs[transaction.outgoing_slot].?.provider_v2.?;
                    try t.expect(outgoing.binding != null);
                    try t.expectEqual(released_before, h.model.?.released_v2.providers);
                    var label: [128]u8 = undefined;
                    try t.expectEqualStrings("Activated; awaiting ack", try h.model.?.row(5, &label));
                    try t.expectError(error.DrainPending, h.model.?.session.?.owner.acknowledgeReloadV1(transaction.ticket));
                } else return err;
            };
            try self.budget(h, true);
            try trace.capture(h, before);
            try trace.observeCustody(h);
        }
        try t.expect(!h.model.?.pending());
        if (h.model.?.last_reload.? == .activated) {
            try t.expect(h.model.?.last_error == null);
            const end = h.model.?.last_reload.?.activated.phase.effective_frame + 1024;
            for (0..4) |_| {
                if (h.model.?.session.?.renderer.renderFrame() >= end) break;
                const before = h.model.?.session.?.renderer.renderFrame();
                try h.perform(.resident_step);
                try self.budget(h, false);
                try trace.capture(h, before);
            }
            try t.expect(h.model.?.session.?.renderer.renderFrame() >= end);
        }
    }
    fn mergeEvidence(self: *SustainedStream, evidence: f.Oracle.Evidence) void {
        self.evidence.frames += evidence.frames;
        self.evidence.nonzero += evidence.nonzero;
        self.evidence.max_error = @max(self.evidence.max_error, evidence.max_error);
    }
    fn only(self: *SustainedStream, h: *Harness, trace: *const Trace, oracle: *const f.Oracle) !void {
        for (trace.quanta[0..trace.count]) |quantum|
            try self.evidence.expectPcm(oracle, quantum.frame, h.start_frame, &quantum.pcm);
        try t.expect(trace.count > 0);
    }
    fn receipt(self: *SustainedStream, h: *Harness, ticket: music.MusicRequestTicketV1) !void {
        if (self.previous_ticket) |previous| try t.expect(!std.meta.eql(previous, ticket));
        self.previous_ticket = ticket;
        try t.expectEqual(ticket, h.model.?.reload_accepted.?.ticket);
        try t.expectEqual(ticket, h.model.?.reload_terminal.?.ticket);
        self.tickets += 1;
    }
};

test "author finite continuous four rounds recover cancel open failure and delayed retirement on one owner" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir);
    defer h.deinit();
    try h.open();
    var oracle_a = try h.oracle();
    defer oracle_a.deinit();
    try h.stageB(tmp.dir);
    var oracle_b = try h.oracle();
    defer oracle_b.deinit();
    const model = &h.model.?;
    const session = model.session.?;
    const owner = session.owner;
    const control = session.control;
    const renderer = session.renderer;
    const service = owner.owned_streaming.?;
    const initial = try owner.snapshotV1();
    const first_ticket = owner.ingress.next_ticket.load(.acquire);
    var stress: SustainedStream = .{ .measured_start = renderer.renderFrame(), .next_frame = renderer.renderFrame() };
    var trace = try Trace.init(); // One fixed allocation, reused for all tickets.
    defer trace.deinit();
    var plateau: ?SustainedStream.Sample = null;
    for (0..4) |round| {
        try stress.stableLoop(h, &oracle_a);
        const old = session.bank.?;
        const before_requests = try owner.snapshotV1();
        const provider = h.activeProvider();
        const binding = provider.binding.?.token;
        const released = model.released_v2.providers;
        stress.operation_ticks = 0;
        try h.perform(.resident_publish);
        const cancelled = model.reload.?.ticket;
        try stress.bound(h, &oracle_a);
        try h.perform(.resident_cancel);
        try stress.collect(h, &trace, false, false);
        try stress.only(h, &trace, &oracle_a);
        try stress.receipt(h, cancelled);
        try t.expect(model.last_reload.? == .failed and model.last_reload.?.failed == .cancelled);
        try t.expectEqual(.cancelled, model.reload_terminal.?.event.terminal.rejected);
        try t.expectEqual(old, session.bank.?);
        const preserved = try owner.snapshotV1();
        try t.expectEqual(before_requests.transport_epoch, preserved.transport_epoch);
        try t.expectEqualSlices(u8, &before_requests.bank_content_hash, &preserved.bank_content_hash);
        try t.expect(h.activeProvider() == provider);
        try t.expectEqual(binding, provider.binding.?.token);
        try t.expectEqual(released + 1, model.released_v2.providers);
        const after_cancel = try stress.sample(h);
        stress.operation_ticks = 0;
        try h.perform(.resident_publish);
        const failed = model.reload.?.ticket;
        try t.expect(!std.meta.eql(cancelled, failed));
        h.candidateProvider().fault.fail_open_call = 2;
        try stress.collect(h, &trace, true, false);
        try stress.only(h, &trace, &oracle_a);
        try stress.receipt(h, failed);
        try t.expect(model.last_reload.? == .failed and model.last_reload.?.failed == .source_unavailable);
        try t.expectEqual(.source_unavailable, model.reload_terminal.?.event.terminal.rejected);
        try t.expectEqual(old, session.bank.?);
        const preserved_after_failure = try owner.snapshotV1();
        try t.expectEqual(before_requests.transport_epoch, preserved_after_failure.transport_epoch);
        try t.expectEqualSlices(u8, &before_requests.bank_content_hash, &preserved_after_failure.bank_content_hash);
        try t.expect(h.activeProvider() == provider);
        try t.expectEqual(binding, provider.binding.?.token);
        try t.expectEqual(released + 2, model.released_v2.providers);
        try t.expectEqual(after_cancel, try stress.sample(h));
        // Retry on the same owner after both failures. Exercise real outgoing
        // close/unbind retry, with truthful activation before acknowledgement.
        provider.fault = .{ .fail_close_call = 1, .fail_unbind_call = 1 };
        stress.operation_ticks = 0;
        try h.perform(.resident_publish);
        const published = model.reload.?.ticket;
        try t.expect(!std.meta.eql(failed, published));
        try stress.collect(h, &trace, false, true);
        try stress.receipt(h, published);
        const forward = try activation(h, old);
        stress.mergeEvidence(try trace.expectSwitch(h.start_frame, forward.effective_frame, &oracle_a, &oracle_b));
        try t.expect(trace.saw_activated_unacknowledged);
        stress.activations += 1;
        _ = try stress.sample(h);
        try stress.stableLoop(h, &oracle_b);
        const b = session.bank.?;
        stress.operation_ticks = 0;
        try h.perform(.resident_rollback);
        const rolled_back = model.reload.?.ticket;
        try t.expect(!std.meta.eql(published, rolled_back));
        try stress.collect(h, &trace, false, false);
        try stress.receipt(h, rolled_back);
        const reverse = try activation(h, b);
        stress.mergeEvidence(try trace.expectSwitch(h.start_frame, reverse.effective_frame, &oracle_b, &oracle_a));
        try t.expect(trace.saw_activated_unacknowledged);
        stress.activations += 1;
        const sample = try stress.sample(h);
        // After a full cycle the saturated catalog is A/B/A each time. Compare
        // equivalent settled states only; cold A/B history sizes can differ.
        try t.expectEqual(@as(usize, 3), sample.inventory);
        if (plateau) |previous| try t.expectEqual(previous, sample) else plateau = sample;
        try t.expectEqual(released + 4, model.released_v2.providers);
        try t.expectEqual(initial.transport_epoch + (round + 1) * 2, (try owner.snapshotV1()).transport_epoch);
        try t.expect(model.session.? == session and session.owner == owner and session.control == control and session.renderer == renderer);
        try t.expect(owner.owned_streaming.? == service);
    }
    try t.expectEqual(@as(usize, 12000), stress.stable_quanta);
    try t.expectEqual(@as(usize, 16), stress.tickets);
    try t.expectEqual(@as(usize, 8), stress.activations);
    try t.expectEqual(@as(usize, 8), stress.retirement_failures);
    try t.expectEqual(@as(usize, 4), stress.max_inventory);
    try t.expectEqual(@as(usize, 2), stress.max_bound_providers);
    try t.expectEqual(@as(usize, 2 * f.resource_count), stress.max_live_sources);
    try t.expect(stress.max_catalog_bytes > plateau.?.catalog_bytes);
    try t.expect(renderer.renderFrame() - stress.measured_start >= 64 * 48000);
    try t.expect(stress.evidence.frames >= 64 * 48000 and stress.evidence.nonzero > 10000);
    try t.expectEqual(@as(usize, 16), model.released_v2.providers);
    const measured_frames = renderer.renderFrame() - stress.measured_start;
    try t.expectEqual(measured_frames, @as(u64, @intCast(stress.evidence.frames)));
    try t.expectEqual(first_ticket + 16, owner.ingress.next_ticket.load(.acquire));
    // Open precedes the measured interval. Close performs its own bounded drain;
    // its internally rendered PCM is deliberately outside this oracle claim.
    try expectClosed(h);
    try t.expectEqual(@as(usize, 17), model.released_v2.providers);
    try t.expectEqual(@as(usize, 17), model.released_v2.counts.binds);
    try t.expectEqual(@as(usize, 13 * f.resource_count + 4), model.released_v2.counts.opened);
    try t.expectEqual(model.released_v2.counts.closed + 4, model.released_v2.counts.close_attempts);
    try t.expectEqual(model.released_v2.counts.unbound + 4, model.released_v2.counts.unbind_attempts);
    std.debug.print("author sustained stream: {d} measured frames ({d:.3} logical seconds), {d} ticks, {d} stable quanta, {d} tickets, {d} activations; catalog/provider subset peak {d} bytes, retained generations peak {d}\n", .{ measured_frames, @as(f64, @floatFromInt(measured_frames)) / 48000.0, stress.ticks, stress.stable_quanta, stress.tickets, stress.activations, stress.max_catalog_bytes, stress.max_inventory });
}
