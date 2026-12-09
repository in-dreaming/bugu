//! Typed author host requests through real Workspace/Controller/offline owners.
//! Receipt positions and PCM come from public runtime observations and original
//! source fixtures. No fabricated receipt, scheduler gate, or device claim.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const f = @import("sme-runtime-context-fixture");
const stream = @import("sme-runtime-stream-context-fixture");
const resident = app.resident_state;
const music = resident.music;
const runtime = resident.runtime;
const t = std.testing;
const a = t.allocator;
const io = t.io;
const max_turns = 1024;
const probe = music.MusicContextId.fromName("session-probe") catch unreachable;
const probe_source =
    \\[[contexts]]
    \\id="session-probe"
    \\kind="boolean"
    \\initial_integer=0
    \\
;

fn replaceOwned(text: *[]u8, old: []const u8, new: []const u8) !void {
    try t.expect(std.mem.indexOf(u8, text.*, old) != null);
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}

const Harness = struct {
    workspace: work.Workspace,
    inspector: app.inspector.Model,
    model: ?resident.Model = null,
    controller: ?*app.Controller = null,
    id: u64 = 0,

    fn create(root: std.Io.Dir, streaming: bool) !*Harness {
        if (streaming) {
            try setupStream(root);
        } else {
            try f.setup(io, root);
            const old = try root.readFileAlloc(io, "project.toml", a, .limited(1024 * 1024));
            defer a.free(old);
            const text = try std.mem.concat(a, u8, &.{ old, "\n", probe_source });
            defer a.free(text);
            try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
        }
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
        if (streaming) try self.model.?.setSourceMode(.stream_reload_v2);
        try controller.attachResident(&self.model.?);
        controller.dispatcher.window_focused = true;
        controller.focusSource();
        try controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
        return self;
    }
    fn deinit(self: *Harness) void {
        if (self.model) |*model| {
            model.close() catch @panic("author context cleanup retained an owner");
            model.deinit(io) catch @panic("author context owner is still live");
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
    fn open(self: *Harness, state: music.MusicStateId) !void {
        try self.validate();
        try self.model.?.open(&self.inspector.product.?, state);
        try self.settle();
        try t.expect(self.model.?.phase == .idle);
        try t.expectEqual(.playing, (try self.model.?.session.?.owner.snapshotV1()).state);
        try self.clearPhases();
    }
    fn settle(self: *Harness) !void {
        for (0..max_turns) |_| {
            if (!self.model.?.pending()) return;
            try self.controller.?.tickResident();
        }
        return error.AuthorContextDidNotSettle;
    }
    fn clearPhases(self: *Harness) !void {
        while (try self.model.?.session.?.owner.pollPhaseReceiptV1()) |_| {}
    }
    fn replace(self: *Harness, old: []const u8, new: []const u8) !void {
        const doc = try self.document();
        var text = try a.dupe(u8, doc.source());
        defer a.free(text);
        try replaceOwned(&text, old, new);
        _ = try doc.replace(doc.revision, text);
        self.controller.?.revision = doc.revision;
        try self.controller.?.buffer.set(doc.source());
    }
    fn step(self: *Harness) !void {
        try self.model.?.operate(io, .step);
    }
    fn context(self: *Harness, key: music.MusicContextId, value: music.MusicContextValue) !music.MusicRequestTicketV1 {
        const model = &self.model.?;
        const session = model.session.?;
        const before = try session.owner.snapshotV1();
        const group = session.owner.active_group;
        var copied = value;
        try self.controller.?.requestResidentContext(key, copied);
        // The queue owns the payload value, not this caller's variable.
        copied = .{ .boolean = false };
        try t.expectEqual(value, self.controller.?.requested.?.context.?.value);
        try t.expectEqual(session.bank.?, self.controller.?.requested.?.context.?.bank);
        try self.controller.?.runRequested(io, .{});
        try t.expect(model.phase == .setting_context and model.request_kind == .context);
        const ticket = model.phase.setting_context;
        try t.expectEqual(ticket, model.context_ticket.?);
        try t.expect(model.request_accepted == null and model.request_terminal == null);
        try self.settle();
        const accepted = model.request_accepted orelse return error.MissingContextAccepted;
        const terminal = model.request_terminal orelse return error.MissingContextTerminal;
        try t.expectEqual(ticket, accepted.ticket);
        try t.expectEqual(ticket, terminal.ticket);
        try t.expectEqual(@as(u16, 1), terminal.version);
        try t.expect(accepted.event == .accepted);
        try t.expect(terminal.event == .terminal and terminal.event.terminal == .control_applied);
        const applied = terminal.event.terminal.control_applied;
        try t.expectEqual(before.render_frame, applied.render_frame);
        try t.expectEqual(accepted.event.accepted.render_frame, applied.render_frame);
        try t.expectEqual(accepted.event.accepted.control_tick, applied.control_tick);
        var matches: usize = 0;
        for (session.owner.replayInputs()) |input| {
            if (input.payload != .request or input.payload.request.request_id != ticket.request_id) continue;
            matches += 1;
            try t.expectEqual(input.position.control_tick, applied.control_tick);
            try t.expectEqual(input.position.accepted_control_frame, applied.render_frame);
            try t.expectEqual(input.position.input_order, applied.input_order);
            const expected = try music.trace.schema.normalizeRequest(.{ .request_id = ticket.request_id, .payload = .{ .set_context = .{ .key = key, .value = value } } }, .offline, 1, 0, ticket.context);
            try t.expectEqual(expected.payload, input.payload.request.payload);
        }
        try t.expectEqual(@as(usize, 1), matches);
        try t.expect(model.context_ticket == null);
        try t.expect((try session.owner.pollReceiptV1()) == null);
        try t.expect((try session.owner.pollPhaseReceiptV1()) == null);
        try t.expectEqual(@as(u32, 0), (try session.owner.drainStatusV1()).in_flight_requests);
        const after = try session.owner.snapshotV1();
        try t.expectEqual(before.state, after.state);
        try t.expectEqual(before.committed_state, after.committed_state);
        try t.expectEqual(before.committed_segment, after.committed_segment);
        try t.expectEqual(before.rendering_segment, after.rendering_segment);
        try t.expectEqual(before.source_incarnation, after.source_incarnation);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
        try t.expectEqual(before.bank, after.bank);
        try t.expectEqual(group, session.owner.active_group);
        // Normal host ticks may render; Control application itself is anchored
        // to the original accepted frontier and creates no audible phase.
        try t.expect(after.render_frame >= before.render_frame);
        return ticket;
    }
};

const Evidence = struct {
    phase: resident.Phase,
    accepted: ?music.MusicRuntimeReceiptV1,
    terminal: ?music.MusicRuntimeReceiptV1,
    context_ticket: ?music.MusicRequestTicketV1,
    interrupted: ?music.MusicRequestTicketV1,
    kind: @FieldType(resident.Model, "request_kind"),
    failure: ?music.MusicRuntimeFailureV1,
    last_error: ?anyerror,
    fn read(model: *const resident.Model) Evidence {
        return .{ .phase = model.phase, .accepted = model.request_accepted, .terminal = model.request_terminal, .context_ticket = model.context_ticket, .interrupted = model.interrupted_ticket, .kind = model.request_kind, .failure = model.failure_reason, .last_error = model.last_error };
    }
    fn expect(self: Evidence, model: *const resident.Model) !void {
        try t.expectEqual(self, read(model));
    }
};

fn pulse(index: usize, cursor: u64) f32 {
    const shape = f.base.pulses[index];
    const phase = cursor % shape.period;
    const value: i16 = if (phase < shape.onset or phase >= shape.onset + 2 * f.base.pulse_half_width) 0 else if (phase < shape.onset + f.base.pulse_half_width) shape.amplitude else -shape.amplitude;
    return (@as(f32, @floatFromInt(value)) / 32768) * @as(f32, 0.70710678118654752440);
}
fn expectPulse(model: *const resident.Model, start: u64, high: bool) !void {
    const first = model.last_pcm_start_frame orelse return error.MissingRenderedQuantum;
    for (0..runtime.quantum_frames) |i| {
        const frame = first + i;
        const want = if (frame < start) @as(f32, 0) else if (high) pulse(4, frame - start) else pulse(0, frame - start) + pulse(1, frame - start);
        for (model.last_pcm[i * 2 ..][0..2]) |sample| try t.expectApproxEqAbs(want, sample, 0.000001);
    }
}
fn expectClosed(model: *const resident.Model) !void {
    try t.expect(model.session == null and model.phase == .closed and !model.pending());
    try t.expect(model.context_ticket == null and model.reload == null and model.active_slot == null);
    for (model.catalogs) |record| try t.expect(record == null);
    const report = model.last_close orelse return error.MissingShutdownReport;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqual(@as(usize, 0), report.provider.live);
    try t.expectEqual(report.provider.opened, report.provider.closed);
}

test "author typed contexts retain exact Control positions and all four full-width values without audible reselection" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const start = model.start_receipt.?.event.terminal.executed.effective_frame;
    for (f.keys, f.true_values) |key, value| {
        _ = try h.context(key, value);
        try expectPulse(model, start, false);
    }
    var row: [180]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, try model.row(5, &row), "Control applied") != null);
    try model.changeState(f.state_target);
    const target = model.phase.changing;
    try h.settle();
    try t.expectEqual(target, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    const gate = model.request_terminal.?.event.terminal.executed.effective_frame;
    try t.expectEqual(f.segment_high, (try model.session.?.owner.snapshotV1()).committed_segment);
    try h.step();
    try expectPulse(model, gate, true);
    try h.clearPhases();
    // True i64/u64 boundaries are copied without f32 conversion as well.
    _ = try h.context(f.keys[1], .{ .integer = std.math.minInt(i64) });
    _ = try h.context(f.keys[1], .{ .integer = std.math.maxInt(i64) });
    _ = try h.context(f.keys[3], .{ .id = @enumFromInt(std.math.maxInt(u64)) });
    try model.close();
    try expectClosed(model);
}

test "author context unknown keys types zero IDs nonfinite and Q16 overflow preserve prior request evidence" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    _ = try h.context(f.keys[0], f.true_values[0]);
    const model = &h.model.?;
    const saved = Evidence.read(model);
    const invalid = [_]struct { key: music.MusicContextId, value: music.MusicContextValue, err: anyerror }{
        .{ .key = music.MusicContextId.fromName("missing-context") catch unreachable, .value = .{ .boolean = true }, .err = error.ContextOutsideResidentBank },
        .{ .key = f.keys[0], .value = .{ .integer = 1 }, .err = error.ContextTypeMismatch },
        .{ .key = f.keys[2], .value = .{ .scalar = 32768 }, .err = error.InvalidScalar },
        .{ .key = f.keys[2], .value = .{ .scalar = -32769 }, .err = error.InvalidScalar },
        .{ .key = f.keys[2], .value = .{ .scalar = std.math.nan(f32) }, .err = error.InvalidState },
        .{ .key = f.keys[2], .value = .{ .scalar = std.math.inf(f32) }, .err = error.InvalidState },
        .{ .key = f.keys[2], .value = .{ .scalar = -std.math.inf(f32) }, .err = error.InvalidState },
        .{ .key = @enumFromInt(0), .value = .{ .boolean = true }, .err = error.InvalidState },
        .{ .key = f.keys[3], .value = .{ .id = @enumFromInt(0) }, .err = error.InvalidState },
    };
    for (invalid) |item| {
        try t.expectError(item.err, model.setContext(item.key, item.value));
        try saved.expect(model);
        try t.expectError(item.err, h.controller.?.requestResidentContext(item.key, item.value));
        try saved.expect(model);
        try t.expect(h.controller.?.requested == null);
        try t.expect((try model.session.?.owner.pollReceiptV1()) == null);
        try t.expectEqual(@as(u32, 0), (try model.session.?.owner.drainStatusV1()).in_flight_requests);
    }
    const next = try h.context(f.keys[0], f.false_values[0]);
    try t.expectEqual(saved.terminal.?.ticket.request_id + 1, next.request_id);
}

test "author context declaration authority stays with the active catalog after newer inspector validation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const original = model.session.?.bank.?;
    try h.replace(probe_source, "[[contexts]]\nid=\"session-probe\"\nkind=\"integer\"\ninitial_integer=7\n[[contexts]]\nid=\"draft-only\"\nkind=\"boolean\"\n");
    try h.validate();
    try t.expect(!try model.draftMatchesActive());
    const draft_key = music.MusicContextId.fromName("draft-only") catch unreachable;
    try t.expectError(error.ContextOutsideResidentBank, h.controller.?.requestResidentContext(draft_key, .{ .boolean = true }));
    try t.expectError(error.ContextTypeMismatch, h.controller.?.requestResidentContext(probe, .{ .integer = 7 }));
    _ = try h.context(probe, .{ .boolean = true });
    try t.expectEqual(original, model.session.?.bank.?);
    // A further draft edit after queueing must not retarget the copied value.
    try h.controller.?.requestResidentContext(probe, .{ .boolean = false });
    try h.replace("initial_integer=7", "initial_integer=8");
    try h.controller.?.runRequested(io, .{});
    try h.settle();
    try t.expect(model.request_terminal.?.event.terminal == .control_applied);
    try t.expectEqual(original, model.request_terminal.?.ticket.bank);
}

test "author queued context rejects reopen and same-pointer reattachment without replacing main evidence" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const controller = h.controller.?;
    try controller.requestResidentContext(f.keys[0], f.true_values[0]);
    const old_bank = model.session.?.bank.?;
    try model.close();
    try model.open(&h.inspector.product.?, f.state_source);
    try h.settle();
    try h.clearPhases();
    try t.expect(!std.meta.eql(old_bank, model.session.?.bank.?));
    const reopened = Evidence.read(model);
    try t.expectError(error.StaleResidentGeneration, controller.runRequested(io, .{}));
    try reopened.expect(model);
    try controller.requestResidentContext(f.keys[0], f.true_values[0]);
    const epoch = controller.resident_attachment_epoch;
    try controller.attachResident(model);
    try t.expectEqual(epoch + 1, controller.resident_attachment_epoch);
    try t.expectError(error.StaleResidentAttachment, controller.runRequested(io, .{}));
    try reopened.expect(model);
    // A separate Model for the same document is still another attachment.
    var other = try resident.Model.init(a, io, &h.workspace, h.id);
    defer other.deinit(io) catch @panic("unused model did not deinitialize");
    try controller.requestResidentContext(f.keys[0], f.true_values[0]);
    try controller.attachResident(&other);
    try t.expectError(error.StaleResidentAttachment, controller.runRequested(io, .{}));
    try reopened.expect(model);
    try controller.attachResident(model);
    _ = try h.context(f.keys[0], f.true_values[0]);
}

test "author context preflight protects queued actions capture and pending state tickets" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const controller = h.controller.?;
    _ = try h.context(f.keys[0], f.true_values[0]);
    try controller.action(.validate);
    const queued = controller.requested.?;
    try t.expectError(error.OperationPending, controller.requestResidentContext(f.keys[1], f.true_values[1]));
    try t.expectEqual(queued, controller.requested.?);
    try controller.runRequested(io, .{});
    try controller.requestResidentContext(f.keys[1], f.true_values[1]);
    try model.changeState(f.state_target);
    const main = model.phase.changing;
    const evidence = Evidence.read(model);
    try t.expectError(error.OperationPending, controller.runRequested(io, .{}));
    try evidence.expect(model);
    try t.expectError(error.OperationPending, model.setContext(f.keys[0], f.false_values[0]));
    try evidence.expect(model);
    try h.settle();
    try t.expectEqual(main, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    try h.clearPhases();
    try model.operate(io, .capture);
    const capture = Evidence.read(model);
    try t.expectError(error.OperationPending, model.setContext(f.keys[0], f.false_values[0]));
    try capture.expect(model);
    try h.settle();
    try t.expect(model.selected != null);
}

test "author context Stop waits for its real Control terminal and Close retains exact stopped rejection" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    try model.setContext(f.keys[0], f.true_values[0]);
    const context = model.phase.setting_context;
    const saved = Evidence.read(model);
    try t.expectError(error.OperationPending, model.operate(io, .stop));
    // operate reports the refusal, but all ticket/receipt ownership stays put.
    var after = Evidence.read(model);
    after.last_error = saved.last_error;
    try t.expectEqual(saved, after);
    try h.settle();
    try t.expectEqual(context, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .control_applied);
    try model.operate(io, .stop);
    const stop = model.phase.stopping;
    try h.settle();
    try t.expectEqual(stop, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    try t.expectEqual(.ready, (try model.session.?.owner.snapshotV1()).state);
    try model.setContext(f.keys[1], f.true_values[1]);
    const cancelled = model.phase.setting_context;
    try model.close();
    try expectClosed(model);
    try t.expectEqual(cancelled, model.request_accepted.?.ticket);
    try t.expect(model.request_accepted.?.event == .accepted);
    try t.expectEqual(cancelled, model.request_terminal.?.ticket);
    try t.expect(model.request_terminal.?.event.terminal == .rejected);
    try t.expectEqual(.runtime_stopped, model.request_terminal.?.event.terminal.rejected);
}

test "author Close collects a genuinely applied context queued before host collection" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const session = model.session.?;
    const before = session.renderer.renderFrame();
    try model.setContext(f.keys[2], f.true_values[2]);
    const ticket = model.phase.setting_context;
    // Real public Control processing emits the pair, while Model still owns
    // the uncollected ticket. Close must collect it before starting shutdown.
    _ = try session.owner.controlTickV1(f.runtime.audio.runtime.max_control_drain);
    try t.expect(model.request_terminal == null and model.context_ticket != null);
    try model.close();
    try expectClosed(model);
    try t.expectEqual(ticket, model.request_accepted.?.ticket);
    try t.expectEqual(ticket, model.request_terminal.?.ticket);
    const applied = model.request_terminal.?.event.terminal;
    try t.expect(applied == .control_applied);
    try t.expectEqual(before, applied.control_applied.render_frame);
    try t.expectEqual(model.request_accepted.?.event.accepted.control_tick, applied.control_applied.control_tick);
}

test "author context Publish and Rollback protect pending reloads and reject queued old BankRefs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, false);
    defer h.deinit();
    try h.open(f.state_source);
    const model = &h.model.?;
    const initial_bank = model.session.?.bank.?;
    const initial_hash = (try model.activeCatalog()).content_hash;
    _ = try h.context(probe, .{ .boolean = true });
    // Only genuine source media changes, through the ordinary author compiler.
    const wav = try tmp.dir.readFileAlloc(io, "audio/calm-a.wav", a, .limited(1024 * 1024));
    defer a.free(wav);
    try t.expectEqualStrings("data", wav[36..40]);
    var offset: usize = 44;
    while (offset + 2 <= wav.len) : (offset += 2) {
        const sample = std.mem.readInt(i16, wav[offset..][0..2], .little);
        std.mem.writeInt(i16, wav[offset..][0..2], @divTrunc(sample, 2), .little);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "audio/half-calm-a.wav", .data = wav });
    try h.replace("audio/calm-a.wav", "audio/half-calm-a.wav");
    try h.validate();
    try h.controller.?.requestResidentContext(probe, .{ .boolean = false });
    try model.publish(&h.inspector.product.?);
    const reload = model.reload.?;
    const pending = Evidence.read(model);
    try t.expectError(error.OperationPending, model.setContext(probe, .{ .boolean = false }));
    try pending.expect(model);
    try t.expectEqual(reload, model.reload.?);
    try h.settle();
    try t.expect(model.last_reload.? == .activated);
    try t.expect(model.session.?.bank.?.asset_generation > initial_bank.asset_generation);
    try t.expect(!std.mem.eql(u8, &initial_hash, &(try model.activeCatalog()).content_hash));
    try t.expect((try model.activeCatalog()) != &model.session.?.provider.loaded);
    const published = Evidence.read(model);
    const reload_terminal = model.reload_terminal.?;
    try t.expectError(error.StaleResidentGeneration, h.controller.?.runRequested(io, .{}));
    try published.expect(model);
    try t.expectEqual(reload_terminal, model.reload_terminal.?);
    try h.clearPhases();
    const applied = try h.context(probe, .{ .boolean = false });
    try t.expectEqual(model.session.?.bank.?, applied.bank);
    // The newer incompatible draft never changes the active declaration, even
    // after activeCatalog moved out of the original provider-owned catalog.
    try h.replace(probe_source, "[[contexts]]\nid=\"session-probe\"\nkind=\"integer\"\ninitial_integer=7\n");
    try h.validate();
    try t.expectError(error.ContextTypeMismatch, model.setContext(probe, .{ .integer = 7 }));
    try h.controller.?.requestResidentContext(probe, .{ .boolean = true });
    const published_bank = model.session.?.bank.?;
    try model.rollback(try model.rollbackTarget());
    try h.settle();
    try t.expect(model.session.?.bank.?.asset_generation > published_bank.asset_generation);
    try t.expectEqual(initial_hash, (try model.activeCatalog()).content_hash);
    try t.expectError(error.StaleResidentGeneration, h.controller.?.runRequested(io, .{}));
    try h.clearPhases();
    const rolled_back = try h.context(probe, .{ .boolean = true });
    try t.expectEqual(model.session.?.bank.?, rolled_back.bank);
    try t.expectError(error.ContextTypeMismatch, model.setContext(probe, .{ .integer = 7 }));
    try model.close();
    try expectClosed(model);
}

// Disk materialization of runtime-stream-context's exact authored derivative.
// Uses its existing 16 tracked original WAVs and existing independent decoder;
// it never treats resident pulse samples as an exact oracle for lossy Opus.
fn setupStream(root: std.Io.Dir) !void {
    var source = try a.dupe(u8, stream.base.authored_source);
    defer a.free(source);
    try replaceOwned(&source, "\"selection\",\"bus\"", "\"selection\",\"logic\",\"bus\"");
    try replaceOwned(&source, "id=\"explore-fixed\"\nkind=\"fixed\"\ncandidates={first=0,count=1}", "id=\"explore-fixed\"\nkind=\"condition\"\ncandidates={first=0,count=2}");
    try replaceOwned(&source, "id=\"explore-choice\"\nsegment=\"explore-loop\"", "id=\"explore-choice\"\nsegment=\"explore-loop\"\ncondition=\"stream-context-low\"\nauthored_order=0\n[[candidates]]\nid=\"stream-context-high-choice\"\nsegment=\"tension-loop\"\ncondition=\"stream-context-high\"\nauthored_order=1");
    for ([_][]const u8{ "tension", "combat", "dialogue" }, 1..) |name, first| {
        const old = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first });
        defer a.free(old);
        const new = try std.fmt.allocPrint(a, "id=\"{s}-fixed\"\nkind=\"fixed\"\ncandidates={{first={d},count=1}}", .{ name, first + 1 });
        defer a.free(new);
        try replaceOwned(&source, old, new);
    }
    const text = try std.mem.concat(a, u8, &.{ source, "\n", stream_context_source });
    defer a.free(text);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    for ([_][]const u8{ "explore", "tension", "combat", "dialogue" }) |state| {
        for ([_][]const u8{ "harmony", "bass", "motif", "percussion" }) |stem| {
            const path = try std.fmt.allocPrint(a, "audio/{s}-{s}.wav", .{ state, stem });
            defer a.free(path);
            const original = try std.mem.concat(a, u8, &.{ "tests/fixtures/sme/readiness_causal/four_stem/", path });
            defer a.free(original);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, original, a, .limited(1024 * 1024));
            defer a.free(bytes);
            try t.expectEqual(@as(usize, 44 + stream.base.loop_frames * 2), bytes.len);
            try root.writeFile(io, .{ .sub_path = path, .data = bytes });
        }
    }
}
const stream_context_source =
    \\[[parameters]]
    \\id="stream-context-unused-parameter"
    \\[[contexts]]
    \\id="stream-context-tension"
    \\kind="boolean"
    \\initial_integer=0
    \\[[logic]]
    \\id="stream-context-low"
    \\instructions={first=0,count=3}
    \\[[logic]]
    \\id="stream-context-high"
    \\instructions={first=3,count=2}
    \\[[instructions]]
    \\id="stream-context-low-load"
    \\op="load_context"
    \\reference="stream-context-tension"
    \\[[instructions]]
    \\id="stream-context-low-not"
    \\op="not_op"
    \\[[instructions]]
    \\id="stream-context-low-return"
    \\op="return_bool"
    \\[[instructions]]
    \\id="stream-context-high-load"
    \\op="load_context"
    \\reference="stream-context-tension"
    \\[[instructions]]
    \\id="stream-context-high-return"
    \\op="return_bool"
    \\
;

fn streamPcm(h: *Harness, oracle: *const stream.Oracle, start: u64, evidence: *stream.Oracle.Evidence) !void {
    const model = &h.model.?;
    try evidence.expectPcm(oracle, model.last_pcm_start_frame orelse return error.MissingRenderedQuantum, start, &model.last_pcm);
}

test "author streamed context preserves four-stem PCM through refills and selects anew only after Stop and state request" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const h = try Harness.create(tmp.dir, true);
    defer h.deinit();
    try h.open(stream.state);
    const model = &h.model.?;
    const session = model.session.?;
    try t.expectEqual(.stream_reload_v2, session.source_mode);
    try t.expectEqual(@as(usize, stream.base.resource_count), session.initial_provider_v2.?.counts.live);
    var low = try stream.Oracle.decodeSegment(model.compiled_bytes.?, stream.segment_low.value());
    defer low.deinit();
    var high = try stream.Oracle.decodeSegment(model.compiled_bytes.?, stream.segment_high.value());
    defer high.deinit();
    const start = model.start_receipt.?.event.terminal.executed.effective_frame;
    const group = session.owner.active_group.?;
    var low_evidence: stream.Oracle.Evidence = .{};
    try streamPcm(h, &low, start, &low_evidence);
    _ = try h.context(stream.context_key, .{ .boolean = true });
    try streamPcm(h, &low, start, &low_evidence);
    const frames = 3 * stream.rt.streaming.release_profile.ring_frames + runtime.quantum_frames;
    for (0..frames / runtime.quantum_frames) |_| {
        try h.step();
        try streamPcm(h, &low, start, &low_evidence);
        try t.expectEqual(group, session.owner.active_group.?);
        try t.expectEqual(stream.segment_low, (try session.owner.snapshotV1()).committed_segment);
    }
    try t.expect(low_evidence.frames > 2 * stream.rt.streaming.release_profile.ring_frames and low_evidence.nonzero > 0);
    try model.operate(io, .stop);
    try h.settle();
    try t.expectEqual(.ready, (try session.owner.snapshotV1()).state);
    try h.clearPhases();
    try model.changeState(stream.state);
    try h.settle();
    try t.expect(model.request_terminal.?.event.terminal == .executed);
    const entered = model.request_terminal.?.event.terminal.executed.effective_frame;
    try t.expectEqual(stream.segment_high, (try session.owner.snapshotV1()).committed_segment);
    var high_evidence: stream.Oracle.Evidence = .{};
    try streamPcm(h, &high, entered, &high_evidence);
    for (0..frames / runtime.quantum_frames) |_| {
        try h.step();
        try streamPcm(h, &high, entered, &high_evidence);
    }
    try t.expect(high_evidence.frames > 2 * stream.rt.streaming.release_profile.ring_frames and high_evidence.nonzero > 0);
    try t.expectEqual(@as(u64, 0), (try session.owner.snapshotV1()).stream_fault_count);
    try model.close();
    try expectClosed(model);
    const released = model.last_close.?.released_v2;
    try t.expectEqual(@as(usize, 1), released.providers);
    try t.expectEqual(@as(usize, stream.base.resource_count), released.counts.opened);
    try t.expectEqual(released.counts.opened, released.counts.closed);
}
