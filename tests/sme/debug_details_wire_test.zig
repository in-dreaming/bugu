//! Actual runtime -> opt-in sidecar -> production provider request handler ->
//! owned receiver, over test-only memory transport. No socket/GPU/replay claim.
const std = @import("std");
const music = @import("music");
const fixture = @import("sme-runtime-v1-fixture");
const model = @import("sme-debug-model");
const connection = @import("sme-debug-connection");
const wire = music.RuntimeDebugWireV2;
const d = music.RuntimeObserverDetailsV3;
const provider_api = music.RuntimeDebugLocalProviderV1;
const Receiver = model.WireReceiver;
const t = std.testing;
const a = t.allocator;
const Case = struct {
    run: *fixture.Run,
    provider: *provider_api.Provider,
    receiver: *Receiver,
    attached: bool = true,
    fn create() !Case {
        const run = try fixture.Run.create(.{ .control_driver = .integrated });
        errdefer run.finish() catch unreachable;
        const provider = try provider_api.Provider.createWithDetails(a, try provider_api.Provider.requiredBytesWithDetails(), .{});
        errdefer provider.destroy() catch unreachable;
        const handle = try run.owner.subscribeObserverV3(provider.storage());
        errdefer run.owner.detachObserverV1(handle) catch unreachable;
        try provider.adoptSubscription(handle);
        const receiver = try Receiver.createWithDetails(a, try Receiver.requiredBytesWithDetails());
        return .{ .run = run, .provider = provider, .receiver = receiver };
    }
    fn exchange(self: *Case, kind: wire.Kind) !void {
        var request: [wire.max_request_bytes]u8 = undefined;
        const bytes = try self.receiver.request(&request, kind);
        const response = try provider_api.Provider.Testing.exchange(self.provider, bytes, @splat(33), 0);
        try self.receiver.accept(response);
    }
    fn loaded(self: *Case) !void {
        try self.exchange(.hello);
        try self.exchange(.poll);
        try self.run.load();
        for (0..music.RuntimeObserverV1.publication_capacity) |_| try self.exchange(.poll);
        _ = try self.run.start();
        for (0..music.RuntimeObserverV1.publication_capacity) |_| try self.exchange(.poll);
        try self.run.pump();
        try self.exchange(.poll);
        try t.expect(self.receiver.view.?.details != null);
        try t.expect(self.receiver.view.?.details.?.groups.count > 0);
    }
    fn deinit(self: *Case) void {
        if (self.attached) self.run.owner.detachObserverV1(self.provider.host.subscription.?) catch unreachable;
        self.run.finish() catch unreachable;
        self.provider.destroy() catch unreachable;
        self.receiver.destroy();
    }
};
test "details memory provider roundtrip preserves pair and clears snapshot at unavailable close reset" {
    var c = try Case.create();
    defer c.deinit();
    try c.loaded();
    const view = c.receiver.view.?;
    try t.expectEqualDeep(c.provider.host.details_publication, view.details_publication);
    try t.expectEqualDeep(c.provider.host.details.?.*, view.details.?.*);
    try t.expect(!view.details.?.fenced_snapshot);
    try t.expectEqual(view.latest.?.sequence, view.details_publication.?.sequence);
    try c.run.owner.detachObserverV1(c.provider.host.subscription.?);
    c.attached = false;
    try c.exchange(.poll);
    try t.expectEqual(.not_sampled, view.details_publication.?.sample_state);
    try t.expect(view.details == null);
    try c.exchange(.poll);
    try t.expectEqual(.runtime_closed, c.receiver.state);
    try t.expect(view.details == null and view.details_publication == null);
    c.receiver.reset();
    try t.expect(c.receiver.view == null);
    try t.expect(c.receiver.details_enabled);
    std.debug.print("DETAILS_WIRE max_message={d} provider_budget={d} receiver_budget={d} connection_budget={d} sockets=false\n", .{ wire.details_max_response_bytes, try provider_api.Provider.requiredBytesWithDetails(), try Receiver.requiredBytesWithDetails(), try connection.Connection.requiredBytesWithDetails() });
}
fn envelope(bytes: []u8, receiver: *Receiver, size: usize) ![]const u8 {
    try wire.encodeEnvelope(bytes, .{ .kind = .frame_details, .payload_bytes = @intCast(size), .request_sequence = receiver.request_sequence, .nonce = receiver.nonce });
    return bytes[0 .. wire.prefix_bytes + size];
}
fn groupSectionOffset(payload: []const u8) !usize {
    const frame_size = std.mem.readInt(u32, payload[0..4], .little);
    var decoder: music.trace.codec.Decoder = .{ .bytes = payload, .offset = 4 + frame_size };
    _ = try decoder.get(d.Publication);
    inline for (std.meta.fields(d.Details)) |field| {
        if (comptime std.mem.eql(u8, field.name, "groups")) return decoder.offset;
        _ = try decoder.get(field.type);
    }
    unreachable;
}
test "details malformed pair counters counts enum size and stale frames preserve prior visible pair" {
    const Mutation = enum { version, old_version, prior_version, subscription, sequence, sample_enum, unsampled_tail, context, groups_count, unavailable_count, prefix_suffix, oversized, stale };
    inline for (std.meta.tags(Mutation)) |mutation| {
        var c = try Case.create();
        defer c.deinit();
        try c.loaded();
        const view = c.receiver.view.?;
        const original_header = view.latest.?;
        const original_publication = view.details_publication.?;
        const original_context = view.details.?.context;
        const original_groups = view.details.?.groups;
        const original_pointer = view.details;
        const scratch = try a.alloc(u8, wire.details_max_response_bytes);
        defer a.free(scratch);
        const payload = scratch[wire.prefix_bytes..];
        const size = try wire.encodeFrameDetails(payload, &c.provider.host.frame, c.provider.host.details_publication.?, c.provider.host.details.?, 0);
        const frame_size = std.mem.readInt(u32, payload[0..4], .little);
        const pub_start = 4 + frame_size;
        const snapshot_start = pub_start + music.trace.codec.maxSize(d.Publication);
        var request: [wire.max_request_bytes]u8 = undefined;
        _ = try c.receiver.request(&request, .poll);
        const message = try envelope(scratch, c.receiver, size);
        const expected = switch (mutation) {
            .version, .old_version, .prior_version => blk: {
                std.mem.writeInt(u16, payload[pub_start..][0..2], if (mutation == .old_version) 1 else if (mutation == .prior_version) 2 else d.version + 1, .little);
                break :blk error.SnapshotVersionMismatch;
            },
            .subscription => blk: {
                std.mem.writeInt(u64, payload[pub_start + 2 ..][0..8], original_context + 1, .little);
                break :blk error.StaleObserver;
            },
            .sequence => blk: {
                std.mem.writeInt(u64, payload[pub_start + 2 + music.trace.codec.maxSize(music.RuntimeObserverV1.Handle) ..][0..8], original_header.sequence + 1, .little);
                break :blk error.InvalidOrder;
            },
            .sample_enum => blk: {
                payload[snapshot_start - 1] = 255;
                break :blk error.InvalidEnum;
            },
            .unsampled_tail => blk: {
                payload[snapshot_start - 1] = @intFromEnum(d.SampleState.not_sampled);
                break :blk error.TrailingBytes;
            },
            .context => blk: {
                std.mem.writeInt(u64, payload[snapshot_start + 3 ..][0..8], 0, .little);
                break :blk error.InvalidDetails;
            },
            .groups_count => blk: {
                const at = try groupSectionOffset(payload[0..size]);
                std.mem.writeInt(u16, payload[at + 1 ..][0..2], d.group_capacity + 1, .little);
                break :blk error.InvalidLength;
            },
            .unavailable_count => blk: {
                const at = try groupSectionOffset(payload[0..size]);
                payload[at] = @intFromEnum(d.Availability.partial);
                std.mem.writeInt(u16, payload[at + 3 ..][0..2], d.group_capacity, .little);
                break :blk error.InvalidLength;
            },
            .prefix_suffix => blk: {
                const at = try groupSectionOffset(payload[0..size]);
                std.mem.writeInt(u16, payload[at + 1 ..][0..2], 0, .little);
                break :blk error.InvalidLength;
            },
            .oversized => blk: {
                std.mem.writeInt(u32, scratch[12..16], std.math.maxInt(u32), .little);
                break :blk error.MessageTooLarge;
            },
            .stale => error.InvalidOrder,
        };
        try t.expectError(expected, c.receiver.accept(message));
        try t.expectEqual(.failed, c.receiver.state);
        try t.expectEqualDeep(original_header, view.latest.?);
        try t.expectEqualDeep(original_publication, view.details_publication.?);
        try t.expectEqual(original_pointer, view.details);
        try t.expectEqual(original_context, view.details.?.context);
        try t.expectEqualDeep(original_groups, view.details.?.groups);
    }
}
test "details capability and bounded heap admission remain explicit" {
    try t.expect(wire.details_max_response_bytes <= 512 * 1024);
    try t.expectError(error.ObserverBudgetExceeded, provider_api.Provider.createWithDetails(a, (try provider_api.Provider.requiredBytesWithDetails()) - 1, .{}));
    try t.expectError(error.ObserverBudgetExceeded, Receiver.createWithDetails(a, (try Receiver.requiredBytesWithDetails()) - 1));
    try t.expectError(error.ObserverBudgetExceeded, connection.Connection.createWithDetails(a, (try connection.Connection.requiredBytesWithDetails()) - 1, .{}));
    try t.expectEqual(wire.Reject.capability, wire.validateHelloWithDetails(.{ .required_sections = 15, .max_response_bytes = wire.details_max_response_bytes }, false).?);
    try t.expectEqual(wire.Reject.message_size, wire.validateHelloWithDetails(.{ .required_sections = wire.all_supported_sections, .max_response_bytes = wire.max_response_bytes }, true).?);
    try t.expectEqual(wire.Reject.capability, wire.validateHelloWithDetails(.{ .required_sections = 8, .max_response_bytes = wire.details_max_response_bytes }, true).?);
    try t.expectEqual(wire.Reject.capability, wire.validateHelloWithDetails(.{ .required_sections = 15, .max_response_bytes = wire.details_max_response_bytes }, true).?);
    try t.expectEqual(wire.Reject.capability, wire.validateHelloWithDetails(.{ .required_sections = 31, .max_response_bytes = wire.details_max_response_bytes }, true).?);
    const ordinary = try Receiver.create(a, try Receiver.requiredBytes());
    defer ordinary.destroy();
    try t.expect(ordinary.scratch_details == null and !ordinary.details_enabled);
    var request: [wire.max_request_bytes]u8 = undefined;
    const bytes = try ordinary.request(&request, .hello);
    const hello = try wire.decodeHello(bytes[wire.prefix_bytes..]);
    try t.expectEqual(@as(u64, 7), hello.required_sections);
    try t.expectEqual(wire.max_response_bytes, hello.max_response_bytes);
}

test "real provider negotiates base clients and rejects unavailable or undersized detail capability" {
    inline for (.{ false, true }) |provider_details| {
        const run = try fixture.Run.create(.{});
        defer run.finish() catch unreachable;
        const provider = if (provider_details) try provider_api.Provider.createWithDetails(a, try provider_api.Provider.requiredBytesWithDetails(), .{}) else try provider_api.Provider.create(a, try provider_api.Provider.requiredBytes(), .{});
        defer provider.destroy() catch unreachable;
        const handle = if (provider_details) try run.owner.subscribeObserverV3(provider.storage()) else try run.owner.subscribeObserverV1(provider.storage());
        try provider.adoptSubscription(handle);
        defer run.owner.detachObserverV1(handle) catch unreachable;
        const receiver = if (provider_details) try Receiver.create(a, try Receiver.requiredBytes()) else try Receiver.createWithDetails(a, try Receiver.requiredBytesWithDetails());
        defer receiver.destroy();
        var request: [wire.max_request_bytes]u8 = undefined;
        const bytes = try receiver.request(&request, .hello);
        const response = try provider_api.Provider.Testing.exchange(provider, bytes, @splat(44), 0);
        try receiver.accept(response);
        if (provider_details) {
            try t.expectEqual(.connected, receiver.state);
            try t.expect(!provider.negotiated_details);
            const poll = try receiver.request(&request, .poll);
            const frame = try provider_api.Provider.Testing.exchange(provider, poll, @splat(44), 0);
            try t.expectEqual(.frame, (try wire.decodeEnvelope(frame[0..wire.prefix_bytes], wire.max_response_bytes)).kind);
            try receiver.accept(frame);
            try t.expect(receiver.view.?.details == null);
            try t.expect(receiver.scratch_details == null);
        } else {
            try t.expectEqual(.failed, receiver.state);
            try t.expectEqual(wire.Reject.capability, receiver.rejection.?);
            try t.expect(provider.details_tx == null);
        }
    }
    var c = try Case.create();
    defer c.deinit();
    var request: [wire.max_request_bytes]u8 = undefined;
    _ = try c.receiver.request(&request, .hello);
    const small = try wire.encodeRequest(&request, .hello, 1, wire.zero_nonce, .{ .required_sections = wire.all_supported_sections, .max_response_bytes = wire.max_response_bytes });
    try c.receiver.accept(try provider_api.Provider.Testing.exchange(c.provider, small, @splat(55), 0));
    try t.expectEqual(wire.Reject.message_size, c.receiver.rejection.?);
}

test "details request sequence exhaustion leaves accepted pair intact and disconnect clears visibility" {
    var c = try Case.create();
    defer c.deinit();
    try c.loaded();
    const publication = c.receiver.view.?.details_publication;
    c.receiver.request_sequence = std.math.maxInt(u64);
    var request: [wire.max_request_bytes]u8 = undefined;
    try t.expectError(error.SequenceExhausted, c.receiver.request(&request, .poll));
    try t.expectEqualDeep(publication, c.receiver.view.?.details_publication);
    c.receiver.disconnected();
    try t.expect(c.receiver.view.?.details == null);
    try t.expect(c.receiver.view.?.details_publication == null);
}

test "actual streaming and detector samples survive opt-in provider wire without new source reads" {
    const f = @import("sme-runtime-provider-drain-fixture");
    var built = try f.build(.{ .streaming = true });
    defer built.deinit();
    const runtime = try f.Host.create();
    var source = try f.Provider.init(runtime, built.bytes);
    defer {
        runtime.dispose();
        source.deinit();
    }
    const provider = try provider_api.Provider.createWithDetails(a, try provider_api.Provider.requiredBytesWithDetails(), .{});
    defer provider.destroy() catch unreachable;
    const handle = try runtime.owner.subscribeObserverV3(provider.storage());
    try provider.adoptSubscription(handle);
    defer runtime.owner.detachObserverV1(handle) catch unreachable;
    const receiver = try Receiver.createWithDetails(a, try Receiver.requiredBytesWithDetails());
    defer receiver.destroy();
    const load = try runtime.owner.loadBankWithSources(built.bytes, source.api());
    try runtime.completeLoad(load);
    const start = try runtime.owner.start(runtime.bank_ref.?, f.base.state_calm);
    var terminal: ?f.Terminal = null;
    for (0..80) |_| {
        for (0..4) |_| _ = try runtime.owner.workerOneV1();
        try runtime.pump();
        terminal = try runtime.terminal(start);
        if (terminal != null) break;
        try runtime.advance(64);
    }
    try t.expect(terminal != null and terminal.? == .executed);
    var request: [wire.max_request_bytes]u8 = undefined;
    var bytes = try receiver.request(&request, .hello);
    try receiver.accept(try provider_api.Provider.Testing.exchange(provider, bytes, @splat(66), 0));
    for (0..music.RuntimeObserverV1.publication_capacity) |_| {
        bytes = try receiver.request(&request, .poll);
        try receiver.accept(try provider_api.Provider.Testing.exchange(provider, bytes, @splat(66), 0));
    }
    try runtime.advance(64);
    try runtime.pump();
    const source_reads = source.reads;
    bytes = try receiver.request(&request, .poll);
    try receiver.accept(try provider_api.Provider.Testing.exchange(provider, bytes, @splat(66), 0));
    const snapshot = receiver.view.?.details.?;
    try t.expect(snapshot.streams.count > 0 and snapshot.buses.count > 0);
    try t.expect(snapshot.current_targets.count > 0);
    var detectors: usize = 0;
    for (snapshot.bus_values[0..snapshot.buses.count]) |row| if (row.?.detector != null) {
        detectors += 1;
    };
    try t.expect(detectors > 0);
    try t.expectEqualDeep(provider.host.details.?.*, snapshot.*);
    try t.expectEqual(source_reads, source.reads);
    const altered = try a.create(d.Details);
    defer a.destroy(altered);
    const decoded = try a.create(d.Details);
    defer a.destroy(decoded);
    const frame = try a.create(music.RuntimeObserverV1.Frame);
    defer a.destroy(frame);
    const wire_bytes = try a.alloc(u8, wire.details_max_response_bytes);
    defer a.free(wire_bytes);
    const Bad = enum { context, duplicate_bus, stream_order, stream_frame, stream_tick, runtime_enum, generation_enum, stream_unavailable, bus_unavailable, generation_unavailable, target_token, target_generation, target_frame, target_destination, target_optional, target_duplicate, target_nonfinite, target_prefix, target_count, target_source, target_graph_context, layer_identity };
    inline for (std.meta.tags(Bad)) |bad| {
        altered.* = snapshot.*;
        const expected = switch (bad) {
            .target_source => blk: {
                altered.target_values[0].?.source_bus = std.math.maxInt(u32);
                break :blk error.InvalidDetails;
            },
            .target_graph_context => blk: {
                altered.target_values[0].?.graph_context = 0;
                break :blk error.InvalidDetails;
            },
            .layer_identity => blk: {
                // Hostile wire only: fabricated row must NOT acquire legitimacy
                // from an otherwise valid graph/current-target snapshot.
                const target = altered.target_values[0].?;
                altered.layer_routes = .{ .availability = .available, .count = 1 };
                altered.layer_route_values[0] = .{ .graph_context = target.graph_context, .graph_index = target.graph_index, .graph_incarnation = target.graph_incarnation, .runtime_generation = target.runtime_generation, .group_index = 65535, .group_incarnation = 1, .group_observed_frame = 0, .source_incarnation = 1, .layer = 0, .bus_id = target.source_bus, .route_index = 0, .route_incarnation = 1 };
                break :blk error.InvalidDetails;
            },
            .target_token => blk: {
                altered.target_values[0].?.request_token = 2;
                break :blk error.InvalidDetails;
            },
            .target_generation => blk: {
                altered.target_values[0].?.runtime_generation +%= 1;
                break :blk error.InvalidDetails;
            },
            .target_frame => blk: {
                try t.expect(altered.current_targets.count > 1);
                altered.target_values[1].?.frame +%= 1;
                break :blk error.InvalidDetails;
            },
            .target_destination => blk: {
                for (altered.target_values[0..altered.current_targets.count]) |*entry| if (entry.*.?.kind == .send_gain) {
                    entry.*.?.destination_bus = entry.*.?.source_bus;
                    break;
                };
                break :blk error.InvalidDetails;
            },
            .target_optional => blk: {
                altered.target_values[0].?.route_gain_bits = 0;
                altered.target_values[0].?.wet_bits = 0;
                break :blk error.InvalidDetails;
            },
            .target_duplicate => blk: {
                altered.target_values[1] = altered.target_values[0];
                break :blk error.InvalidDetails;
            },
            .target_nonfinite => blk: {
                altered.target_values[0].?.raw_current_bits = 0x7fc00000;
                break :blk error.InvalidDetails;
            },
            .target_prefix => blk: {
                altered.target_values[0] = null;
                break :blk error.InvalidLength;
            },
            .target_count => blk: {
                altered.current_targets.count = 193;
                break :blk error.InvalidLength;
            },
            .context => blk: {
                altered.stream_values[0].?.observation.facts.context +%= 1;
                break :blk error.InvalidDetails;
            },
            .duplicate_bus => blk: {
                try t.expect(altered.buses.count >= 2);
                altered.bus_values[1] = altered.bus_values[0];
                break :blk error.InvalidDetails;
            },
            .stream_order, .stream_frame, .stream_tick => blk: {
                // Duplicate one real observation to isolate its acceptance order.
                altered.streams.count = 2;
                altered.stream_values[1] = altered.stream_values[0];
                for (altered.stream_values[2..]) |*row| row.* = null;
                altered.streams.unavailable_count = 0;
                if (bad == .stream_frame) altered.stream_values[1].?.position.accepted_control_frame +%= 1;
                if (bad == .stream_tick) altered.stream_values[1].?.position.control_tick +%= 1;
                break :blk error.InvalidOrder;
            },
            .runtime_enum => blk: {
                altered.runtime_state = 255;
                break :blk error.InvalidEnum;
            },
            .generation_enum => blk: {
                altered.generation_values[0].?.coverage = 255;
                break :blk error.InvalidDetails;
            },
            .stream_unavailable, .bus_unavailable, .generation_unavailable => blk: {
                const section = switch (bad) {
                    .stream_unavailable => &altered.streams,
                    .bus_unavailable => &altered.buses,
                    else => &altered.generations,
                };
                section.availability = .partial;
                section.unavailable_count = 65535;
                break :blk error.InvalidLength;
            },
        };
        const size = try uncheckedDetails(wire_bytes, &provider.host.frame, provider.host.details_publication.?, altered);
        var publication: d.Publication = undefined;
        try t.expectError(expected, wire.decodeFrameDetails(wire_bytes[0..size], frame, &publication, decoded));
        try t.expectEqualDeep(provider.host.details.?.*, snapshot.*);
    }
    // Closed TargetKind is tested at its actual canonical byte, never by
    // constructing an invalid Zig enum value in producer memory.
    const enum_size = try uncheckedDetails(wire_bytes, &provider.host.frame, provider.host.details_publication.?, snapshot);
    const kind_at = try firstTargetKindOffset(wire_bytes[0..enum_size]);
    wire_bytes[kind_at] = 255;
    var rejected_publication: d.Publication = undefined;
    try t.expectError(error.InvalidEnum, wire.decodeFrameDetails(wire_bytes[0..enum_size], frame, &rejected_publication, decoded));
}

// Negative-wire helper deliberately bypasses the production encoder validator.
// It retains canonical field encoding so each failure exercises the decoder.
fn uncheckedDetails(output: []u8, frame: *const music.RuntimeObserverV1.Frame, publication: d.Publication, snapshot: *const d.Details) !usize {
    const frame_size = try wire.encodeFrame(output[4..], frame, 0);
    std.mem.writeInt(u32, output[0..4], @intCast(frame_size), .little);
    var encoder: music.trace.codec.Encoder = .{ .bytes = output, .offset = 4 + frame_size };
    try encoder.put(publication);
    inline for (std.meta.fields(d.Details)) |field| {
        if (@typeInfo(field.type) == .array) {
            for (&@field(snapshot, field.name)) |row| try encoder.put(row);
        } else try encoder.put(@field(snapshot, field.name));
    }
    return encoder.offset;
}

test "selector V3 actual history roundtrip rejects old profile and malformed owned histories" {
    const helper = @import("debug_selector_fixture.zig");
    var c = try Case.create();
    defer c.deinit();
    try c.exchange(.hello);
    try helper.loadHistory(c.run);
    _ = try c.run.start();
    try helper.transition(c.run, fixture.source.state_active);
    for (0..music.RuntimeObserverV1.publication_capacity) |_| try c.exchange(.poll);
    try c.run.pump();
    try c.exchange(.poll);
    const snapshot = c.receiver.view.?.details.?;
    try t.expectEqual(d.version, snapshot.version);
    try t.expectEqual(@as(u16, 2), snapshot.selectors.count);
    try t.expect(snapshot.selector_values[1].?.history_len > 0);
    try t.expectEqualDeep(c.provider.host.details.?.*, snapshot.*);
    try t.expectEqual(@as(u16, 1), music.RuntimeObserverDetailsV1.version);
    try t.expectEqual(@as(u16, 2), music.RuntimeObserverDetailsV2.version);
    try t.expectEqual(@as(u64, 63), wire.all_supported_sections);
    const altered = try a.create(d.Details);
    defer a.destroy(altered);
    const decoded = try a.create(d.Details);
    defer a.destroy(decoded);
    const frame = try a.create(music.RuntimeObserverV1.Frame);
    defer a.destroy(frame);
    const wire_bytes = try a.alloc(u8, wire.details_max_response_bytes);
    defer a.free(wire_bytes);
    const Bad = enum { kind, capacity, candidate_count, selector_count, shuffle_duplicate, history_len, prefix, tail, zero_id, duplicate_id, generation, tick, epoch, revision, sequence_cursor, unavailable };
    inline for (std.meta.tags(Bad)) |bad| {
        altered.* = snapshot.*;
        const row = &altered.selector_values[1].?;
        const expected = switch (bad) {
            .kind => blk: {
                row.kind = 255;
                break :blk error.InvalidEnum;
            },
            .candidate_count => blk: {
                row.candidate_count = 257;
                break :blk error.InvalidDetails;
            },
            .selector_count => blk: {
                altered.selectors.count = 129;
                break :blk error.InvalidLength;
            },
            .shuffle_duplicate => blk: {
                row.kind = @intFromEnum(@import("sme-bank").schema.SelectorKind.shuffle);
                row.capacity = 2;
                row.history_len = 2;
                row.epoch = 2;
                row.revision = 2;
                row.history[1] = row.history[0];
                break :blk error.InvalidDetails;
            },
            .capacity => blk: {
                row.capacity = 65;
                break :blk error.InvalidDetails;
            },
            .history_len => blk: {
                row.history_len = 65;
                break :blk error.InvalidDetails;
            },
            .prefix => blk: {
                row.history[0] = null;
                break :blk error.InvalidLength;
            },
            .tail => blk: {
                row.history[63] = row.history[0];
                break :blk error.InvalidLength;
            },
            .zero_id => blk: {
                row.history[0] = 0;
                break :blk error.InvalidDetails;
            },
            .duplicate_id => blk: {
                row.stable_id = altered.selector_values[0].?.stable_id;
                break :blk error.InvalidDetails;
            },
            .generation => blk: {
                row.generation +%= 1;
                break :blk error.InvalidDetails;
            },
            .tick => blk: {
                row.control_tick +%= 1;
                break :blk error.InvalidDetails;
            },
            .epoch => blk: {
                row.transport_epoch +%= 1;
                break :blk error.InvalidDetails;
            },
            .revision => blk: {
                row.revision = row.epoch + 1;
                break :blk error.InvalidDetails;
            },
            .sequence_cursor => blk: {
                row.sequence_cursor = 1;
                break :blk error.InvalidDetails;
            },
            .unavailable => blk: {
                altered.selectors.availability = .partial;
                altered.selectors.unavailable_count = 128;
                break :blk error.InvalidLength;
            },
        };
        const size = try uncheckedDetails(wire_bytes, &c.provider.host.frame, c.provider.host.details_publication.?, altered);
        var publication: d.Publication = undefined;
        try t.expectError(expected, wire.decodeFrameDetails(wire_bytes[0..size], frame, &publication, decoded));
        try t.expectEqualDeep(c.provider.host.details.?.*, snapshot.*);
    }
    // An old Publication is rejected BEFORE trying to read a new Details body.
    const size = try uncheckedDetails(wire_bytes, &c.provider.host.frame, c.provider.host.details_publication.?, snapshot);
    const pub_at = 4 + std.mem.readInt(u32, wire_bytes[0..4], .little);
    std.mem.writeInt(u16, wire_bytes[pub_at..][0..2], 1, .little);
    var publication: d.Publication = undefined;
    try t.expectError(error.SnapshotVersionMismatch, wire.decodeFrameDetails(wire_bytes[0..@min(size, pub_at + music.trace.codec.maxSize(d.Publication))], frame, &publication, decoded));
}

test "actual provider rejects legacy details profiles15and31 before creating any visible receiver view" {
    inline for (.{ @as(u64, 15), @as(u64, 31) }) |profile| {
        var c = try Case.create();
        defer c.deinit();
        var request: [wire.max_request_bytes]u8 = undefined;
        _ = try c.receiver.request(&request, .hello);
        const legacy = try wire.encodeRequest(&request, .hello, 1, wire.zero_nonce, .{ .required_sections = profile, .max_response_bytes = wire.details_max_response_bytes });
        const response = try provider_api.Provider.Testing.exchange(c.provider, legacy, @splat(33), 0);
        try c.receiver.accept(response);
        try t.expectEqual(wire.Reject.capability, c.receiver.rejection.?);
        try t.expect(c.receiver.view == null);
        try t.expectEqual(.failed, c.receiver.state);
        try t.expect(!c.provider.hello_received);
    }
}

fn firstTargetKindOffset(payload: []const u8) !usize {
    const frame_size = std.mem.readInt(u32, payload[0..4], .little);
    var decoder: music.trace.codec.Decoder = .{ .bytes = payload, .offset = 4 + frame_size };
    _ = try decoder.get(d.Publication);
    inline for (std.meta.fields(d.Details)) |field| {
        if (comptime std.mem.eql(u8, field.name, "target_values")) {
            if (!(try decoder.get(bool))) return error.MissingTarget;
            inline for (std.meta.fields(d.CurrentTarget)) |target_field| {
                if (comptime std.mem.eql(u8, target_field.name, "kind")) return decoder.offset;
                _ = try decoder.get(target_field.type);
            }
        }
        _ = try decoder.get(field.type);
    }
    unreachable;
}
