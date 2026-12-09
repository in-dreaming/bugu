const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const a = std.testing.allocator;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .profile = 1, .seed = 0, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(3) };
}
fn record() trace.BusEvent {
    return .{ .context = 1, .transport_epoch = 2, .asset_generation = 3, .command_id = 4, .sequence = 5, .planned_frame = 256, .executed_frame = 256, .graph_generation = 6, .graph_hash = @splat(7), .operation = .install, .result = .success };
}
fn operation(op: s.BusOperation) trace.BusEvent {
    var r = record();
    r.operation = op;
    switch (op) {
        .install, .retire => {},
        .target, .duck_begin, .duck_end, .layer_route => {
            r.artifact_generation = 8;
            r.artifact_hash = @splat(9);
            r.object = 10;
            switch (op) {
                .target => r.target = .bus_gain,
                .layer_route => {
                    r.target = .none;
                    r.object = 0;
                    r.group = 11;
                },
                else => {},
            }
        },
    }
    return r;
}
test "bus trace tag5 canonical wire and record size" {
    const r = record();
    try r.validate();
    var row: [512]u8 = undefined;
    var e: trace.codec.Encoder = .{ .bytes = &row };
    try e.put(@as(trace.ScheduleEntry, .{ .bus = r }));
    try std.testing.expectEqualSlices(u8, &.{ 5, 0, 1, 0, 0, 0, 0, 0, 0, 0 }, row[0..10]);
    try std.testing.expect(trace.codec.maxSize(trace.BusEvent) <= s.max_record_bytes);
    var buf: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.BusEvent, &buf, header(), &.{r});
    var decoded = try trace.decode(trace.BusEvent, a, encoded, 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(r, decoded.records[0]);
}
test "bus trace all operations preserve exact scalar bits and signed priority" {
    inline for (std.meta.fields(s.BusOperation)) |field| {
        var r = operation(@enumFromInt(field.value));
        if (r.operation == .target or r.operation == .duck_begin or r.operation == .duck_end) r.value_bits = 0x80000000;
        if (r.operation == .duck_begin) {
            r.priority = -32768;
            r.duck_id = 0;
            r.attack_frames = 48;
            r.hold_frames = 96;
            r.release_frames = 192;
        }
        const json = try trace.exportJson(trace.BusEvent, a, header(), &.{r}, .{});
        defer a.free(json);
        var decoded = try trace.importJson(trace.BusEvent, a, json, 1);
        defer decoded.deinit();
        try std.testing.expectEqualDeep(r, decoded.records[0]);
    }
}
test "bus trace every numeric target and final channel are representable" {
    inline for (std.meta.fields(s.BusTarget)) |field| {
        const target: s.BusTarget = @enumFromInt(field.value);
        if (target != .none) {
            var r = operation(.target);
            r.target = target;
            if (target == .channel_gain) r.auxiliary = 7;
            if (target == .prepared_route) r.auxiliary = 12;
            r.value_bits = 1; // Smallest positive f32 subnormal remains exact.
            r.ramp_frames = 4096;
            try r.validate();
            var buf: [2048]u8 = undefined;
            const encoded = try trace.encode(trace.BusEvent, &buf, header(), &.{r});
            var decoded = try trace.decode(trace.BusEvent, a, encoded, 1);
            defer decoded.deinit();
            try std.testing.expectEqualDeep(r, decoded.records[0]);
        }
    }
}
test "bus trace required identities plan pairing and outcome fail closed" {
    inline for (.{ "context", "transport_epoch", "asset_generation", "command_id", "sequence", "graph_generation" }) |field| {
        var r = record();
        @field(r, field) = 0;
        try std.testing.expectError(error.InvalidEvent, r.validate());
    }
    var r = record();
    r.graph_hash = @splat(0);
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.plan_id = 1;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.plan_epoch = 1;
    r.phase_id = 2;
    try r.validate();
    r = record();
    r.phase_id = 1;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.result = .rejected;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.reason = .invalid_state;
    try r.validate();
    r.result = .success;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.result = .deferred;
    try std.testing.expectError(error.InvalidEvent, r.validate());
}
test "bus trace operation artifacts targets and indices bind unambiguously" {
    var r = operation(.target);
    r.artifact_generation = 0;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = operation(.target);
    r.artifact_hash = @splat(0);
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = record();
    r.artifact_generation = 1;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = operation(.target);
    r.operation_count = 0;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.operation_count = 2;
    r.operation_index = 2;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.operation_index = 1;
    try r.validate();
    r.target = .channel_gain;
    r.auxiliary = 8;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = operation(.layer_route);
    r.layer = 16;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.layer = 15;
    try r.validate();
    r.target = .prepared_route;
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r = operation(.target);
    r.target = .prepared_route;
    r.object = 0; // Route group zero is not selectable, unlike edge ID zero.
    try std.testing.expectError(error.InvalidEvent, r.validate());
    r.object = 10;
    try r.validate();
    r.auxiliary = 12;
    try r.validate();
    r = operation(.duck_begin);
    r.target = .bus_gain;
    try std.testing.expectError(error.InvalidEvent, r.validate());
}
test "bus trace nonfinite IEEE and unknown enum encodings reject" {
    inline for (.{ @as(u32, 0x7f800000), @as(u32, 0xff800000), @as(u32, 0x7fc00001) }) |bits| {
        var r = operation(.target);
        r.value_bits = bits;
        try std.testing.expectError(error.InvalidEvent, r.validate());
    }
    var op: trace.codec.Decoder = .{ .bytes = &.{6} };
    try std.testing.expectError(error.InvalidEnum, op.get(s.BusOperation));
    var target: trace.codec.Decoder = .{ .bytes = &.{16} };
    try std.testing.expectError(error.InvalidEnum, target.get(s.BusTarget));
}
test "bus trace JSON CSV omit diagnostics and preserve public classification" {
    const r = operation(.duck_begin);
    const diagnostic: s.Diagnostic = .{ .path = "private-path", .username = "private-user", .machine = "private-host", .serial = "private-serial", .secret = "private-secret" };
    const json = try trace.exportJson(trace.BusEvent, a, header(), &.{r}, diagnostic);
    defer a.free(json);
    const csv = try trace.exportCsv(trace.BusEvent, a, header(), &.{r}, diagnostic);
    defer a.free(csv);
    inline for (std.meta.fields(s.Diagnostic)) |field| {
        try std.testing.expect(std.mem.indexOf(u8, json, @field(diagnostic, field.name)) == null);
        try std.testing.expect(std.mem.indexOf(u8, csv, @field(diagnostic, field.name)) == null);
    }
    try std.testing.expectEqual(s.Classification.public, s.fieldClassification(trace.BusEvent, "artifact_hash"));
}
test "bus trace mixed stream rejects old homogeneous projection without changing tags" {
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.ScheduleEntry, &bytes, header(), &.{.{ .bus = record() }});
    try std.testing.expectError(error.UnexpectedRecordKind, trace.decode(trace.ScheduleRecord, a, encoded, 1));
    try std.testing.expectError(error.UnexpectedRecordKind, trace.decode(trace.VoiceBudgetRecord, a, encoded, 1));
    try std.testing.expectEqual(@as(u16, 1), @intFromEnum(s.ScheduleEntryTag.event));
    try std.testing.expectEqual(@as(u16, 2), @intFromEnum(s.ScheduleEntryTag.transaction));
    try std.testing.expectEqual(@as(u16, 4), @intFromEnum(s.ScheduleEntryTag.voice_budget));
    try std.testing.expectEqual(@as(u16, 5), @intFromEnum(s.ScheduleEntryTag.bus));
}

test "bus trace preserves admitted zero bus effect send and selected-edge IDs" {
    inline for (std.meta.fields(s.BusTarget)) |field| {
        const target: s.BusTarget = @enumFromInt(field.value);
        if (target != .none) {
            var r = operation(.target);
            r.target = target;
            r.object = if (target == .prepared_route) 9 else 0;
            r.auxiliary = 0;
            var buf: [2048]u8 = undefined;
            const encoded = try trace.encode(trace.BusEvent, &buf, header(), &.{r});
            var decoded = try trace.decode(trace.BusEvent, a, encoded, 1);
            defer decoded.deinit();
            try std.testing.expectEqualDeep(r, decoded.records[0]);
            const json = try trace.exportJson(trace.BusEvent, a, header(), &.{r}, .{});
            defer a.free(json);
            var imported = try trace.importJson(trace.BusEvent, a, json, 1);
            defer imported.deinit();
            try std.testing.expectEqualDeep(r, imported.records[0]);
        }
    }
    inline for (.{ s.BusOperation.duck_begin, s.BusOperation.duck_end }) |op| {
        var r = operation(op);
        r.object = 0;
        try r.validate();
    }
}
