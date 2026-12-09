//! New local wire and read-only panel consumers, all uncompiled source cases.
const std = @import("std");
const music = @import("music");
const f = @import("sme-runtime-v1-fixture");
const model = @import("sme-debug-model");
const panel = @import("sme-debug-panels");
const wire = music.RuntimeDebugWireV2;
const observer = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const t = std.testing;
const a = t.allocator;

fn packet(output: []u8, kind: wire.Kind, sequence: u64, nonce: wire.Nonce, payload_bytes: usize) ![]const u8 {
    try wire.encodeEnvelope(output, .{ .kind = kind, .payload_bytes = @intCast(payload_bytes), .request_sequence = sequence, .nonce = nonce });
    return output[0 .. wire.prefix_bytes + payload_bytes];
}

/// Positive typed-record cases deliberately consume each real pre-start status
/// publication. Slow-consumer source loss is a separate live/transport oracle.
fn loadWithStatusDrain(run: *f.Run, host: *bridge.Host) !void {
    try t.expect((try host.poll()) == .frame);
    try t.expectEqual(@as(u32, 0), host.frame.header.record_count);
    try run.load();
    for (0..observer.publication_capacity) |_| {
        try t.expect((try host.poll()) == .frame);
        try t.expectEqual(@as(u32, 0), host.frame.header.record_count);
    }
    try t.expect((try host.poll()) == .empty);
}

fn hasPanelLabel(panels: *const panel.Panels, expected: []const u8) bool {
    for (0..panels.count) |i| if (std.mem.eql(u8, panels.rowAt(i).?.label(), expected)) return true;
    return false;
}

fn expectFooterPanelRows(panels: *const panel.Panels, footer: observer.Footer, transport_drops: u64, skipped: u64) !void {
    var text: [panel.text_bytes]u8 = undefined;
    const status = footer.last_status;
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "Final debug attempts {d}; status observation {d}; context {d}", .{ footer.attempted_publications, status.observation_sequence, status.context })));
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "State {s}; committed state {d}; segment {d}; pending={any}", .{ @tagName(status.state), @intFromEnum(status.committed_state), @intFromEnum(status.committed_segment), status.pending })));
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "Observed Render frame {d}; transport epoch {d}; sample leases {d}", .{ status.render_frame, status.transport_epoch, status.outstanding_sample_leases })));
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "Debug loss: publications={d}, records={d}, unsent transport frames={d}, skipped={d}", .{ footer.loss.dropped_publications, footer.loss.dropped_records, transport_drops, skipped })));
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "Canonical history incomplete={any}; no complete recording/recompute claim", .{footer.canonical_history_incomplete})));
    try t.expect(hasPanelLabel(panels, try std.fmt.bufPrint(&text, "Closed: {s}; final frame {d}", .{ @tagName(footer.reason), status.render_frame })));
    try t.expect(!hasPanelLabel(panels, "Waiting for the first owned status/trace publication"));
}

test "local wire hello byte golden uses fixed widths and exact length limits" {
    var bytes: [wire.max_request_bytes]u8 = undefined;
    const value = try wire.encodeRequest(&bytes, .hello, 1, wire.zero_nonce, .{});
    const golden = "534d4544424730320200010012000000010000000000000000000000000000000000000000000000000001000200688600000700000000000000";
    var decoded: [wire.max_request_bytes]u8 = undefined;
    try t.expectEqualSlices(u8, try std.fmt.hexToBytes(&decoded, golden), value);
    const envelope = try wire.decodeEnvelope(value[0..wire.prefix_bytes], wire.max_request_bytes);
    try t.expectEqual(@as(u32, 18), envelope.payload_bytes);
    const hello = try wire.decodeHello(value[wire.prefix_bytes..]);
    try t.expect(wire.validateHello(hello) == null);
    try t.expectEqual(wire.Reject.protocol_version, wire.validateHello(.{ .protocol_minor = 1 }).?);
    try t.expectEqual(wire.Reject.trace_version, wire.validateHello(.{ .trace_version = 3 }).?);
    try t.expectEqual(wire.Reject.message_size, wire.validateHello(.{ .max_response_bytes = wire.max_response_bytes - 1 }).?);
    bytes[8] = 1;
    try t.expectError(error.ProtocolVersionMismatch, wire.decodeEnvelope(bytes[0..wire.prefix_bytes], wire.max_request_bytes));
}

test "actual owned Control frames round-trip exact status and typed trace without ABI serialization" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    try loadWithStatusDrain(run, host);
    _ = try run.start();
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    const decoded = try a.create(observer.Frame);
    defer a.destroy(decoded);
    var rows: usize = 0;
    while (true) switch (try host.poll()) {
        .empty => break,
        .closed => return error.UnexpectedClosed,
        .frame => {
            // The wire reads the defined prefix only; it must never serialize or
            // compare the unused suffix, whose storage may be undefined.
            for (host.frame.records[host.frame.header.record_count..]) |*row| row.* = undefined;
            const size = try wire.encodeFrame(bytes, &host.frame, 3);
            const result = try wire.decodeFrame(bytes[0..size], decoded);
            try t.expectEqual(@as(u64, 3), result.transport_dropped_frames);
            try t.expectEqualDeep(host.frame.header, decoded.header);
            for (0..host.frame.header.record_count) |i| try t.expectEqualDeep(host.frame.records[i], decoded.records[i]);
            rows += decoded.header.record_count;
            try t.expectError(error.Truncated, wire.decodeFrame(bytes[0 .. size - 1], decoded));
        },
    };
    try t.expect(rows > 0);
}

test "local receiver accepts welcome then rejects stale session without replacing exact live values" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    var request: [wire.max_request_bytes]u8 = undefined;
    _ = try receiver.request(&request, .hello);
    const nonce: wire.Nonce = @splat(17);
    const welcome_size = try wire.encodeWelcome(bytes[wire.prefix_bytes..], .{ .protocol_minor = wire.minor, .observer_version = observer.version,
        .trace_version = music.trace.schema.version, .max_response_bytes = wire.max_response_bytes,
        .supported_sections = wire.supported_sections, .subscription = handle, .transport_dropped_frames = 0 });
    try receiver.accept(try packet(bytes, .welcome, 1, nonce, welcome_size));
    _ = try receiver.request(&request, .poll);
    try t.expectError(error.ResponsePending, receiver.request(&request, .poll));
    try t.expect((try host.poll()) == .frame);
    const frame_size = try wire.encodeFrame(bytes[wire.prefix_bytes..], &host.frame, 0);
    try receiver.accept(try packet(bytes, .frame, 2, nonce, frame_size));
    const accepted = receiver.view.?.latest.?;
    _ = try receiver.request(&request, .poll);
    var stale = nonce;
    stale[0] ^= 1;
    try t.expectError(error.StaleSession, receiver.accept(try packet(bytes, .frame, 3, stale, frame_size)));
    try t.expectEqual(model.WireReceiverState.failed, receiver.state);
    try t.expectEqualDeep(accepted, receiver.view.?.latest.?);
    receiver.reset();
    try t.expect(receiver.view == null and receiver.state == .disconnected);
}

test "GPU panel model retains actual input positions schedule fields and unavailable sections" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    const live = try model.LiveModel.create(a, handle, @sizeOf(model.LiveModel));
    defer live.destroy();
    const panels = try panel.Panels.create(a, @sizeOf(panel.Panels));
    defer panels.destroy();
    try loadWithStatusDrain(run, host);
    _ = try run.start();
    var exact: usize = 0;
    while (true) switch (try host.poll()) {
        .empty => break,
        .closed => return error.UnexpectedClosed,
        .frame => {
            try live.accept(&host.frame);
            try panels.fromLive(live, .connected, 0);
            var unavailable: usize = 0;
            for (0..panels.count) |i| {
                const row = panels.rowAt(i).?;
                if (row.tone == .unavailable) unavailable += 1;
                if (row.fact) |fact| {
                    const ordinal = row.source_ordinal.?;
                    try t.expect(row.debug_sequence != null);
                    switch (fact) {
                        .input => |input| try t.expectEqualDeep(run.owner.replayInputs()[@intCast(ordinal)], input),
                        .schedule => |schedule| try t.expectEqualDeep(run.owner.scheduleRecords()[@intCast(ordinal)], schedule),
                    }
                    exact += 1;
                }
            }
            try t.expectEqual(@as(usize, 4), unavailable);
            try t.expect(panels.count <= panel.max_rows);
        },
    };
    try t.expect(exact > 0);
    try panels.select(0);
    try t.expectEqual(@as(?usize, 0), panels.selected);
    try t.expectError(error.InvalidRow, panels.select(panels.count));
    try panels.fromLive(live, .disconnected, 1);
    try t.expectEqual(panel.Connection.disconnected, panels.connection);
    try t.expect(panels.selected == null);
}

test "closed panels prefer actual lossy footer and retain footer-only reconnect diagnostics" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    var attached = true;
    defer if (attached) run.owner.detachObserverV1(handle) catch unreachable;
    try host.adopt(handle);
    const live = try model.LiveModel.create(a, handle, @sizeOf(model.LiveModel));
    defer live.destroy();
    const panels = try panel.Panels.create(a, @sizeOf(panel.Panels));
    defer panels.destroy();
    try t.expect((try host.poll()) == .frame);
    try live.accept(&host.frame);

    // Keep the real load/start slow-consumer cadence. The retained load frames
    // predate the start facts dropped by the already-full source queue.
    try run.load();
    _ = try run.start();
    for (0..observer.publication_capacity) |_| {
        try t.expect((try host.poll()) == .frame);
        try t.expectEqualDeep(observer.Loss{}, host.frame.header.loss);
        try live.accept(&host.frame);
    }
    const retained = live.latest.?;
    try t.expectEqual(@as(u64, 0), retained.loss.dropped_records);
    try run.owner.detachObserverV1(handle);
    attached = false;
    var closed: ?observer.Footer = null;
    while (closed == null) switch (try host.poll()) {
        .empty => return error.ExpectedFooter,
        // Deliberately keep the older accepted frame in the visible model.
        .frame => {},
        .closed => |footer| closed = footer,
    };
    const footer = closed.?;
    try t.expect(footer.loss.dropped_records > 0);
    try t.expect(footer.last_status.render_frame > retained.status.render_frame);
    try live.close(footer);
    try panels.fromLive(live, .runtime_closed, 5);
    try expectFooterPanelRows(panels, footer, 5, live.skipped_publications);

    // A new transport session can receive the retained immutable footer first.
    // The receiver has no frame, but final status, both loss domains and source
    // incompleteness must remain visible after wire admission.
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    var request: [wire.max_request_bytes]u8 = undefined;
    _ = try receiver.request(&request, .hello);
    const nonce: wire.Nonce = @splat(23);
    const welcome_size = try wire.encodeWelcome(bytes[wire.prefix_bytes..], .{
        .protocol_minor = wire.minor, .observer_version = observer.version,
        .trace_version = music.trace.schema.version, .max_response_bytes = wire.max_response_bytes,
        .supported_sections = wire.supported_sections, .subscription = handle, .transport_dropped_frames = 7,
    });
    try receiver.accept(try packet(bytes, .welcome, 1, nonce, welcome_size));
    try panels.fromLive(receiver.view, .connected, receiver.transport_dropped_frames);
    try t.expect(hasPanelLabel(panels, "Debug loss: source unavailable; unsent transport frames=7, skipped=0"));
    try t.expect(hasPanelLabel(panels, "Canonical history incomplete=unavailable; no complete recording/recompute claim"));
    _ = try receiver.request(&request, .poll);
    const footer_size = try wire.encodeFooter(bytes[wire.prefix_bytes..], footer, 11);
    try receiver.accept(try packet(bytes, .closed, 2, nonce, footer_size));
    try t.expectEqual(model.WireReceiverState.runtime_closed, receiver.state);
    try t.expect(receiver.view.?.latest == null);
    try panels.fromLive(receiver.view, .runtime_closed, receiver.transport_dropped_frames);
    try expectFooterPanelRows(panels, footer, 11, receiver.view.?.skipped_publications);
}

test "local provider receiver and panel construction enforce complete heap budgets" {
    try t.expectError(error.ObserverBudgetExceeded, music.RuntimeDebugLocalProviderV1.Provider.create(a, (try music.RuntimeDebugLocalProviderV1.Provider.requiredBytes()) - 1, .{}));
    try t.expectError(error.ObserverBudgetExceeded, model.WireReceiver.create(a, (try model.WireReceiver.requiredBytes()) - 1));
    try t.expectError(error.ObserverBudgetExceeded, panel.Panels.create(a, @sizeOf(panel.Panels) - 1));
    for (0..3) |index| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, music.RuntimeDebugLocalProviderV1.Provider.create(failing.allocator(), try music.RuntimeDebugLocalProviderV1.Provider.requiredBytes(), .{}));
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "offline and live panels share exact typed row representation without a replay-success state" {
    var recording: model.RecordingModel = .{};
    defer recording.deinit();
    const panels = try panel.Panels.create(a, @sizeOf(panel.Panels));
    defer panels.destroy();
    try panels.fromRecording(&recording, 0, 0);
    try t.expectEqual(panel.Connection.offline, panels.connection);
    try t.expectEqual(@as(usize, 6), panels.count);
    try t.expect(std.mem.indexOf(u8, panels.rowAt(1).?.label(), "unavailable") != null);
    try t.expect(!panels.truncated);
    try panels.fromLive(null, .connecting, 0);
    try t.expectEqual(panel.Connection.connecting, panels.connection);
    for (0..panels.count) |i| try t.expect(panels.rowAt(i).?.fact == null);
}


test "local receiver rejects stale rejection nonce before publishing its reason" {
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    var request: [wire.max_request_bytes]u8 = undefined;
    _ = try receiver.request(&request, .hello);
    const nonce: wire.Nonce = @splat(21);
    const size = try wire.encodeWelcome(bytes[wire.prefix_bytes..], .{
        .protocol_minor = wire.minor, .observer_version = observer.version,
        .trace_version = music.trace.schema.version, .max_response_bytes = wire.max_response_bytes,
        .supported_sections = wire.supported_sections,
        .subscription = .{ .context = 1, .storage_id = 1, .incarnation = 1 }, .transport_dropped_frames = 0,
    });
    try receiver.accept(try packet(bytes, .welcome, 1, nonce, size));
    _ = try receiver.request(&request, .poll);
    var encoder: music.trace.codec.Encoder = .{ .bytes = bytes[wire.prefix_bytes..] };
    try encoder.put(@intFromEnum(wire.Reject.order));
    var stale = nonce;
    stale[0] ^= 1;
    try t.expectError(error.StaleSession, receiver.accept(try packet(bytes, .rejected, 2, stale, encoder.offset)));
    try t.expect(receiver.rejection == null and receiver.state == .failed);
}

test "local receiver rejects trailing rejection bytes before publishing its reason" {
    const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
    defer receiver.destroy();
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    var request: [wire.max_request_bytes]u8 = undefined;
    _ = try receiver.request(&request, .hello);
    const nonce: wire.Nonce = @splat(29);
    const size = try wire.encodeWelcome(bytes[wire.prefix_bytes..], .{
        .protocol_minor = wire.minor, .observer_version = observer.version,
        .trace_version = music.trace.schema.version, .max_response_bytes = wire.max_response_bytes,
        .supported_sections = wire.supported_sections,
        .subscription = .{ .context = 1, .storage_id = 1, .incarnation = 1 }, .transport_dropped_frames = 4,
    });
    try receiver.accept(try packet(bytes, .welcome, 1, nonce, size));
    const accepted_view = receiver.view.?;
    _ = try receiver.request(&request, .poll);
    var encoder: music.trace.codec.Encoder = .{ .bytes = bytes[wire.prefix_bytes..] };
    try encoder.put(@intFromEnum(wire.Reject.order));
    try encoder.put(@as(u8, 0));
    try t.expectError(error.TrailingBytes, receiver.accept(try packet(bytes, .rejected, 2, nonce, encoder.offset)));
    try t.expect(receiver.rejection == null);
    try t.expectEqual(model.WireReceiverState.failed, receiver.state);
    try t.expect(receiver.pending == null);
    try t.expect(receiver.view.? == accepted_view);
    try t.expect(receiver.view.?.latest == null and receiver.view.?.footer == null);
    try t.expectEqual(@as(u64, 4), receiver.transport_dropped_frames);
    try t.expectEqualDeep(nonce, receiver.nonce);
}

test "local footer wire round trip preserves actual detach status and rejects extra bytes" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    try run.owner.detachObserverV1(handle);
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    var footer: ?observer.Footer = null;
    while (true) switch (try host.poll()) {
        .empty => return error.ExpectedFooter,
        .frame => {},
        .closed => |value| { footer = value; break; },
    };
    const size = try wire.encodeFooter(bytes, footer.?, 7);
    const decoded = try wire.decodeFooter(bytes[0..size]);
    try t.expectEqualDeep(footer.?, decoded.footer);
    try t.expectEqual(observer.CloseReason.detached, decoded.footer.reason);
    try t.expectEqual(@as(u64, 7), decoded.transport_dropped_frames);
    bytes[size] = 0;
    try t.expectError(error.TrailingBytes, wire.decodeFooter(bytes[0 .. size + 1]));
}

test "major2 preserves every extended status field and rejects legacy envelope explicitly" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    try t.expect((try host.poll()) == .frame);
    var status = host.frame.header.status;
    status.resident_transaction_pending = true;
    status.diagnostics_complete = true;
    status.replay_unsupported = true;
    status.trace_inputs_dropped = 3;
    status.trace_schedule_dropped = 5;
    status.trace_counter_exhausted = true;
    status.stream_fault = .{ .group_index = 2, .group_incarnation = 7, .asset_generation = 9, .segment = @enumFromInt(11), .boundary_frame = 1024, .last_sample_frame = 1023, .cursor = 42, .loop_epoch = 2, .layer = 3 };
    status.stream_fault_count = 6;
    status.stream_fault_details_dropped = 4;
    status.stream_fault_group_retirement_pending = true;
    status.degraded = true;
    status.rendering_segment = @enumFromInt(12);
    status.source_incarnation = 13;
    status.source_switch = .{ .group_index = 2, .group_incarnation = 7, .asset_generation = 9, .original_segment = @enumFromInt(11), .fallback_segment = @enumFromInt(12), .frame = 1024, .cursor = 42, .loop_epoch = 2, .layer = 3, .source_incarnation = 13 };
    status.source_switch_count = 8;
    status.source_switch_retirement_pending = true;
    const footer: observer.Footer = .{ .subscription = handle, .reason = .detached, .attempted_publications = 1, .offered_records = 0, .last_status = status, .loss = .{}, .canonical_history_incomplete = true };
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    const size = try wire.encodeFooter(bytes, footer, 17);
    const decoded = try wire.decodeFooter(bytes[0..size]);
    try t.expectEqualDeep(footer, decoded.footer);
    try t.expectEqual(@as(u64, 17), decoded.transport_dropped_frames);
    try t.expectError(error.Truncated, wire.decodeFooter(bytes[0 .. size - 1]));
    const legacy = music.RuntimeDebugWireV1;
    try legacy.encodeEnvelope(bytes, .{ .kind = .empty, .payload_bytes = 0, .request_sequence = 1, .nonce = @splat(1) });
    try t.expectEqualSlices(u8, "SMEDBG01", bytes[0..8]);
    try t.expectEqual(legacy.Kind.empty, (try legacy.decodeEnvelope(bytes[0..legacy.prefix_bytes], legacy.max_response_bytes)).kind);
    try t.expectError(error.ProtocolVersionMismatch, wire.decodeEnvelope(bytes[0..wire.prefix_bytes], wire.max_response_bytes));
}
