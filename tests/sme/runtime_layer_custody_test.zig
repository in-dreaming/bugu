//! Narrow typed foundation consumers. These do not claim public gain playback.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const compiler = @import("sme-compiler");
const bank = @import("sme-bank");
const media = @import("sme-media-pipeline");
const fixture = @import("sme-layer-curve-fixture");
const registry_module = @import("sme-generation-admission").registry;
const Generation = @typeInfo(@typeInfo(@FieldType(music.MusicRuntime, "generation")).optional.child).pointer.child;
const t = std.testing;
const a = t.allocator;
const layer = music.LayerId.fromName("layer") catch unreachable;
const parameter = music.MusicParameterId.fromName("gain-driver") catch unreachable;
fn build() ![]u8 {
    var sources: fixture.Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = fixture.Sources.read } };
    var registry = try fixture.registry(&pipeline);
    try @import("sme-logic-compiler").install(&registry);
    const declared = try std.mem.replaceOwned(u8, a, fixture.project, "\"bus\",\"curves\"", "\"bus\",\"curves\",\"logic\"");
    defer a.free(declared);
    const source = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ declared, @import("sme-runtime-layer-gain-fixture").logic_source, "\n[[parameters]]\nid=\"gain-driver\"\nminimum=0\nmaximum=1\n" });
    defer a.free(source);
    var ast = try compiler.parse(a, source);
    defer ast.deinit();
    // Typed source edit before genuine curve/media/compiler passes. Linear
    // amplitude is explicit; this is not the fixture's original decibel unit.
    @constCast(ast.tables.curve_points)[0].value = 0;
    @constCast(ast.tables.curve_points)[1].value = 0.5;
    @constCast(ast.tables.curve_points)[2].value = 1;
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    return bank.build(a, produced.ir);
}
test "layer controller keeps authored curves separate from fresh runtime identity and exact group incarnation" {
    const bytes = try build();
    defer a.free(bytes);
    const generation = try Generation.prepareContentBindings(a, bytes, false, .disabled, .{ .bindings = &.{.{ .layer = layer, .parameter = parameter }} });
    defer generation.destroy();
    try generation.assignRuntimeIdentity(444);
    var registry: registry_module.Registry(Generation) = .{};
    const handle = try registry.adoptInitial(generation, .{ .build_id = 12, .content_hash = generation.loaded.content_hash }, @enumFromInt(444));
    generation.registered(&registry, handle);
    defer generation.withdraw();
    const owner = generation.layer_owner.?;
    try owner.adopt(.{ .context = 7, .handle = .{ .index = 0, .generation = 9 }, .asset_generation = 444 }, 444);
    try t.expectEqual(@as(u64, 12), owner.authored_generation);
    try t.expectEqual(@as(u64, 444), owner.runtime_generation);
    const group: audio.runtime.GroupHandle = .{ .index = 0, .generation = 21 };
    try t.expect(try generation.prepareLayerController(group, generation.loaded.tables.segments[0].key.id));
    const instance = (try owner.get(group)).?;
    try t.expectEqual(@as(u64, 444), instance.controller.instance.bank_generation);
    try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
    try t.expectEqual(@as(u64, 1), (try registry.get(handle)).control_plan_leases);
    try t.expectError(error.OwnershipPending, registry.withdraw(handle));
    try t.expectError(error.InvalidHandle, generation.releaseLayerController(.{ .index = 0, .generation = 22 }));
    try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
    try generation.closeLayerController(group);
    // Closing controller allocations is not returning its physical group credit.
    try t.expectEqual(@as(u64, 1), (try registry.get(handle)).control_plan_leases);
    try generation.releaseLayerController(group);
    try t.expectEqual(@as(u64, 0), (try registry.get(handle)).control_plan_leases);
    try t.expectError(error.InvalidState, generation.releaseLayerController(group));
}
test "layer copied identity rejects mismatched adoption and invalid group before credit reservation" {
    const bytes = try build();
    defer a.free(bytes);
    const generation = try Generation.prepareContentBindings(a, bytes, false, .disabled, .{ .bindings = &.{.{ .layer = layer, .parameter = parameter }} });
    defer generation.destroy();
    try generation.assignRuntimeIdentity(445);
    var registry: registry_module.Registry(Generation) = .{};
    const handle = try registry.adoptInitial(generation, .{ .build_id = 12, .content_hash = generation.loaded.content_hash }, @enumFromInt(445));
    generation.registered(&registry, handle);
    defer generation.withdraw();
    const owner = generation.layer_owner.?;
    try t.expectError(error.InvalidState, owner.adopt(.{ .context = 7, .handle = .{ .index = 0, .generation = 9 }, .asset_generation = 12 }, 445));
    try t.expect(owner.reference == null);
    try owner.adopt(.{ .context = 7, .handle = .{ .index = 0, .generation = 9 }, .asset_generation = 445 }, 445);
    // controllerCount rejects this invalid handle before any credit is reserved.
    // This is early-rejection coverage, not the allocation rollback case below.
    try t.expectError(error.InvalidHandle, generation.prepareLayerController(.{ .index = 0, .generation = 0 }, generation.loaded.tables.segments[0].key.id));
    try t.expectEqual(@as(u32, 0), generation.layer_controller_leases);
    try t.expectEqual(@as(usize, 0), owner.instance_count);
    try t.expectEqual(@as(u64, 0), (try registry.get(handle)).control_plan_leases);
}

/// Observe real custody at the failing allocation, before errdefer unwinds it.
/// The standard failing allocator owns the fault; this wrapper only reads the
/// Generation/Registry and forwards allocation, resize, remap, and free calls.
const ReservationWitnessAllocator = struct {
    failing: std.testing.FailingAllocator = .init(a, .{}),
    watching: ?*Generation = null,
    failure: ?struct { registry_credits: u64, controller_credits: u32, instances: usize } = null,

    fn allocator(self: *ReservationWitnessAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ReservationWitnessAllocator = @ptrCast(@alignCast(raw));
        const result = self.failing.allocator().rawAlloc(len, alignment, ra);
        if (result == null) if (self.watching) |generation| {
            const entry = generation.registry.?.get(generation.registry_handle.?) catch unreachable;
            self.failure = .{
                .registry_credits = entry.control_plan_leases,
                .controller_credits = generation.layer_controller_leases,
                .instances = generation.layer_owner.?.instance_count,
            };
        };
        return result;
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *ReservationWitnessAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawResize(memory, alignment, new_len, ra);
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *ReservationWitnessAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawRemap(memory, alignment, new_len, ra);
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *ReservationWitnessAllocator = @ptrCast(@alignCast(raw));
        self.failing.allocator().rawFree(memory, alignment, ra);
    }
};

test "valid layer group allocation failures return actual reserved credit and permit clean retry" {
    const bytes = try build();
    defer a.free(bytes);
    // The four allocations in Owner.prepareSource/LayerController.init are the
    // Instance, curve descriptors, curve points, and bindings. Later failures
    // exercise real partial-allocation cleanup as well as credit rollback.
    for (0..4) |failure_offset| {
        var witness: ReservationWitnessAllocator = .{};
        const generation = try Generation.prepareContentBindings(witness.allocator(), bytes, false, .disabled, .{ .bindings = &.{.{ .layer = layer, .parameter = parameter }} });
        defer generation.destroy();
        try generation.assignRuntimeIdentity(446);
        var registry: registry_module.Registry(Generation) = .{};
        const handle = try registry.adoptInitial(generation, .{ .build_id = 12, .content_hash = generation.loaded.content_hash }, @enumFromInt(446));
        generation.registered(&registry, handle);
        defer generation.withdraw();
        const owner = generation.layer_owner.?;
        try owner.adopt(.{ .context = 7, .handle = .{ .index = 0, .generation = 9 }, .asset_generation = 446 }, 446);
        const group: audio.runtime.GroupHandle = .{ .index = 0, .generation = 23 };
        const segment = generation.loaded.tables.segments[0].key.id;
        const allocation_start = witness.failing.allocations;
        const deallocation_start = witness.failing.deallocations;
        const retained_bytes = witness.failing.allocated_bytes - witness.failing.freed_bytes;
        witness.watching = generation;
        witness.failing.fail_index = witness.failing.alloc_index + failure_offset;

        try t.expectError(error.OutOfMemory, generation.prepareLayerController(group, segment));
        witness.watching = null;
        witness.failing.fail_index = std.math.maxInt(usize);
        try t.expect(witness.failing.has_induced_failure);
        const failure = witness.failure orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(u64, 1), failure.registry_credits);
        // Local controller credits publish only after construction succeeds.
        try t.expectEqual(@as(u32, 0), failure.controller_credits);
        try t.expectEqual(@as(usize, 0), failure.instances);
        try t.expectEqual(failure_offset, witness.failing.allocations - allocation_start);
        try t.expectEqual(failure_offset, witness.failing.deallocations - deallocation_start);
        try t.expectEqual(retained_bytes, witness.failing.allocated_bytes - witness.failing.freed_bytes);
        try t.expectEqual(@as(u32, 0), generation.layer_controller_leases);
        try t.expectEqual(@as(u64, 0), (try registry.get(handle)).control_plan_leases);
        try t.expectEqual(@as(usize, 0), owner.instance_count);
        try t.expectEqual(@as(u8, 0), try owner.controllerCount(group));
        for (owner.instances, owner.fallback_instances) |original, fallback| try t.expect(original == null and fallback == null);
        generation.assertControlCredits();

        // Reuse the exact handle without reconstructing the Generation/Owner.
        try t.expect(try generation.prepareLayerController(group, segment));
        try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
        try t.expectEqual(@as(u64, 1), (try registry.get(handle)).control_plan_leases);
        try t.expectEqual(@as(usize, 1), owner.instance_count);
        try t.expectEqual(@as(u8, 1), try owner.controllerCount(group));
        try t.expectError(error.InvalidState, generation.prepareLayerController(group, segment));
        try t.expectError(error.InvalidState, generation.releaseLayerController(group));
        try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
        try t.expectEqual(@as(u64, 1), (try registry.get(handle)).control_plan_leases);
        try t.expectError(error.OwnershipPending, registry.withdraw(handle));
        try generation.closeLayerController(group);
        try generation.closeLayerController(group);
        try t.expect((try owner.get(group)).?.controller_closed);
        try t.expectEqual(@as(u32, 1), generation.layer_controller_leases);
        try t.expectEqual(@as(u64, 1), (try registry.get(handle)).control_plan_leases);
        try generation.releaseLayerController(group);
        try t.expectError(error.InvalidState, generation.releaseLayerController(group));
        try t.expectEqual(@as(u32, 0), generation.layer_controller_leases);
        try t.expectEqual(@as(u64, 0), (try registry.get(handle)).control_plan_leases);
        try t.expectEqual(@as(usize, 0), owner.instance_count);
        try t.expectEqual(@as(u8, 0), try owner.controllerCount(group));
        try t.expectEqual(retained_bytes, witness.failing.allocated_bytes - witness.failing.freed_bytes);
        generation.assertControlCredits();
    }
}
