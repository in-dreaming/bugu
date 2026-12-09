//! Registry primitive tests only. Payloads are owned test allocations, not Music
//! Generations; these do NOT establish backend/Worker retirement or B playback.
const std = @import("std");
const r = @import("sme-generation-admission").registry;
const Payload = struct { value: u64 };
const Registry = r.Registry(Payload);
const a = std.testing.allocator;
const first: r.Identity = .{ .build_id = 1, .content_hash = @splat(1) };
const second: r.Identity = .{ .build_id = 2, .content_hash = @splat(2) };

fn withdrawn(registry: *Registry, payload: *Payload) !r.WithdrawnBinding {
    const handle = try registry.adoptInitial(payload, first, @enumFromInt(26));
    try std.testing.expectEqual(payload, try registry.withdraw(handle));
    return registry.last_withdrawn_active.?;
}

test "stopped reservation follows actual credit return and active withdrawal" {
    var registry: Registry = .{};
    const payload = try a.create(Payload);
    defer a.destroy(payload);
    payload.* = .{ .value = 1 };
    const handle = try registry.adoptInitial(payload, first, @enumFromInt(26));
    try registry.acquireControl(handle);
    try registry.reservePlayEnvelopes(handle, 1024);
    try std.testing.expectError(error.OwnershipPending, registry.withdraw(handle));
    try std.testing.expect(registry.last_withdrawn_active == null);
    try registry.releaseControl(handle);
    try std.testing.expectError(error.OwnershipPending, registry.withdraw(handle));
    try registry.releasePlayEnvelopes(handle, 1024);
    try std.testing.expectEqual(payload, try registry.withdraw(handle));
    const previous = registry.last_withdrawn_active.?;
    const reservation = try registry.reserveStoppedIdentity(previous, second);
    try std.testing.expectEqual(@as(u64, 27), reservation.generation.value());
    try std.testing.expectEqual(@as(usize, 0), registry.count());
    const replacement = try a.create(Payload);
    defer a.destroy(replacement);
    replacement.* = .{ .value = 2 };
    const next = try registry.adoptReservedStopped(replacement, reservation);
    const entry = try registry.get(next);
    try std.testing.expectEqual(replacement, entry.payload);
    try std.testing.expectEqual(@as(u64, 0), entry.control_plan_leases);
    try std.testing.expectEqual(@as(u64, 0), entry.borrowed_resident_pcm);
    try std.testing.expectEqual(@as(u64, 0), entry.prepared_music_groups);
    try std.testing.expectEqual(@as(u64, 0), entry.snapshot_slots);
    try std.testing.expectEqual(@as(u64, 0), entry.play_envelopes);
    try std.testing.expectError(error.InvalidHandle, registry.get(handle));
    try std.testing.expectError(error.InvalidState, registry.adoptReservedStopped(payload, reservation));
    try std.testing.expectEqual(replacement, try registry.withdraw(next));
}

test "stopped identity XOR and same content reject before counters change" {
    var registry: Registry = .{};
    var payload: Payload = .{ .value = 1 };
    const previous = try withdrawn(&registry, &payload);
    const before = registry;
    try std.testing.expectError(error.InvalidIdentity, registry.reserveStoppedIdentity(previous, .{ .build_id = 1, .content_hash = @splat(2) }));
    try std.testing.expectError(error.InvalidIdentity, registry.reserveStoppedIdentity(previous, .{ .build_id = 2, .content_hash = @splat(1) }));
    try std.testing.expectError(error.SameContent, registry.reserveStoppedIdentity(previous, first));
    try std.testing.expectEqualDeep(before, registry);
    var stale_previous = previous;
    stale_previous.handle.incarnation += 1;
    try std.testing.expectError(error.InvalidState, registry.reserveStoppedIdentity(stale_previous, second));
    try std.testing.expectEqualDeep(before, registry);
}

test "stopped cancel compares exact reservation and cannot cancel replacement ABA" {
    var registry: Registry = .{};
    var payload: Payload = .{ .value = 1 };
    const previous = try withdrawn(&registry, &payload);
    const first_try = try registry.reserveStoppedIdentity(previous, second);
    var forged = first_try;
    forged.identity.content_hash[0] ^= 1;
    try std.testing.expectError(error.InvalidState, registry.cancelStoppedIdentity(forged));
    try registry.cancelStoppedIdentity(first_try);
    try std.testing.expectError(error.InvalidState, registry.cancelStoppedIdentity(first_try));
    const retry = try registry.reserveStoppedIdentity(previous, second);
    try std.testing.expect(retry.serial > first_try.serial);
    try std.testing.expect(retry.generation.value() > first_try.generation.value());
    try std.testing.expectEqual(first_try.handle.index, retry.handle.index);
    try std.testing.expect(retry.handle.incarnation > first_try.handle.incarnation);
    const retry_before = registry;
    try std.testing.expectError(error.InvalidState, registry.cancelStoppedIdentity(first_try));
    try std.testing.expectEqualDeep(retry_before, registry);
    try std.testing.expectError(error.InvalidState, registry.adoptReservedStopped(&payload, first_try));
    try std.testing.expectEqualDeep(retry_before, registry);
    var forged_adoption = retry;
    forged_adoption.handle.incarnation += 1;
    try std.testing.expectError(error.InvalidState, registry.adoptReservedStopped(&payload, forged_adoption));
    try std.testing.expectEqualDeep(retry_before, registry);
    try registry.validateStoppedReservation(retry);
    try std.testing.expectError(error.InvalidState, registry.reserveInitialIdentity(second, @enumFromInt(26)));
    try std.testing.expectError(error.InvalidState, registry.adoptInitial(&payload, second, @enumFromInt(26)));
    try registry.cancelStoppedIdentity(retry);
}

test "stopped bounded counter exhaustion rejects without consuming another identity" {
    // Exhaustion injection is negative-only; no injected state authorizes success.
    var registry: Registry = .{};
    var payload: Payload = .{ .value = 1 };
    const previous = try withdrawn(&registry, &payload);
    registry.high_water = std.math.maxInt(u64);
    const before = registry;
    try std.testing.expectError(error.IdentityExhausted, registry.reserveStoppedIdentity(previous, second));
    try std.testing.expectEqualDeep(before, registry);
    registry.high_water = 26;
    registry.next_stopped_reservation = std.math.maxInt(u64);
    const serial_before = registry;
    try std.testing.expectError(error.IdentityExhausted, registry.reserveStoppedIdentity(previous, second));
    try std.testing.expectEqualDeep(serial_before, registry);
    registry.next_stopped_reservation = 1;
    registry.incarnations = @splat(std.math.maxInt(u64));
    const slots_before = registry;
    try std.testing.expectError(error.RegistryFull, registry.reserveStoppedIdentity(previous, second));
    try std.testing.expectEqualDeep(slots_before, registry);
}

test "stopped withdrawal independently preserves borrowed group and snapshot custody" {
    var registry: Registry = .{};
    var payload: Payload = .{ .value = 1 };
    const handle = try registry.adoptInitial(&payload, first, @enumFromInt(26));
    try registry.acquireBorrowed(handle);
    const borrowed = registry;
    try std.testing.expectError(error.OwnershipPending, registry.withdraw(handle));
    try std.testing.expectEqualDeep(borrowed, registry);
    try registry.releaseBorrowed(handle);
    try registry.acquirePreparedGroup(handle);
    const group = registry;
    try std.testing.expectError(error.OwnershipPending, registry.withdraw(handle));
    try std.testing.expectEqualDeep(group, registry);
    try registry.releasePreparedGroup(handle);
    try registry.acquireSnapshot(handle);
    const snapshot = registry;
    try std.testing.expectError(error.OwnershipPending, registry.withdraw(handle));
    try std.testing.expectEqualDeep(snapshot, registry);
    try registry.releaseSnapshot(handle);
    try std.testing.expect(registry.last_withdrawn_active == null);
    try std.testing.expectEqual(&payload, try registry.withdraw(handle));
    try std.testing.expectEqualDeep(handle, registry.last_withdrawn_active.?.handle);
}
