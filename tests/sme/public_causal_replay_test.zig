//! Public fresh-owner replay, real file providers and actual owned role threads.
const std = @import("std");
const music = @import("music");
const example = @import("sme-public-causal-example");
const authored = @import("sme-readiness-causal-fixture");
const replay = music.CausalReplayV1;
const t = std.testing;
const a = t.allocator;

fn neverRead(_: *anyopaque, _: u64, _: []u8) !void {
    return error.UnexpectedRead;
}
fn cleanup(session: *replay.Session) !void {
    for (0..128) |_| {
        session.abortAndJoin() catch |err| switch (err) {
            error.DrainPending => {
                if (session.cleanupBudgetExhausted()) {
                    std.debug.print("isolated causal replay test exhausted cleanup; retaining pinned owner and exiting without allocator unwind\n", .{});
                    std.process.exit(1);
                }
                std.Thread.yield() catch {};
                continue;
            },
            else => return err,
        };
        return;
    }
    return error.CleanupDidNotJoin;
}

test "public causal replay malformed input executes no request and closes sources on original Worker" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    // No failure may unwind borrowed Session or Storage. If bounded cleanup
    // itself fails, retain them and surface the test error rather than free.
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        cleanup(session) catch @panic("replay test cleanup retained live resources");
        runtime.destroy() catch @panic("replay test owner did not drain");
    }
    const ticket = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(ticket)) break;
    } else return error.LoadDidNotComplete;
    const worker = session.worker_thread.load(.acquire);
    const requests = runtime.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.InvalidLength, session.recompute(.{ .context = session, .length = 0, .read_at = neverRead }, std.mem.zeroes(replay.format.PcmProof), .{}));
    try t.expectEqual(requests, runtime.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u64, 0), runtime.renderer.renderFrame());
    try t.expectEqual(worker, runtime.owner.worker_thread.?);
    try cleanup(session);
    joined = true;
    try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
    try runtime.destroy();
}

test "public replay queued request cleanup defers stop refusal and joins exactly once" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        cleanup(session) catch @panic("queued replay cleanup retained live resources");
        runtime.destroy() catch @panic("queued replay owner did not drain");
    }
    const load = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    const worker = session.worker_thread.load(.acquire);
    // This test isolates failure cleanup, not PCM comparison. Real admission,
    // requests, role threads, provider calls and retirement are unchanged.
    const IgnoreComparison = struct {
        fn record(_: *anyopaque, _: replay.format.Record) anyerror!void {}
    };
    for (0..100_000) |_| switch (session.recorder.beginForReplay(.{}, 1, .{ .context = session, .record = IgnoreComparison.record })) {
        .not_started => |err| if (err == error.DrainRequired) {
            std.Thread.yield() catch {};
        } else return err,
        .started => |result| {
            try result.engine_result;
            try t.expectEqual(music.CausalRecordingV1.Failure.none, result.recording_failure);
            break;
        },
    } else return error.BeginDidNotPark;
    const submitted = session.recorder.submit(runtime.bank_ref.?, .{ .set_state = .{ .state = authored.source_state } });
    try t.expect(submitted == .started);
    _ = try submitted.started.engine_result;
    try t.expect(runtime.owner.ingress.occupied.load(.acquire) != 0);
    const next_ticket = runtime.owner.ingress.next_ticket.load(.acquire);
    const control_ordinal = session.recorder.control_ordinal;
    const tick = runtime.owner.tick;
    const frame = runtime.renderer.renderFrame();
    // The actual engine guard refuses before a stop invocation starts. No
    // field, result, receipt, or producer acknowledgement is fabricated.
    const stop = session.recorder.submit(runtime.bank_ref.?, .{ .stop = .emergency_ramp });
    try t.expect(stop == .not_started);
    try t.expectEqual(error.DrainRequired, stop.not_started);
    try t.expectEqual(next_ticket, runtime.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(control_ordinal, session.recorder.control_ordinal);
    try t.expectEqual(tick, runtime.owner.tick);
    try t.expectEqual(frame, runtime.renderer.renderFrame());
    const wait_steps = session.options.wait_steps;
    try cleanup(session);
    joined = true;
    try t.expectEqual(replay.State.failed, session.state);
    try t.expect(session.cleanup_complete and !session.cleanupBudgetExhausted());
    try t.expectEqual(music.CausalRecordingV1.Phase.detached, session.recorder.phase);
    try t.expect(session.recorder.render_driver.joined and session.recorder.worker_driver.joined);
    try t.expect(runtime.owner.generation.?.retirementAcknowledged());
    try t.expect(runtime.owner.causal_driver_pin == null and runtime.owner.causal_sink == null);
    try t.expectEqual(worker, runtime.owner.worker_thread.?);
    try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
    try t.expectEqual(music.CausalRecordingV1.Failure.cancelled, storage.capture.recordingFailure());
    try t.expectEqual(wait_steps, session.options.wait_steps);
    try t.expect(session.cleanup_work != 0 and session.cleanup_work <= wait_steps);
    try t.expect(runtime.owner.tick > tick);
    // At most one genuinely admitted cleanup stop; no replay or replacement
    // of the original state request is permitted by this cleanup path.
    const tickets_after = runtime.owner.ingress.next_ticket.load(.acquire);
    try t.expect(tickets_after >= next_ticket and tickets_after - next_ticket <= 1);
    const after = .{
        .work = session.cleanup_work,
        .tick = runtime.owner.tick,
        .frame = runtime.renderer.renderFrame(),
        .control = session.recorder.control_ordinal,
        .worker = session.load_request.load(.acquire),
        .render = session.render_request.load(.acquire),
        .reads = runtime.provider.file_reads,
    };
    try session.abortAndJoin();
    try t.expectEqual(after.work, session.cleanup_work);
    try t.expectEqual(after.tick, runtime.owner.tick);
    try t.expectEqual(after.frame, runtime.renderer.renderFrame());
    try t.expectEqual(after.control, session.recorder.control_ordinal);
    try t.expectEqual(after.worker, session.load_request.load(.acquire));
    try t.expectEqual(after.render, session.render_request.load(.acquire));
    try t.expectEqual(after.reads, runtime.provider.file_reads);
    try t.expectEqual(tickets_after, runtime.owner.ingress.next_ticket.load(.acquire));
    try runtime.destroy();
}

test "public replay accepts equal serialized counters only for its live fresh owner binding" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        cleanup(session) catch @panic("fresh binding cleanup retained live resources");
        runtime.destroy() catch @panic("fresh binding owner did not drain");
    }
    const load = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    const worker = session.worker_thread.load(.acquire);
    try runtime.owner.validateCausalReplayOwnerV1();
    const IgnoreComparison = struct {
        fn record(_: *anyopaque, _: replay.format.Record) anyerror!void {}
    };
    for (0..100_000) |_| switch (session.recorder.beginForReplay(.{}, 1, .{ .context = session, .record = IgnoreComparison.record })) {
        .not_started => |err| if (err == error.DrainRequired) {
            std.Thread.yield() catch {};
        } else return err,
        .started => |result| {
            try result.engine_result;
            try t.expectEqual(music.CausalRecordingV1.Failure.none, result.recording_failure);
            break;
        },
    } else return error.BeginDidNotPark;
    // A new process may assign the exact same numeric witness labels as the
    // process that wrote a valid tape. Exercise equality with a real admitted
    // binding; do not change a counter, live binding, or persisted artifact.
    const expected = storage.capture.header.?;
    try expected.validate();
    try t.expectEqual(expected.bindings.render.incarnation, storage.capture.rs.?.incarnation);
    try t.expectEqual(expected.bindings.render.owner_identity, storage.capture.rs.?.renderer_identity);
    try session.testRequireFreshOwnerBinding(expected);
    var wrong_identity = expected;
    wrong_identity.identity.seed +%= 1;
    try t.expectError(error.FreshOwnerMismatch, session.testRequireFreshOwnerBinding(wrong_identity));
    try session.testRequireFreshOwnerBinding(expected);
    try t.expectEqual(@as(u64, 1), runtime.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u64, 0), runtime.owner.tick);
    try t.expectEqual(@as(u64, 0), runtime.renderer.renderFrame());
    try cleanup(session);
    joined = true;
    try t.expectEqual(worker, runtime.owner.worker_thread.?);
    try t.expect(session.cleanup_complete and session.recorder.render_driver.joined and session.recorder.worker_driver.joined);
    try t.expectEqual(music.CausalRecordingV1.Phase.detached, session.recorder.phase);
    // Even with a fresh Storage, the real original owner keeps its used Worker
    // identity. A second Session must be refused before any new pin is taken.
    const second_capture = try a.create(music.CausalRecordingV1.Storage);
    defer a.destroy(second_capture);
    second_capture.* = .{};
    try t.expectError(error.InvalidState, music.CausalRecordingV1.Session.init(runtime.owner, second_capture));
    try t.expect(second_capture.address == null and runtime.owner.causal_driver_pin == null);
    try t.expectEqual(worker, runtime.owner.worker_thread.?);
    try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
    try runtime.destroy();
}

test "public causal record and fresh owner recompute real DIRECT streamed PCM" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var testing: example.Testing = .{ .force_consumed_interleave = true };
    const args: example.Arguments = .{
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "fresh",
        .initial_state = "early-calm",
        .quanta = 16,
        .testing = &testing,
    };
    try example.record(a, t.io, bytes, file, temp.dir, args);
    try t.expectEqual(@as(u32, 0), testing.forced);
    try t.expectEqual(@as(u32, 1), testing.consumed_forced);
    try t.expect(!testing.consumed_barrier_failed);
    try t.expectEqual(testing.consumed_first + 1, testing.consumed_second);
    try t.expectEqual(@as(u64, 16 * 256), testing.playback_frames);
    try t.expect(testing.drain_steps != 0);
    try t.expect(testing.drain_without_render != 0);
    const evidence = try readFailedTickEvidence(temp.dir, args.destination, &testing);
    try t.expect(evidence.render_calls >= 16 * 4);
    try example.recompute(a, t.io, bytes, file, temp.dir, args);
    try requireLateVerifiedFinalizerFailure(bytes, file, temp.dir, args);
}

test "public causal exact four-stem DIRECT CLI input records drains and recomputes" {
    const bytes = try authored.buildFourStemDirect();
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    const args: example.Arguments = .{
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "four-stem-direct",
        .initial_state = "explore",
        .quanta = 8,
        .seed = 1,
    };
    // Same public path and bounded host pacing as the actual CLI. No test
    // barrier, forced result, prefetch relaxation or larger recording budget.
    // Keep this red until the real stop/drain and causal evidence are complete.
    try example.record(a, t.io, bytes, file, temp.dir, args);
    const evidence = try readFailedTickEvidence(temp.dir, args.destination, &.{});
    try t.expect(evidence.render_calls >= 8 * 4);
    try t.expectEqual(@as(u64, 1), evidence.state_executions);
    try example.recompute(a, t.io, bytes, file, temp.dir, args);
}

test "public causal four-stem EARLY EXIT active rejection gets bounded preparation then real transition and fresh replay" {
    // A separately named compiler-source derivative: explore-exit is 0.25 s.
    // This test makes no support claim for the original eight-second cue.
    const bytes = try authored.buildFourStemDirectEarlyExit();
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var testing: example.Testing = .{ .cut = .active_request_supply };
    const args: example.Arguments = .{
        .resource_profile = music.CausalRecordingV1.Format.compiled_resource_profile,
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "four-stem-EARLY-EXIT-active-replacement",
        .initial_state = "explore",
        .next_state = "tension",
        .quanta = 8,
        .seed = 1,
        .testing = &testing,
    };
    // The first active preparation overlaps an ACTUAL owned Render call
    // after the real accepted-frame read. No expected result, ticket terminal,
    // plan, readiness observation, or source PCM is supplied by this hook.
    try example.record(a, t.io, bytes, file, temp.dir, args);
    try t.expectEqual(@as(u32, 1), testing.forced);
    try t.expect(testing.active_rejected_ticket != 0);
    try t.expect(testing.active_replacement_ticket > testing.active_rejected_ticket);
    try t.expectEqual(testing.active_replacement_ticket, testing.active_executed_ticket);
    try t.expect(testing.active_preparation_attempts >= 1);
    try t.expect(testing.active_preparation_steps > 0);
    try t.expect(@as(usize, testing.active_preparation_steps) <= @as(usize, testing.active_preparation_attempts) * example.max_active_preparation_steps);
    try t.expectEqual(@as(u32, 1), testing.active_preparation_scheduled);
    try t.expect(testing.active_preparation_inflight_only_steps > 0);
    try t.expectEqual(testing.active_preparation_frame, testing.active_preparation_resume_frame);
    try t.expectEqual(@as(u64, 2 * 8 * 256), testing.playback_frames);
    try t.expect(testing.sources_retired and testing.render_joined and testing.worker_joined);
    const evidence = try readFailedTickEvidence(temp.dir, args.destination, &testing);
    try t.expectEqual(@as(u64, 2), evidence.state_executions);
    try t.expect(evidence.failed_ticks >= 1 and evidence.recovered_after_failure);
    try t.expectEqual(evidence.failed_ticks, evidence.preparation_returns);
    const target = (try music.MusicStateId.fromName("tension")).value();
    var original_rejected = false;
    var replacement_executed = false;
    for (evidence.tickets[0..evidence.ticket_count]) |ticket| {
        if (ticket.id == testing.active_rejected_ticket) {
            try t.expectEqual(@as(?u64, target), ticket.target_state);
            try t.expect(ticket.accepted and ticket.terminal and ticket.rejected and !ticket.executed);
            original_rejected = true;
        }
        if (ticket.id == testing.active_replacement_ticket) {
            try t.expectEqual(@as(?u64, target), ticket.target_state);
            try t.expect(ticket.accepted and ticket.terminal and ticket.executed and !ticket.rejected);
            replacement_executed = true;
        }
    }
    try t.expect(original_rejected and replacement_executed);
    var replay_args = args;
    replay_args.testing = null;
    // No host test barrier in the new owner. It must reproduce the actual
    // rejected old ticket, new scheduled request, execution, and PCM itself.
    try example.recompute(a, t.io, bytes, file, temp.dir, replay_args);
}

test "public causal active replacement preparation is bounded and cannot claim execution at its deadline" {
    const bytes = try authored.buildFourStemDirectEarlyExit();
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    // Test-only smaller host allowance. Production's bound and every engine,
    // stream, causal dependency, and public-operation capacity stay unchanged.
    var testing: example.Testing = .{ .cut = .active_request_supply, .active_preparation_step_limit = 0 };
    const args: example.Arguments = .{
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "must-not-publish-active-preparation-deadline",
        .initial_state = "explore",
        .next_state = "tension",
        .quanta = 8,
        .seed = 1,
        .testing = &testing,
    };
    try t.expectError(error.ActivePreparationDeadline, example.record(a, t.io, bytes, file, temp.dir, args));
    try t.expectEqual(@as(u32, 1), testing.forced);
    try t.expectEqual(@as(u32, 1), testing.active_preparation_attempts);
    try t.expectEqual(@as(u32, 0), testing.active_preparation_steps);
    try t.expectEqual(@as(u32, 0), testing.active_preparation_scheduled);
    try t.expectEqual(@as(u64, 0), testing.active_executed_ticket);
    try t.expect(testing.active_replacement_ticket > testing.active_rejected_ticket);
    if (temp.dir.openDir(t.io, args.destination, .{})) |directory| {
        directory.close(t.io);
        return error.FailedPreparationPublished;
    } else |err| try t.expectEqual(error.FileNotFound, err);
}

const FailedTickEvidence = struct {
    const Ticket = struct {
        id: u64,
        is_state: bool,
        target_state: ?u64 = null,
        accepted: bool = false,
        terminal: bool = false,
        rejected: bool = false,
        executed: bool = false,
    };
    const ExecutedCommand = struct { index: u64, generation: u64, ordinal: u64 };
    control_args: ?replay.format.OperationArgs = null,
    tickets: [64]Ticket = undefined,
    ticket_count: usize = 0,
    commands: [512]ExecutedCommand = undefined,
    command_count: usize = 0,
    failed_ticks: u64 = 0,
    preparation_returns: u64 = 0,
    last_failed_tick: u64 = 0,
    recovered_after_failure: bool = false,
    state_submissions: u64 = 0,
    state_rejections: u64 = 0,
    state_executions: u64 = 0,
    last_state: ?usize = null,
    render_calls: u64 = 0,
    render_frames: u64 = 0,

    fn observe(self: *FailedTickEvidence, record: replay.format.Record) !void {
        switch (record) {
            .begin => |v| if (v.key.role == .control) {
                try t.expect(self.control_args == null);
                self.control_args = v.args;
            } else if (v.key.role == .render) {
                try t.expect(v.args == .render);
                try t.expectEqual(@as(u32, 64), v.args.render.frames);
                try t.expectEqual(@as(u16, 2), v.args.render.channels);
                self.render_calls += 1;
            },
            .end => |v| if (v.key.role == .control) {
                const args = self.control_args orelse return error.MissingControlBegin;
                self.control_args = null;
                switch (v.result) {
                    .submitted => |ticket| {
                        try t.expect(args == .submit);
                        const is_state = args.submit.request == .set_state;
                        const target_state: ?u64 = if (is_state) args.submit.request.set_state.state else null;
                        if (is_state) {
                            // A replacement of the same desired state follows
                            // its real rejection. A subsequent different state
                            // follows the previous state's actual execution.
                            if (self.last_state) |index| {
                                const previous = self.tickets[index];
                                try t.expect(previous.terminal);
                                if (std.meta.eql(previous.target_state, target_state)) {
                                    try t.expect(previous.rejected);
                                } else try t.expect(previous.executed);
                                try t.expect(ticket.request_id > self.tickets[index].id);
                            }
                            self.state_submissions += 1;
                            self.last_state = self.ticket_count;
                        }
                        for (self.tickets[0..self.ticket_count]) |prior| try t.expect(prior.id != ticket.request_id);
                        if (self.ticket_count == self.tickets.len) return error.TicketEvidenceCapacity;
                        self.tickets[self.ticket_count] = .{ .id = ticket.request_id, .is_state = is_state, .target_state = target_state };
                        self.ticket_count += 1;
                    },
                    .tick_failed => |failure| {
                        try t.expect(args == .tick);
                        try t.expectEqual(.invalid_state, failure.failure);
                        try t.expect(failure.control_tick > self.last_failed_tick);
                        self.last_failed_tick = failure.control_tick;
                        self.recovered_after_failure = false;
                        self.failed_ticks += 1;
                    },
                    .ticked => |tick| {
                        if (self.last_failed_tick != 0 and tick.control_tick > self.last_failed_tick) self.recovered_after_failure = true;
                    },
                    .receipt => |receipt| if (receipt) |actual| {
                        const ticket: *Ticket = for (self.tickets[0..self.ticket_count]) |*candidate| {
                            if (candidate.id == actual.ticket.request_id) break candidate;
                        } else return error.UnknownReceiptTicket;
                        switch (actual.event) {
                            .accepted => {
                                try t.expect(!ticket.accepted and !ticket.terminal);
                                ticket.accepted = true;
                            },
                            .terminal => |terminal| {
                                try t.expect(!ticket.terminal);
                                ticket.terminal = true;
                                switch (terminal) {
                                    .rejected => |failure| {
                                        try t.expectEqual(.invalid_state, failure);
                                        ticket.rejected = true;
                                        if (ticket.is_state) self.state_rejections += 1;
                                    },
                                    .executed => {
                                        try t.expect(ticket.accepted);
                                        ticket.executed = true;
                                        if (ticket.is_state) self.state_executions += 1;
                                    },
                                    else => return error.UnexpectedTerminal,
                                }
                            },
                        }
                    },
                    else => {},
                }
            },
            .pcm => |v| {
                try t.expectEqual(@as(u32, 64), v.frames);
                self.render_frames += v.frames;
            },
            .frontier => |v| if (v.kind == .tick_close and v.outcome == .failed) {
                try t.expectEqual(.prepare_failure_after_control_publication, v.return_path);
                self.preparation_returns += 1;
            },
            .scheduler_progress => |v| if (v.value.site == .scheduler_receipt) {
                // A failed tick may have accepted useful work. The actual
                // command receipt for that lifetime must still appear once.
                const command: ExecutedCommand = .{ .index = v.value.index, .generation = v.value.generation, .ordinal = v.value.value };
                for (self.commands[0..self.command_count]) |prior| try t.expect(!std.meta.eql(prior, command));
                if (self.command_count == self.commands.len) return error.CommandEvidenceCapacity;
                self.commands[self.command_count] = command;
                self.command_count += 1;
            },
            else => {},
        }
    }
};

fn readFailedTickEvidence(parent: std.Io.Dir, destination: []const u8, testing: *const example.Testing) !FailedTickEvidence {
    const f = replay.format;
    const directory = try parent.openDir(t.io, destination, .{ .follow_symlinks = false });
    defer directory.close(t.io);
    const file = try directory.openFile(t.io, "recording.smecau", .{ .mode = .read_only, .follow_symlinks = false });
    defer file.close(t.io);
    const length = (try file.stat(t.io)).size;
    const page = try a.alloc(u8, f.page_bytes);
    defer a.free(page);
    if (try file.readPositionalAll(t.io, page[0..f.header_bytes], 0) != f.header_bytes) return error.UnexpectedEof;
    const recording_header = try f.decodeHeader(page[0..f.header_bytes]);
    try t.expectEqual(@as(u32, 256), recording_header.identity.quantum_frames);
    var reader = try f.Reader.init(recording_header);
    var forced_reads = false;
    var forced_range = false;
    var evidence: FailedTickEvidence = .{};
    var offset: u64 = f.header_bytes;
    while (offset < length) {
        if (try file.readPositionalAll(t.io, page[0..8], offset) != 8) return error.UnexpectedEof;
        if (std.mem.eql(u8, page[0..8], "SMECTM01")) {
            try t.expectEqual(@as(u64, f.terminal_bytes), length - offset);
            if (try file.readPositionalAll(t.io, page[0..f.terminal_bytes], offset) != f.terminal_bytes) return error.UnexpectedEof;
            _ = try reader.acceptTerminal(page[0..f.terminal_bytes]);
            offset += f.terminal_bytes;
            break;
        }
        if (try file.readPositionalAll(t.io, page[0..f.page_header_bytes], offset) != f.page_header_bytes) return error.UnexpectedEof;
        var decoder: f.Decoder = .{ .bytes = page[0..f.page_header_bytes] };
        const header = try decoder.get(f.PageHeader);
        if (header.payload_bytes > f.max_page_payload) return error.InvalidLength;
        const count = f.page_header_bytes + @as(usize, header.payload_bytes);
        if (try file.readPositionalAll(t.io, page[0..count], offset) != count) return error.UnexpectedEof;
        var records = try reader.acceptPage(page[0..count]);
        while (try records.next()) |record| {
            try evidence.observe(record);
            if (testing.force_consumed_interleave) switch (record) {
                .acceptance => |event| if (event.acceptance) |observed| {
                    if (observed.selected) |selected| if (observed.ring_writable) |first| if (observed.ring_publish.availability) |second| {
                        if (selected.handle.index == testing.consumed_index and selected.handle.generation == testing.consumed_generation and first.consumed == testing.consumed_first and second.consumed == testing.consumed_second) forced_reads = true;
                    };
                },
                .stream_consumed_range => |range| {
                    if (range.key.ordinal == testing.consumed_call and range.index == testing.consumed_index and range.generation == testing.consumed_generation) {
                        try t.expect(range.first < testing.consumed_first);
                        try t.expect(testing.consumed_second < range.last);
                        forced_range = true;
                    }
                },
                else => {},
            };
        }
        offset += count;
    }
    if (testing.force_consumed_interleave) {
        try t.expect(forced_reads);
        try t.expect(forced_range);
    }
    try t.expectEqual(length, offset);
    _ = try reader.finishEOF();
    try t.expect(evidence.control_args == null);
    try t.expectEqual(evidence.render_calls * 64, evidence.render_frames);
    for (evidence.tickets[0..evidence.ticket_count]) |ticket| try t.expect(ticket.terminal);
    return evidence;
}

fn failedTickRecompute(cut: @FieldType(example.Testing, "cut")) !void {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var testing: example.Testing = .{ .cut = cut };
    const args: example.Arguments = .{
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "failed-tick",
        .initial_state = "early-calm",
        .quanta = 16,
        .testing = &testing,
    };
    // The test hook advances real Render on its persistent owned role after
    // Control sampled its accepted frame. It supplies no expected error/PCM.
    try example.record(a, t.io, bytes, file, temp.dir, args);
    try t.expectEqual(@as(u32, 1), testing.forced);
    try t.expect(testing.failed_ticks >= 1);
    const evidence = try readFailedTickEvidence(temp.dir, args.destination, &testing);
    try t.expect(evidence.failed_ticks >= 1 and evidence.recovered_after_failure);
    try t.expectEqual(evidence.failed_ticks, evidence.preparation_returns);
    try t.expectEqual(@as(u64, 1), evidence.state_executions);
    try t.expect(evidence.command_count > 0);
    if (cut == .cold_supply) {
        try t.expect(evidence.state_rejections >= 1 and evidence.state_submissions >= 2);
    }
    // The new owner's ordinary executor must independently return InvalidState
    // at the same reached atomic cut and execute the later new-tick operations.
    // No recording-only test barrier is installed in this owner.
    var replay_args = args;
    replay_args.testing = null;
    try example.recompute(a, t.io, bytes, file, temp.dir, replay_args);
}

test "public causal cold failed tick consumes rejection before new ticket and fresh owner recovery" {
    try failedTickRecompute(.cold_supply);
}

test "public causal active failed tick retains exactly once effects through fresh owner recovery" {
    try failedTickRecompute(.active_supply);
}

test "public causal stopped visibility requires a real gate and Control acknowledgement before source retirement and joins" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var testing: example.Testing = .{ .force_visibility_drain = true };
    const args: example.Arguments = .{
        .bank_path = "unused",
        .source_path = "unused",
        .parent_path = "unused",
        .destination = "stopped-visibility",
        .initial_state = "early-calm",
        .quanta = 16,
        .testing = &testing,
    };
    // Actual Worker completion is accepted after the stop gate captured its
    // frontier. Stop execution and zero lower obligations are both checked
    // before ordinary finalization must service the remaining visibility.
    try example.record(a, t.io, bytes, file, temp.dir, args);
    try t.expectEqual(@as(u32, 1), testing.visibility_forced);
    try t.expect(testing.visibility_published_head > testing.visibility_captured_frontier);
    try t.expect(testing.visibility_post_stop_read < testing.visibility_published_head);
    try t.expectEqual(@as(u32, 1), testing.drain_visibility_only);
    try t.expectEqual(@as(u32, 1), testing.drain_visibility_acknowledged);
    try t.expect(testing.sources_retired and testing.render_joined and testing.worker_joined);
    const evidence = try readFailedTickEvidence(temp.dir, args.destination, &testing);
    try t.expectEqual(@as(u64, 1), evidence.state_executions);
    // Replay independently executes the recorded roles and admissions. It has
    // no recording-only frontier barrier or expected engine result installed.
    var replay_args = args;
    replay_args.testing = null;
    try example.recompute(a, t.io, bytes, file, temp.dir, replay_args);
}

test "public replay exhausted cleanup is cumulative and never starts new owner work" {
    // No engine/owner is installed. Exhaustion must return before either is
    // accessed; this also verifies no implicit start/stop/free is attempted.
    var session: replay.Session = .{};
    session.state = .failed;
    session.control_thread = std.Thread.getCurrentId();
    session.options.wait_steps = 2;
    session.cleanup_work = 2;
    session.diagnostic_seen = std.math.maxInt(u32);
    session.load_request.store(1, .release);
    for (0..3) |_| {
        try t.expectError(error.DrainPending, session.abortAndJoin());
        try t.expect(session.cleanupBudgetExhausted());
        try t.expectEqual(@as(u64, 2), session.cleanup_work);
        try t.expectEqual(@as(u64, 1), session.load_request.load(.acquire));
        try t.expectEqual(@as(u64, 0), session.cleanup_worker_consumed);
        try t.expect(!session.cleanup_complete and !session.cleanup_stop_started);
    }
}
test "public replay exhausted cleanup consumes late one-shot acknowledgements once" {
    var session: replay.Session = .{};
    session.state = .failed;
    session.control_thread = std.Thread.getCurrentId();
    session.options.wait_steps = 1;
    session.cleanup_work = 1;
    session.diagnostic_seen = std.math.maxInt(u32);
    session.load_request.store(3, .release);
    session.load_returned.store(3, .release);
    session.load_result = error.LateWorkerFailure;
    session.render_request.store(2, .release);
    session.render_returned.store(2, .release);
    session.recovery_render_result = {};
    try t.expectError(error.DrainPending, session.abortAndJoin());
    try t.expectEqual(@as(u64, 3), session.cleanup_worker_consumed);
    try t.expectEqual(@as(u64, 2), session.cleanup_render_consumed);
    try t.expectEqual(error.LateWorkerFailure, session.cleanup_late_error.?);
    session.load_result = error.AlreadyConsumed;
    session.recovery_render_result = error.AlreadyConsumed;
    try t.expectError(error.DrainPending, session.abortAndJoin());
    try t.expectEqual(@as(u64, 3), session.load_request.load(.acquire));
    try t.expectEqual(@as(u64, 2), session.render_request.load(.acquire));
    try t.expectEqual(@as(u64, 1), session.cleanup_work);
    try t.expect(!session.cleanup_complete);
}

test "public causal affine consume comparator checks every actual release and zero touch terminal" {
    try replay.testConsumedRangeComparators();
}

fn comparisonTerminals(h: replay.format.Header) [5]replay.format.Record {
    const f = replay.format;
    var frontier = std.mem.zeroes(f.frontier.Terminal);
    frontier.incarnation = h.bindings.frontier.incarnation;
    frontier.generation = h.bindings.frontier.generation;
    frontier.owner_identity = h.bindings.frontier.owner_identity;
    frontier.interval_id = h.session.interval_id;
    frontier.reason = .owner_boundary;
    var acceptance = std.mem.zeroes(f.acceptance.Terminal);
    acceptance.incarnation = h.bindings.acceptance.incarnation;
    acceptance.generation = h.bindings.acceptance.generation;
    acceptance.owner_identity = h.bindings.acceptance.owner_identity;
    acceptance.interval_id = h.session.interval_id;
    acceptance.reason = .owner_boundary;
    var readiness = std.mem.zeroes(f.readiness.Terminal);
    readiness.incarnation = h.bindings.readiness.incarnation;
    readiness.generation = h.bindings.readiness.generation;
    readiness.manifest = h.bindings.readiness_manifest;
    var render = std.mem.zeroes(f.render.Terminal);
    render.incarnation = h.bindings.render.incarnation;
    render.generation = h.bindings.render.generation;
    render.manifest = h.bindings.render_manifest;
    render.reason = .host_quiescent;
    return .{ .{ .frontier_terminal = frontier }, .{ .acceptance_terminal = acceptance }, .{ .readiness_terminal = readiness }, .{ .render_terminal = render }, .{ .group_event_queue_terminal = .{ .epoch = 1, .head = 0, .tail = 0 } } };
}
fn relabeledHeader(header: replay.format.Header) replay.format.Header {
    var h = header;
    h.session.incarnation += 100;
    inline for (.{ "frontier", "acceptance", "readiness", "render" }) |field| {
        const peer = &@field(h.bindings, field);
        peer.incarnation += 100;
        peer.generation += 100;
        peer.owner_identity += 100;
    }
    inline for (.{ "readiness_manifest", "render_manifest" }) |field| {
        const manifest = &@field(h.bindings, field);
        manifest.control_frontier = h.bindings.frontier;
        manifest.stream_acceptance = h.bindings.acceptance;
        manifest.renderer_identity = h.bindings.render.owner_identity;
        manifest.music_handle_incarnation += 100;
    }
    h.bindings.readiness_manifest.render_incarnation = h.bindings.render.incarnation;
    h.bindings.readiness_manifest.render_generation = h.bindings.render.generation;
    return h;
}

test "public verified replay includes all five complete terminals and only relabels local identities" {
    const h = @import("causal_recording_format_test.zig").header();
    const relabeled = relabeledHeader(h);
    try h.validate();
    try relabeled.validate();
    try t.expectEqualDeep(replay.Session.testNormalizedHeader(h), replay.Session.testNormalizedHeader(relabeled));
    var changed_header = h;
    changed_header.identity.seed += 1;
    try t.expect(!std.meta.eql(replay.Session.testNormalizedHeader(h), replay.Session.testNormalizedHeader(changed_header)));
    changed_header = h;
    changed_header.bindings.readiness_manifest.initial_observation_sequence += 2;
    try t.expect(!std.meta.eql(replay.Session.testNormalizedHeader(h), replay.Session.testNormalizedHeader(changed_header)));
    changed_header = h;
    changed_header.bindings.render_manifest.transport_epoch += 1;
    try t.expect(!std.meta.eql(replay.Session.testNormalizedHeader(h), replay.Session.testNormalizedHeader(changed_header)));
    changed_header = h;
    changed_header.bindings.render_manifest.capture_reconciliation = !h.bindings.render_manifest.capture_reconciliation;
    try t.expect(!std.meta.eql(replay.Session.testNormalizedHeader(h), replay.Session.testNormalizedHeader(changed_header)));
    const storage = try a.create(replay.Storage);
    defer a.destroy(storage);
    storage.* = .{};
    var session: replay.Session = .{ .storage = storage };
    const expected = comparisonTerminals(h);
    const equal_labels = comparisonTerminals(relabeled);
    try session.testComparedRecords(&expected, &equal_labels);
    try t.expectEqual(@as(u64, 1), storage.actual_counts[3]);
    try t.expectEqual(@as(u64, 1), storage.actual_counts[4]);
    try t.expectEqual(@as(u64, 1), storage.actual_counts[5]);
    try t.expectEqual(@as(u64, 1), storage.actual_counts[6]);
    try t.expectEqual(@as(u64, 1), storage.actual_counts[7]);
    for (0..expected.len) |index| {
        var changed = expected;
        switch (changed[index]) {
            .frontier_terminal => |*v| v.planning_queries += 1,
            .acceptance_terminal => |*v| v.operation_attempts += 1,
            .readiness_terminal => |*v| v.final_observation_sequence += 2,
            .render_terminal => |*v| v.final_gate += 1,
            .group_event_queue_terminal => |*v| v.epoch += 1,
            else => unreachable,
        }
        try t.expectError(error.OutputMismatch, session.testComparedRecords(&expected, &changed));
        var missing: [4]replay.format.Record = undefined;
        var next: usize = 0;
        for (expected, 0..) |record, ordinal| if (ordinal != index) {
            missing[next] = record;
            next += 1;
        };
        try t.expectError(error.OutputMismatch, session.testComparedRecords(&expected, &missing));
        var extra: [6]replay.format.Record = undefined;
        @memcpy(extra[0..expected.len], &expected);
        extra[expected.len] = expected[index];
        try t.expectError(error.OutputMismatch, session.testComparedRecords(&expected, &extra));
    }
    // Failure and incomplete coverage must never be hidden by normalization.
    var failed = expected;
    failed[2].readiness_terminal.incomplete = true;
    try t.expectError(error.OutputMismatch, session.testComparedRecords(&expected, &failed));
    failed = expected;
    failed[3].render_terminal.suppressed_work = true;
    try t.expectError(error.OutputMismatch, session.testComparedRecords(&expected, &failed));
}

const EmptyProofSource = struct {
    bytes: []u8,
    proof: replay.format.PcmProof,
    fn create() !EmptyProofSource {
        const f = replay.format;
        var h = @import("causal_recording_format_test.zig").header();
        h.bindings.readiness_manifest.capture_acquisitions = true;
        h.bindings.readiness_manifest.capture_reconciliation = true;
        h.bindings.render_manifest.capture_reconciliation = true;
        h.bindings.render_manifest.capture_terminal_invalidations = true;
        var chain = try f.Chain.init(h);
        const buffer = try a.alloc(u8, f.header_bytes + f.page_bytes + f.terminal_bytes);
        errdefer a.free(buffer);
        var used = (try f.encodeHeader(h, buffer)).len;
        var payload: [5 * f.max_record_bytes]u8 = undefined;
        var count: usize = 0;
        for (comparisonTerminals(h)) |record| count += (try f.encodeRecord(record, payload[count..])).len;
        used += (try chain.encodePage(payload[0..count], 5, buffer[used..])).len;
        const terminal = try chain.finish(f.PcmAccumulator.init().finish());
        used += (try f.encodeTerminal(terminal, buffer[used..])).len;
        return .{ .bytes = try a.realloc(buffer, used), .proof = try f.PcmProof.init(h, terminal) };
    }
    fn read(raw: *anyopaque, offset: u64, output: []u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or output.len > self.bytes.len - offset) return error.UnexpectedEof;
        @memcpy(output, self.bytes[@intCast(offset)..][0..output.len]);
    }
    fn source(self: *@This()) replay.ImmutableSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};

test "public verified replay capability rejects missing copied wrong and cancelled proofs" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        cleanup(session) catch @panic("capability test retained live resources");
        runtime.destroy() catch @panic("capability owner did not drain");
    }
    const load = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    const absent = session.recorder.beginForVerifiedReplay(.{}, 1, session);
    try t.expect(absent == .not_started);
    try t.expectEqual(error.InvalidState, absent.not_started);
    try t.expect(storage.capture.verified_replay == null and !storage.capture.comparison_only);
    var source = try EmptyProofSource.create();
    defer a.free(source.bytes);
    // A real Reader, full Validator, actual EOF and proof binding, not a forged
    // finished flag. The empty tape is used only for admission authentication.
    try session.testPreflightForAdmission(source.source(), source.proof);
    try t.expect(storage.preflight_validator.finished and !storage.preflight_validator.failed);
    try session.requireVerifiedAdmission(&session.recorder, session.header.limits, session.header.session.interval_id);
    var copied = session.*;
    try t.expectError(error.InvalidState, copied.requireVerifiedAdmission(&copied.recorder, session.header.limits, session.header.session.interval_id));
    var other_recorder = session.recorder;
    try t.expectError(error.InvalidState, session.requireVerifiedAdmission(&other_recorder, session.header.limits, session.header.session.interval_id));
    const original_seed = session.header.identity.seed;
    session.header.identity.seed +%= 1;
    try t.expectError(error.InvalidState, session.requireVerifiedAdmission(&session.recorder, session.header.limits, session.header.session.interval_id));
    session.header.identity.seed = original_seed;
    try session.requireVerifiedAdmission(&session.recorder, session.header.limits, session.header.session.interval_id);
    // Calling the fixed finalizer before genuine attachment/joins can never
    // certify the proof. Its failure is sticky, and ordinary cleanup owns joins.
    try t.expectError(error.InvalidState, session.finishVerifiedReplay(&session.recorder));
    try t.expect(!session.verified_proof.?.complete and session.abort.load(.acquire));
    try t.expect(!storage.capture.comparison_only and storage.capture.sealed_terminal == null);
    try t.expectError(error.InvalidState, session.requireVerifiedAdmission(&session.recorder, session.header.limits, session.header.session.interval_id));
    try cleanup(session);
    joined = true;
    try t.expectEqual(replay.State.failed, session.state);
    try t.expect(session.cleanup_complete and session.recorder.render_driver.joined and session.recorder.worker_driver.joined);
    try t.expect(storage.capture.sealed_terminal == null and !storage.capture.export_claimed.load(.acquire));
    try runtime.destroy();
}

test "public verified replay real DrainRequired retry cannot leak bypass into generic no-op comparison" {
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temp.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        session.test_worker_host_gate.store(0, .release);
        cleanup(session) catch @panic("mode retry test retained live resources");
        runtime.destroy() catch @panic("mode retry owner did not drain");
    }
    const load = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    var source = try EmptyProofSource.create();
    defer a.free(source.bytes);
    try session.testPreflightForAdmission(source.source(), source.proof);
    // Hold the original Worker outside engine work, before it can acknowledge
    // the next safe-point pause. No parked/returned flags are manufactured.
    session.test_worker_host_gate.store(1, .release);
    for (0..100_000) |_| {
        if (session.test_worker_host_gate.load(.acquire) == 2) break;
        std.Thread.yield() catch {};
    } else return error.WorkerDidNotReachHostGate;
    try t.expect(!session.recorder.worker_driver.parked.load(.acquire));
    const refused = session.recorder.beginForVerifiedReplay(session.header.limits, session.header.session.interval_id, session);
    try t.expect(refused == .not_started);
    try t.expectEqual(error.DrainRequired, refused.not_started);
    try t.expect(storage.capture.capture == null and storage.capture.verified_replay == null and !storage.capture.comparison_only);
    const Ignore = struct {
        fn record(_: *anyopaque, _: replay.format.Record) anyerror!void {}
    };
    const generic_refused = session.recorder.beginForReplay(.{}, 1, .{ .context = session, .record = Ignore.record });
    try t.expect(generic_refused == .not_started);
    try t.expectEqual(error.DrainRequired, generic_refused.not_started);
    try t.expect(storage.capture.verified_replay == null and !storage.capture.comparison_only);
    session.test_worker_host_gate.store(0, .release);
    for (0..100_000) |_| switch (session.recorder.beginForReplay(.{}, 1, .{ .context = session, .record = Ignore.record })) {
        .not_started => |err| if (err == error.DrainRequired) {
            std.Thread.yield() catch {};
        } else return err,
        .started => |result| {
            try result.engine_result;
            try t.expectEqual(music.CausalRecordingV1.Failure.none, result.recording_failure);
            break;
        },
    } else return error.BeginDidNotPark;
    try t.expect(storage.capture.comparison_only and storage.capture.verified_replay == null and storage.capture.comparator != null);
    const tick = session.recorder.controlTick(16);
    try t.expect(tick == .started);
    _ = try tick.started.engine_result;
    _ = try session.recorder.serviceReplayAssembler(4096);
    try t.expect(storage.capture.validator.cursor.records != 0);
    try t.expectEqual(storage.capture.cursor.?.records, storage.capture.validator.cursor.records);
    const retired = session.recorder.retireDrainedSources();
    try t.expect(retired == .started);
    try retired.started.engine_result;
    for (0..32) |_| {
        try session.testCleanupWorker();
        if (runtime.owner.generation.?.retirementAcknowledged()) break;
    } else return error.SourcesDidNotRetire;
    try session.recorder.joinProducers();
    // All real joins and terminals are used. Inject one semantic terminal
    // total that Cursor accepts: the generic live Validator must reject it.
    session.recorder.test_render_terminal_gate_delta = 1;
    const sealed = session.recorder.trySealQuiescent();
    try t.expect(sealed == .started);
    try t.expectError(error.IncompleteTrace, sealed.started.engine_result);
    try t.expect(storage.capture.validator.failed and !storage.capture.validator.finished);
    try t.expectEqual(music.CausalRecordingV1.Phase.sealed, session.recorder.phase);
    try t.expect(!session.verified_proof.?.complete and storage.capture.sealed_terminal == null);
    try t.expect(!(try session.recorder.status()).complete);
    try t.expect(!storage.capture.export_claimed.load(.acquire));
    try cleanup(session);
    joined = true;
    try t.expect(session.cleanup_complete);
    try runtime.destroy();
}

/// Reuse the already recorded real fixture, but independently load a new owner.
/// Only the final terminal total is fault-injected after genuine producer joins;
/// every operation, checkpoint, provider read, PCM sample and join remains real.
fn requireLateVerifiedFinalizerFailure(compiled: []const u8, bank_file: std.Io.File, parent: std.Io.Dir, args: example.Arguments) !void {
    const f = replay.format;
    const directory = try parent.openDir(t.io, args.destination, .{ .follow_symlinks = false });
    defer directory.close(t.io);
    const recording_file = try directory.openFile(t.io, "recording.smecau", .{ .mode = .read_only, .follow_symlinks = false });
    defer recording_file.close(t.io);
    const length = (try recording_file.stat(t.io)).size;
    if (length > f.max_file_bytes or length < f.header_bytes + f.terminal_bytes) return error.InvalidLength;
    const immutable_bytes = try a.alloc(u8, @intCast(length));
    defer a.free(immutable_bytes);
    if (try recording_file.readPositionalAll(t.io, immutable_bytes, 0) != immutable_bytes.len) return error.UnexpectedEof;
    // This private test-owned snapshot is never written again and outlives every
    // callback, including failed replay cleanup. No read substitutes expected PCM.
    const Immutable = struct {
        bytes: []const u8,
        fn read(raw: *anyopaque, offset: u64, output: []u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (offset > self.bytes.len or output.len > self.bytes.len - offset) return error.UnexpectedEof;
            @memcpy(output, self.bytes[@intCast(offset)..][0..output.len]);
        }
    };
    var source: Immutable = .{ .bytes = immutable_bytes };
    const proof_file = try directory.openFile(t.io, "original.causalpcm", .{ .mode = .read_only, .follow_symlinks = false });
    defer proof_file.close(t.io);
    var proof_bytes: [f.pcm_proof_bytes]u8 = undefined;
    try t.expectEqual(@as(u64, proof_bytes.len), (try proof_file.stat(t.io)).size);
    if (try proof_file.readPositionalAll(t.io, &proof_bytes, 0) != proof_bytes.len) return error.UnexpectedEof;
    const proof = try f.decodePcmProof(&proof_bytes);
    var runtime = try example.Runtime.create(a, t.io, compiled, bank_file, args.seed);
    const storage = try a.create(replay.Storage);
    storage.* = .{};
    const session = try a.create(replay.Session);
    session.* = .{};
    try session.init(runtime.owner, storage);
    var joined = false;
    defer if (joined) {
        a.destroy(session);
        a.destroy(storage);
    };
    errdefer {
        cleanup(session) catch @panic("late finalizer failure retained live resources");
        runtime.destroy() catch @panic("late finalizer owner did not drain");
    }
    const load = try runtime.beginLoad(compiled);
    for (0..32) |_| {
        _ = try session.workerOneForLoad();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    const worker = session.worker_thread.load(.acquire);
    // closeJoined applies this hook only after both real joins and when it has
    // obtained the genuine Render terminal. Raw Cursor accepts final_gate, so
    // the dedicated all-record digest comparison must be the rejecting proof.
    session.recorder.test_render_terminal_gate_delta = 1;
    try t.expectError(error.IncompleteTrace, session.recompute(.{ .context = &source, .length = length, .read_at = Immutable.read }, proof, .{}));
    try t.expectEqual(replay.State.failed, session.state);
    try t.expect(session.failure.load(.acquire) == .comparator);
    try t.expect(session.abort.load(.acquire) and !session.verified_proof.?.complete);
    try t.expectEqual(music.CausalRecordingV1.Phase.sealed, session.recorder.phase);
    try t.expect(session.recorder.render_driver.joined and session.recorder.worker_driver.joined);
    try t.expect(session.recorder.sources_retiring and runtime.owner.generation.?.retirementAcknowledged());
    try t.expect(!session.hooks_installed);
    try t.expect(storage.capture.comparison_only and storage.capture.verified_replay == session and storage.capture.comparator == null);
    try t.expect(storage.capture.recordingFailure() != .none and storage.capture.assembly_failure == null);
    try t.expect(!(try session.recorder.status()).complete);
    try t.expect(storage.capture.sealed_terminal == null and !storage.capture.export_claimed.load(.acquire));
    try t.expectEqual(@as(u64, 0), storage.capture.validator.cursor.records);
    try t.expect(!storage.capture.validator.finished);
    // Prove this is a late digest refusal, not an earlier failed operation,
    // missing checkpoint/terminal, incomplete cursor, or PCM divergence.
    try storage.capture.cursor.?.finish();
    try proof.requirePcm(storage.capture.pcm.finish());
    for (&session.finished) |*finished| try t.expect(finished.load(.acquire));
    for (storage.graph[0..storage.graph_count]) |edge| try t.expect(edge.source_seen and edge.target_seen);
    for (storage.checks[0..storage.check_count]) |check| try t.expect(check.seen);
    for (storage.consumed_ranges[0..storage.consumed_range_count]) |range| try t.expect(!range.before_pending and range.seen == range.value.count);
    try t.expectEqualDeep(storage.expected_counts, storage.actual_counts);
    try t.expect(storage.actual_counts[6] != 0);
    for (storage.expected_hash, storage.actual_hash, 0..) |expected, actual, lane| {
        var eh = expected;
        var ah = actual;
        var expected_digest: [32]u8 = undefined;
        var actual_digest: [32]u8 = undefined;
        eh.final(&expected_digest);
        ah.final(&actual_digest);
        try t.expect(std.mem.eql(u8, &expected_digest, &actual_digest) == (lane != 6));
    }
    try t.expectEqual(worker, runtime.owner.worker_thread.?);
    try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
    try cleanup(session);
    joined = true;
    try t.expectEqual(music.CausalRecordingV1.Phase.detached, session.recorder.phase);
    try t.expect(runtime.owner.causal_driver_pin == null and session.cleanup_complete);
    try t.expectEqual(replay.State.failed, session.state);
    try t.expect(!session.verified_proof.?.complete);
    const after = .{
        .work = session.cleanup_work,
        .tick = runtime.owner.tick,
        .frame = runtime.renderer.renderFrame(),
        .control = session.recorder.control_ordinal,
        .worker = session.load_request.load(.acquire),
        .render = session.render_request.load(.acquire),
        .reads = runtime.provider.file_reads,
        .tickets = runtime.owner.ingress.next_ticket.load(.acquire),
    };
    try session.abortAndJoin();
    try t.expectEqual(after.work, session.cleanup_work);
    try t.expectEqual(after.tick, runtime.owner.tick);
    try t.expectEqual(after.frame, runtime.renderer.renderFrame());
    try t.expectEqual(after.control, session.recorder.control_ordinal);
    try t.expectEqual(after.worker, session.load_request.load(.acquire));
    try t.expectEqual(after.render, session.render_request.load(.acquire));
    try t.expectEqual(after.reads, runtime.provider.file_reads);
    try t.expectEqual(after.tickets, runtime.owner.ingress.next_ticket.load(.acquire));
    try runtime.destroy();
}

test "public causal replay compares claim tokens and holders without relabeling" {
    try replay.testClaimComparatorIdentity();
}
