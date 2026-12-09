//! Non-I/O protocol negatives. Starts with real observer-owned runtime status,
//! then mutates owned diagnostic copies; no fabricated runtime or replay claim.
const std = @import("std");
const music = @import("music");
const fixture = @import("sme-runtime-v1-fixture");
const model = @import("sme-debug-model");
const wire = music.RuntimeDebugWireV2;
const observer = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const t = std.testing;
const a = t.allocator;
fn packet(bytes: []u8, kind: wire.Kind, sequence: u64, nonce: wire.Nonce, size: usize) ![]const u8 {
    try wire.encodeEnvelope(bytes, .{ .kind = kind, .request_sequence = sequence, .nonce = nonce, .payload_bytes = @intCast(size) });
    return bytes[0 .. wire.prefix_bytes + size];
}
fn maximalStatus(status: *music.MusicRuntimeStatusV1) void {
    status.committed_state = @enumFromInt(std.math.maxInt(u64));
    status.committed_segment = @enumFromInt(std.math.maxInt(u64));
    status.resident_transaction_pending = true;
    status.diagnostics_complete = true;
    status.replay_unsupported = true;
    status.trace_inputs_dropped = 3;
    status.trace_schedule_dropped = 5;
    status.trace_counter_exhausted = true;
    status.stream_fault = .{ .group_index = 2, .group_incarnation = 7, .asset_generation = 9, .segment = @enumFromInt(std.math.maxInt(u64)), .boundary_frame = 1024, .last_sample_frame = 1023, .cursor = 42, .loop_epoch = 2, .layer = 3 };
    status.stream_fault_count = 6;
    status.stream_fault_details_dropped = 4;
    status.stream_fault_group_retirement_pending = true;
    status.degraded = true;
    status.rendering_segment = @enumFromInt(std.math.maxInt(u64));
    status.source_incarnation = 13;
    status.source_switch = .{ .group_index = 2, .group_incarnation = 7, .asset_generation = 9, .original_segment = @enumFromInt(std.math.maxInt(u64)), .fallback_segment = @enumFromInt(std.math.maxInt(u64) - 1), .frame = 1024, .cursor = 42, .loop_epoch = 2, .layer = 3, .source_incarnation = 13 };
    status.source_switch_count = 8;
    status.source_switch_retirement_pending = true;
}
const Offsets = struct { kind: usize, state: usize, extended_bool: usize, fault_presence: usize };
// Walk explicit frozen wire widths, not native offsets or guessed byte search.
fn statusOffsets(payload: []const u8) !Offsets {
    var d: music.trace.codec.Decoder = .{ .bytes = payload };
    _ = try d.get(u64); // transport loss
    _ = try d.get(u16);
    _ = try d.get(observer.Handle);
    _ = try d.get(u64);
    _ = try d.get(observer.Operation);
    _ = try d.get(?u64);
    _ = try d.get(u16); // StatusV1 version
    _ = try d.get(u64);
    const kind = d.offset;
    _ = try d.get(u8);
    const state = d.offset;
    _ = try d.get(u8);
    _ = try d.get(?music.MusicBankRefV1);
    _ = try d.get([32]u8);
    for (0..4) |_| _ = try d.get(u64); // committed IDs, frame, epoch
    _ = try d.get(bool);
    _ = try d.get(u64); // sample leases
    _ = try d.get(u64); // observation sequence
    _ = try d.get(bool);
    _ = try d.get(u64); // dropped observations
    const extended_bool = d.offset;
    for (0..3) |_| _ = try d.get(bool);
    _ = try d.get(u64);
    _ = try d.get(u64);
    _ = try d.get(bool);
    return .{ .kind = kind, .state = state, .extended_bool = extended_bool, .fault_presence = d.offset };
}
test "major2 maximal owned status fits fixed header and malformed fields never replace accepted state" {
    const run = try fixture.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    try t.expect((try host.poll()) == .frame);
    try run.load();
    for (0..observer.publication_capacity) |_| try t.expect((try host.poll()) == .frame);
    try t.expect((try host.poll()) == .empty);
    try t.expect(host.frame.header.status.bank != null);
    try t.expectEqual(@as(u32, 0), host.frame.header.record_count);
    // Synthetic wire fixture mutation only: the real owner remains unchanged.
    maximalStatus(&host.frame.header.status);
    host.frame.header.loss = .{ .dropped_publications = 3, .dropped_records = 5 };
    host.frame.header.canonical_history_incomplete = true;
    // Also exercise the longest optional header, without pretending this mutated
    // diagnostic copy is a newly emitted runtime publication.
    host.frame.header.operation = .control_tick;
    host.frame.header.control_tick = 17;
    const bytes = try a.alloc(u8, wire.max_response_bytes);
    defer a.free(bytes);
    const decoded = try a.create(observer.Frame);
    defer a.destroy(decoded);
    const payload = bytes[wire.prefix_bytes..];
    const size = try wire.encodeFrame(payload, &host.frame, 7);
    try t.expect(size <= 512);
    _ = try wire.decodeFrame(payload[0..size], decoded);
    try t.expectEqualDeep(host.frame.header, decoded.header);
    try t.expectEqualDeep(host.frame.header.status, decoded.header.status);
    try t.expectEqual(@as(u32, 0), decoded.header.record_count);
    const offsets = try statusOffsets(payload[0..size]);
    const pristine = try a.dupe(u8, payload[0..size]);
    defer a.free(pristine);
    const Mutation = enum { extended_bool, fault_presence, status_kind, status_state, envelope_kind, payload_bound };
    inline for (std.meta.tags(Mutation)) |mutation| {
        const receiver = try model.WireReceiver.create(a, try model.WireReceiver.requiredBytes());
        defer receiver.destroy();
        const nonce: wire.Nonce = @splat(17);
        var request: [wire.max_request_bytes]u8 = undefined;
        _ = try receiver.request(&request, .hello);
        const welcome_size = try wire.encodeWelcome(payload, .{ .protocol_minor = wire.minor, .observer_version = observer.version, .trace_version = music.trace.schema.version, .max_response_bytes = wire.max_response_bytes, .supported_sections = wire.supported_sections, .subscription = handle, .transport_dropped_frames = 7 });
        try receiver.accept(try packet(bytes, .welcome, 1, nonce, welcome_size));
        _ = try receiver.request(&request, .poll);
        @memcpy(payload[0..size], pristine);
        try receiver.accept(try packet(bytes, .frame, 2, nonce, size));
        const view = receiver.view.?;
        const latest = view.latest;
        const footer = view.footer;
        const skipped = view.skipped_publications;
        const saw_loss = view.saw_debug_loss;
        const incomplete = view.canonical_history_incomplete;
        const record_sequence = view.last_record_sequence;
        const transport_loss = receiver.transport_dropped_frames;
        _ = try receiver.request(&request, .poll);
        @memcpy(payload[0..size], pristine);
        const response = try packet(bytes, .frame, 3, nonce, size);
        const expected = switch (mutation) {
            .extended_bool => blk: {
                payload[offsets.extended_bool] = 2;
                break :blk error.InvalidBoolean;
            },
            .fault_presence => blk: {
                payload[offsets.fault_presence] = 2;
                break :blk error.InvalidBoolean;
            },
            .status_kind => blk: {
                payload[offsets.kind] = 255;
                break :blk error.InvalidEnum;
            },
            .status_state => blk: {
                payload[offsets.state] = 255;
                break :blk error.InvalidEnum;
            },
            .envelope_kind => blk: {
                std.mem.writeInt(u16, bytes[10..12], 65535, .little);
                break :blk error.InvalidEnum;
            },
            .payload_bound => blk: {
                std.mem.writeInt(u32, bytes[12..16], std.math.maxInt(u32), .little);
                break :blk error.MessageTooLarge;
            },
        };
        try t.expectError(expected, receiver.accept(response));
        try t.expectEqual(.failed, receiver.state);
        try t.expect(receiver.pending == null);
        try t.expectEqual(view, receiver.view.?);
        try t.expectEqualDeep(latest, view.latest);
        try t.expectEqualDeep(footer, view.footer);
        try t.expectEqual(skipped, view.skipped_publications);
        try t.expectEqual(saw_loss, view.saw_debug_loss);
        try t.expectEqual(incomplete, view.canonical_history_incomplete);
        try t.expectEqual(record_sequence, view.last_record_sequence);
        try t.expectEqual(transport_loss, receiver.transport_dropped_frames);
        for (&view.records) |row| try t.expect(row == null);
    }
    std.debug.print("V2_NEGATIVE maximal_status_header_bytes={d} fixed_header_cap=512 malformed_cases=6 accepted_view_preserved=true sockets=false\n", .{size});
}
