//! Private fresh-stream-candidate primitive. Not publication/Service authority.
//! This root uses only the new synthetic source fixture, never a legacy Rig.
const std = @import("std");
const audio = @import("bugu_audio");
const fixture = @import("sme-owned-stream-stage-fixture");
const t = std.testing;
const Budget = @import("sme-owned-stream-stage-budget").Budget;
// The standard test runner executes this root's cases serially. All fixture,
// Service and Generation allocations share the same actual requested-byte cap.
// This is not RSS, codec malloc or native thread-stack accounting.
var budget = Budget.init(t.allocator, 0);
const a = budget.allocator();
fn beginBudget() !void {
    try t.expectEqual(@as(usize, 0), budget.used.load(.acquire));
    budget.peak.store(0, .release);
}
fn endBudget() void {
    const retained = budget.used.load(.acquire);
    std.debug.print("stream-frontier requested bytes peak={d}, retained={d}; RSS/codec excluded\n", .{budget.peak.load(.acquire), retained});
    if (retained != 0) @panic("frontier requested-byte custody not returned");
}
const streaming = audio.runtime.streaming;
const Generation = std.meta.Child(std.meta.Child(@FieldType(audio.music.MusicRuntime, "generation")));
const Registry = std.meta.Child(std.meta.Child(@FieldType(Generation, "registry")));
const Custody = std.meta.Child(std.meta.Child(@FieldType(Generation, "service_custody")));
const Provider = audio.music.BankSourceProviderV2;
const Fault = @typeInfo(@TypeOf(Provider.create)).@"fn".params[2].type.?;
const frontier: Generation.ResidentFrontier = .{ .render_frame = 4096, .transport_epoch = 7, .device_epoch = 3 };

// final-address custody and no implicit second owner/Control/renderer. The
// current test thread serially performs these private Control/Worker primitive
// operations; facade thread registration/wholeclaim are separate owner tests.
const Rig = struct {
    service: *streaming.Service,
    custody: Custody,
    provider: *Provider,
    value: *Generation,
    fn create(bytes: []const u8, id: u64, fault: Fault) !*Rig {
        return createWithSourceContext(bytes, id, fault, 1);
    }
    fn createWithSourceContext(bytes: []const u8, id: u64, fault: Fault, context: u64) !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const service = try streaming.Service.create(a, streaming.release_profile);
        errdefer service.destroy() catch @panic("fresh Service cleanup failed");
        const provider = try Provider.create(a, bytes, fault);
        errdefer provider.destroy() catch @panic("provider cleanup failed");
        const value = try Generation.prepareContentCrossfade(a, bytes, true, .disabled, .{}, .full_span, true, .{});
        self.* = .{ .service = service, .custody = .{ .service = service }, .provider = provider, .value = value };
        errdefer {
            retire(value) catch @panic("prepared source cleanup failed");
            value.destroy();
        }
        try value.assignRuntimeIdentity(id);
        try value.bindSharedService(&self.custody);
        try value.authorizeSourceIdentity(context);
        value.prepareSources(.{ .v2 = provider.provider() });
        try value.activate(.{ .context = 1, .seed = 17, .quantum_frames = 64 });
        return self;
    }
    fn retire(value: *Generation) !void {
        try value.requestRetirement();
        // One successful close per actual SourceRecord, then the real unbind.
        // No arbitrary retry loop or failure swallowing is used by this Rig.
        var remaining = value.sources.len + 2;
        while (!value.retirementAcknowledged() and remaining != 0) : (remaining -= 1) {
            try t.expect(try value.workerRetireOne());
        }
        try t.expect(value.retirementAcknowledged());
    }
    fn destroy(self: *Rig) !void {
        try retire(self.value);
        self.value.destroy();
        try t.expectEqual(@as(u32, 0), self.custody.generation_leases);
        try t.expectEqual(self.provider.counts.opened, self.provider.counts.closed);
        try t.expectEqual(@as(usize, 0), self.provider.counts.live);
        try t.expect(self.provider.binding == null);
        try self.provider.destroy();
        try self.service.destroy();
        a.destroy(self);
    }
};

fn built() ![]u8 {
    return fixture.buildStream(a);
}

test "genuine V2 prepared stream frontier preserves sources and applies clocks once before real registration" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 33, .{});
    defer rig.destroy() catch @panic("source retirement failed");
    const value = rig.value;
    try t.expect(value.preparation_failure == null);
    try t.expectEqual(@as(usize, 4), value.sources.len);
    try t.expectEqual(@as(usize, 4), rig.provider.counts.opened);
    try t.expect(rig.provider.counts.read_attempts > 0); // Actual encoded source authentication.
    const source_identity = value.source_identity.?;
    const binding_token = value.source_binding.?.token;
    const read_attempts = rig.provider.counts.read_attempts;
    const token = try value.prepareStreamFrontier(frontier);
    try value.validateStreamFrontier(token);
    try t.expectError(error.UnsupportedCapability, value.prepareResidentFrontier(frontier));
    const registry = try a.create(Registry);
    defer a.destroy(registry);
    registry.* = .{};
    const handle = try registry.adoptInitial(value, .{ .build_id = value.director.?.bank_build_id, .content_hash = value.loaded.content_hash }, @enumFromInt(33));
    value.applyStreamFrontier(token);
    value.registered(registry, handle);
    defer value.withdraw();
    try t.expectEqualDeep(source_identity, value.source_identity.?);
    try t.expectEqualDeep(binding_token, value.source_binding.?.token);
    try t.expectEqual(read_attempts, rig.provider.counts.read_attempts);
    try t.expectEqual(@as(u32, 1), rig.custody.generation_leases);
    try t.expectEqual(@as(u32, 0), value.windowCount());
    try t.expect(!value.readiness.?.complete and value.readiness.?.count == 0);
    try t.expectEqual(frontier.render_frame, value.director.?.current_frame);
    try t.expectEqual(frontier.render_frame, value.director.?.last_commit_frame);
    try t.expectEqual(frontier.transport_epoch, value.director.?.transport_epoch);
    try t.expectEqual(frontier.transport_epoch, value.transport.transport_epoch);
    try t.expectEqual(frontier.device_epoch, value.transport.device_epoch);
    try t.expectEqual(@as(u64, 0), try value.transport.elapsedAt(frontier.render_frame));
    try t.expectEqual(@as(u64, 64), try value.transport.elapsedAt(frontier.render_frame + 64));
    try t.expectError(error.InvalidState, value.prepareStreamFrontier(frontier));
}

test "stream frontier rejects stale foreign wrong-kind and overflowing proposals without source or clock mutation" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const one = try Rig.create(bytes, 41, .{});
    defer one.destroy() catch @panic("first retirement failed");
    const two = try Rig.create(bytes, 42, .{});
    defer two.destroy() catch @panic("second retirement failed");
    const old = try one.value.prepareStreamFrontier(frontier);
    const count = one.provider.counts;
    try t.expectError(error.Overflow, one.value.prepareStreamFrontier(.{ .render_frame = std.math.maxInt(u64), .transport_epoch = 7, .device_epoch = 3 }));
    try one.value.validateStreamFrontier(old);
    try t.expectError(error.InvalidState, one.value.prepareStreamFrontier(.{ .render_frame = 64, .transport_epoch = 1, .device_epoch = 3 }));
    try t.expectError(error.InvalidState, one.value.prepareStreamFrontier(.{ .render_frame = 64, .transport_epoch = 7, .device_epoch = 0 }));
    const current = try one.value.prepareStreamFrontier(.{ .render_frame = 8192, .transport_epoch = 8, .device_epoch = 3 });
    try t.expectError(error.InvalidState, one.value.validateStreamFrontier(old));
    try t.expectError(error.InvalidState, two.value.validateStreamFrontier(current));
    try t.expectError(error.InvalidState, one.value.validateResidentFrontier(current));
    try t.expectError(error.InvalidState, one.value.validateResidentOptionalFrontier(current));
    try t.expectError(error.InvalidState, one.value.validateResidentGraphFrontier(current));
    try t.expectEqualDeep(count, one.provider.counts);
    try t.expectEqual(@as(u64, 0), one.value.director.?.current_frame);
    try t.expectEqual(@as(u64, 0), one.value.transport.anchor_render);
}

test "real stream asset retain blocks frontier until the exact reference returns" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 51, .{});
    defer rig.destroy() catch @panic("source retirement failed");
    const first_sound = rig.value.sources[0].sound_index;
    const asset = try rig.value.streamAsset(first_sound);
    try asset.retain();
    var retained = true;
    defer if (retained) asset.release();
    try t.expectError(error.InvalidState, rig.value.prepareStreamFrontier(frontier));
    asset.release();
    retained = false;
    const token = try rig.value.prepareStreamFrontier(frontier);
    try rig.value.validateStreamFrontier(token);
}

test "actual provider open failure cannot become a fresh stream candidate and cleans original tokens" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 61, .{ .fail_open_call = 2 });
    defer rig.destroy() catch @panic("failed source retirement failed");
    try t.expectEqual(error.SourceUnavailable, rig.value.preparation_failure.?);
    try t.expectEqual(@as(usize, 1), rig.provider.counts.opened);
    try t.expectEqual(@as(usize, 1), rig.provider.counts.live);
    try t.expectError(error.InvalidState, rig.value.prepareStreamFrontier(frontier));
    try t.expectEqual(@as(u64, 0), rig.value.director.?.current_frame);
    try t.expectEqual(@as(usize, 1), rig.provider.counts.live);
}

test "actual transport pause invalidates stream proposal without changing source ownership" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 71, .{});
    defer rig.destroy() catch @panic("source retirement failed");
    const token = try rig.value.prepareStreamFrontier(frontier);
    const counts = rig.provider.counts;
    try rig.value.transport.pause(0);
    try t.expectError(error.InvalidState, rig.value.validateStreamFrontier(token));
    try t.expectEqualDeep(counts, rig.provider.counts);
    try t.expectEqual(@as(u64, 0), rig.value.director.?.current_frame);
}


test "actual V2 binding for a different context cannot authenticate this activated candidate" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.createWithSourceContext(bytes, 81, .{}, 2);
    defer rig.destroy() catch @panic("foreign-context source retirement failed");
    try t.expect(rig.value.preparation_failure == null);
    try t.expectEqual(@as(u64, 2), rig.value.source_binding.?.token.context);
    try t.expectEqual(@as(u64, 1), rig.value.director.?.context);
    const counts = rig.provider.counts;
    try t.expectError(error.InvalidBinding, rig.value.prepareStreamFrontier(frontier));
    try t.expectEqualDeep(counts, rig.provider.counts);
}

test "actual close failure retains original source token and makes candidate permanently ineligible for fresh frontier" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 91, .{ .fail_close_call = 1 });
    defer rig.destroy() catch @panic("retry source retirement failed");
    const token = try rig.value.prepareStreamFrontier(frontier);
    const binding = rig.value.source_binding.?.token;
    const source_token = rig.value.sources[0].opened.?.token;
    try rig.value.requestRetirement();
    try t.expectError(error.SourceCloseFailed, rig.value.workerRetireOne());
    try t.expect(rig.value.close_failed.load(.acquire));
    try t.expectEqualDeep(binding, rig.value.source_binding.?.token);
    try t.expectEqual(source_token, rig.value.sources[0].opened.?.token);
    try t.expectEqual(@as(usize, 4), rig.provider.counts.live);
    try t.expectEqual(@as(usize, 0), rig.provider.counts.closed);
    try t.expectError(error.InvalidState, rig.value.validateStreamFrontier(token));
    // Rig teardown retries the real failed token, closes each successful open
    // once and finally unbinds before freeing any source backing.
}

test "real entry windows opened then cancelled and closed cannot restore fresh stream history" {
    try beginBudget();
    defer endBudget();
    const bytes = try built();
    defer a.free(bytes);
    const rig = try Rig.create(bytes, 101, .{});
    defer rig.destroy() catch @panic("window source retirement failed");
    const value = rig.value;
    const token = try value.prepareStreamFrontier(frontier);
    const tables = value.loaded.tables;
    const state = tables.states[value.loaded.metadata.initial_state];
    const segment_index = tables.themes[state.theme].initial_segment;
    // Real private Generation window API with an explicit caller request. This
    // is NOT a forged schedule/receipt or claimed public Music start; no stored
    // fields are injected. It allocates and returns actual Service handles.
    defer {
        value.retireRequestWindows(1);
        value.collectWindows() catch @panic("entry window cleanup failed");
    }
    try value.prepareEntryWindows(.{
        .request_id = 1, .from = state.key.id, .to = state.key.id,
        .selector = tables.selectors[state.selector].key.id,
        .resolved_segment = tables.segments[segment_index].key.id,
        .priority = 0, .rule_id = 0, .request_epoch = 1, .selector_epoch = 0,
    }, null, 1, 256);
    try t.expectEqual(@as(u32, 4), value.windowCount());
    try t.expect(value.frontier_windows_ever_opened);
    try t.expectError(error.InvalidState, value.validateStreamFrontier(token));
    value.retireRequestWindows(1);
    // No job was submitted: cancel/close returns these genuine unconsumed
    // windows directly. Do not invoke restore/seek or a legacy provider Rig.
    try value.collectWindows();
    try t.expectEqual(@as(u32, 0), value.windowCount());
    try t.expectEqual(@as(usize, streaming.release_profile.max_streams), rig.service.free_stream_count);
    try t.expect(value.frontier_windows_ever_opened);
    try t.expectEqual(@as(u64, 0), value.director.?.current_frame);
    try t.expectEqual(@as(u64, 0), value.transport.anchor_render);
    try t.expectError(error.InvalidState, value.prepareStreamFrontier(frontier));
}
