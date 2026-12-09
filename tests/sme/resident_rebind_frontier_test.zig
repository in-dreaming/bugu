//! Private fresh-candidate frontier only. This does not authorize owner rebind.
const std = @import("std");
const audio = @import("bugu_audio");
const f = @import("sme-runtime-v1-fixture");
const fixture = f.source;
const t = std.testing;
const a = t.allocator;
// Reuse the actual MusicRuntime's Generation type, avoiding a second module
// identity for runtime_assets.zig and its imports.
const Generation = std.meta.Child(std.meta.Child(@FieldType(audio.music.MusicRuntime, "generation")));
const Registry = std.meta.Child(std.meta.Child(@FieldType(Generation, "registry")));
const frontier: Generation.ResidentFrontier = .{ .render_frame = 4096, .transport_epoch = 7, .device_epoch = 3 };

fn sourceBytes() ![]u8 {
    // Parameters and contexts are logic-owned tables; declare their actual capability.
    const declaration = "required_capabilities=[\"core\",\"tempo\",\"selection\",\"transitions\",\"bus\"]";
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, fixture.source, declaration));
    const base = try std.mem.replaceOwned(u8, a, fixture.source, declaration, "required_capabilities=[\"core\",\"tempo\",\"selection\",\"logic\",\"transitions\",\"bus\"]");
    defer a.free(base);
    const text = try std.mem.concat(a, u8, &.{ base, "\n[[parameters]]\nid=\"frontier-gain\"\ninitial=0.25\nminimum=0\nmaximum=1\nattack_frames=16\nrelease_frames=32\n" ++
        "\n[[contexts]]\nid=\"frontier-context\"\nkind=\"integer\"\ninitial_integer=7\n" ++
        "\n[[logic]]\nid=\"frontier-true\"\ninstructions={first=0,count=2}\n[[instructions]]\nid=\"frontier-true-literal\"\nop=\"push_bool\"\ninteger=1\n[[instructions]]\nid=\"frontier-true-return\"\nop=\"return_bool\"\n" });
    defer a.free(text);
    return fixture.buildSourceWithPasses(a, text, @import("sme-logic-compiler").install);
}
fn fresh(allocator: std.mem.Allocator, bytes: []const u8, identity: u64) !*Generation {
    const generation = try Generation.prepareContentCrossfade(allocator, bytes, false, .disabled, .{}, .full_span, false, .{});
    errdefer generation.destroy();
    try generation.assignRuntimeIdentity(identity);
    try generation.activate(.{ .context = 1, .seed = 17, .quantum_frames = 256 });
    return generation;
}

test "genuine private activation computes frontier without allocation then applies initial clocks and parameters once" {
    const bytes = try sourceBytes();
    defer a.free(bytes);
    var counted = t.FailingAllocator.init(a, .{});
    const generation = try fresh(counted.allocator(), bytes, 33);
    defer generation.destroy();
    try generation.allocatePlayCustody(); // Genuine allocated but unbound anchor.
    const d = generation.director.?;
    try t.expectEqual(@as(usize, 1), d.tables.parameters.len);
    try t.expectEqual(@as(usize, 1), d.tables.contexts.len);
    try t.expect(d.tables.selectors.len != 0);
    const initial_parameter = d.parameters[0];
    const initial_context = d.contexts[0];
    const initial_selector = d.selectors[0];
    const allocations = counted.allocations;
    counted.fail_index = counted.alloc_index;
    defer counted.fail_index = std.math.maxInt(usize);
    const token = try generation.prepareResidentFrontier(frontier);
    try t.expectEqual(@as(u64, 0), d.current_frame);
    try t.expectEqual(@as(u64, 0), generation.transport.anchor_render);
    try generation.validateResidentFrontier(token);
    generation.applyResidentFrontier(token);
    try t.expect(!counted.has_induced_failure);
    try t.expectEqual(allocations, counted.allocations);
    try t.expectEqual(frontier.render_frame, d.current_frame);
    try t.expectEqual(frontier.render_frame, d.last_commit_frame);
    try t.expectEqual(frontier.transport_epoch, d.transport_epoch);
    try t.expectEqual(@as(u64, 0), d.current_bar);
    try t.expectEqual(@as(u64, 0), d.entered_bar);
    try t.expectEqual(frontier.render_frame, d.parameters[0].start_frame);
    try t.expectEqual(initial_parameter.value, d.parameters[0].value);
    try t.expectEqual(initial_parameter.target, d.parameters[0].target);
    try t.expectEqual(initial_parameter.start, d.parameters[0].start);
    try t.expectEqual(initial_parameter.duration, d.parameters[0].duration);
    try t.expectEqualDeep(initial_context, d.contexts[0]);
    try t.expectEqualDeep(initial_selector, d.selectors[0]);
    try t.expectEqual(frontier.render_frame, generation.transport.anchor_render);
    try t.expectEqual(frontier.transport_epoch, generation.transport.transport_epoch);
    try t.expectEqual(frontier.device_epoch, generation.transport.device_epoch);
    try t.expectEqual(@as(u64, 0), try generation.transport.elapsedAt(frontier.render_frame));
    try t.expectEqual(@as(u64, 0), (try generation.transport.position(frontier.render_frame)).loop_epoch);
    try t.expectEqual(@as(u64, 256), try generation.transport.elapsedAt(frontier.render_frame + 256));
    try t.expectError(error.InvalidState, generation.validateResidentFrontier(token));
    try t.expectError(error.InvalidState, generation.prepareResidentFrontier(frontier));
}

test "private proposal rejects zero epochs overflow stale and foreign tokens without changing fresh fields" {
    const bytes = try sourceBytes();
    defer a.free(bytes);
    const first = try fresh(a, bytes, 41);
    defer first.destroy();
    const second = try fresh(a, bytes, 42);
    defer second.destroy();
    try t.expectError(error.InvalidState, first.prepareResidentFrontier(.{ .render_frame = 4096, .transport_epoch = 1, .device_epoch = 3 }));
    try t.expectError(error.InvalidState, first.prepareResidentFrontier(.{ .render_frame = 4096, .transport_epoch = 7, .device_epoch = 0 }));
    const old = try first.prepareResidentFrontier(frontier);
    try t.expectError(error.Overflow, first.prepareResidentFrontier(.{ .render_frame = std.math.maxInt(u64), .transport_epoch = 7, .device_epoch = 3 }));
    try first.validateResidentFrontier(old); // Failed prepare did not supersede it.
    const next = try first.prepareResidentFrontier(.{ .render_frame = 8192, .transport_epoch = 8, .device_epoch = 3 });
    try t.expect(next.serial > old.serial);
    try t.expectError(error.InvalidState, first.validateResidentFrontier(old));
    try t.expectError(error.InvalidState, second.validateResidentFrontier(next));
    try t.expectError(error.InvalidState, first.validateResidentFrontier(.{ .generation = first, .serial = 0 }));
    try t.expectEqual(@as(u64, 0), first.director.?.current_frame);
    try t.expectEqual(@as(u64, 0), first.transport.anchor_render);
    try first.validateResidentFrontier(next);
    first.applyResidentFrontier(next);
    try t.expectEqual(@as(u64, 8192), first.director.?.current_frame);
}

test "real retained PCM reference blocks candidate frontier until the exact reference returns" {
    const bytes = try sourceBytes();
    defer a.free(bytes);
    const generation = try fresh(a, bytes, 51);
    defer generation.destroy();
    try generation.owners[0].retain();
    var retained = true;
    defer if (retained) generation.owners[0].release();
    try t.expectError(error.InvalidState, generation.prepareResidentFrontier(frontier));
    generation.owners[0].release();
    retained = false;
    const token = try generation.prepareResidentFrontier(frontier);
    try generation.validateResidentFrontier(token);
}

test "real Director advancement or Clock pause invalidates a prepared fresh proposal" {
    const bytes = try sourceBytes();
    defer a.free(bytes);
    for ([_]bool{ false, true }) |advance_director| {
        const generation = try fresh(a, bytes, 61);
        defer generation.destroy();
        const token = try generation.prepareResidentFrontier(frontier);
        if (advance_director) try generation.director.?.advance(1, 0) else try generation.transport.pause(1);
        try t.expectError(error.InvalidState, generation.validateResidentFrontier(token));
        try t.expectError(error.InvalidState, generation.prepareResidentFrontier(frontier));
    }
}

test "actual registration and withdrawal never turn an old generation into a fresh candidate" {
    const bytes = try sourceBytes();
    defer a.free(bytes);
    const generation = try fresh(a, bytes, 71);
    defer generation.destroy();
    const registry = try a.create(Registry);
    defer a.destroy(registry);
    registry.* = .{};
    const token = try generation.prepareResidentFrontier(frontier);
    const handle = try registry.adoptInitial(generation, .{ .build_id = generation.director.?.bank_build_id, .content_hash = generation.loaded.content_hash }, @enumFromInt(71));
    generation.registered(registry, handle);
    var registered = true;
    defer if (registered) generation.withdraw();
    try t.expectError(error.InvalidState, generation.validateResidentFrontier(token));
    generation.withdraw();
    registered = false;
    try t.expectEqual(@as(usize, 0), registry.count());
    try t.expect(generation.registry == null and generation.registry_handle == null);
    try t.expectEqual(@as(u64, 0), generation.director.?.current_frame);
    try t.expectError(error.InvalidState, generation.prepareResidentFrontier(frontier));
}

test "genuine public resident playback cannot be reanchored by private candidate helper" {
    const run = try f.Run.create(.{ .kind = .offline, .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    const ticket = try run.start();
    var accepted: usize = 0;
    var executed: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(receipt.event.terminal == .executed);
            try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
            executed += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), executed);
    try t.expectEqual(fixture.state_calm, (try run.owner.snapshotV1()).committed_state);
    const generation = run.owner.generation.?;
    const frame = run.renderer.renderFrame();
    const director_frame = generation.director.?.current_frame;
    const transport_frame = generation.transport.anchor_render;
    try t.expectError(error.InvalidState, generation.prepareResidentFrontier(frontier));
    try t.expectEqual(frame, run.renderer.renderFrame());
    try t.expectEqual(director_frame, generation.director.?.current_frame);
    try t.expectEqual(transport_frame, generation.transport.anchor_render);
}
