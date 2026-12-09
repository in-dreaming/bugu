//! Real Worker/Control ownership regressions. No fabricated Generation payload,
//! scheduler receipt, or Render behavior is used by this access-only test seam.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const model = @import("sme-generation-admission");
const music = f.music;
const stage = music.MusicRuntime.ReloadTesting;
const registry = music.MusicRuntime.RegistryTesting;
const m = model.contracts.migration;
const p = model.policy;
const a = std.testing.allocator;
const states = [_]music.MusicStateId{ f.source.state_calm, f.source.state_active };
const segments = [_]music.SegmentId{ f.source.segment_calm, f.source.segment_active, f.source.segment_sfx };
const selectors = [_]music.SegmentSelectorId{
    music.SegmentSelectorId.fromName("early-calm-selector") catch unreachable,
    music.SegmentSelectorId.fromName("early-active-selector") catch unreachable,
};
const policy_catalog = [_]p.Selector{ .{ .id = selectors[0], .stochastic = false }, .{ .id = selectors[1], .stochastic = false } };
const profile = model.contracts.retention.GenerationRetentionProfile{ .history_capacity = 1, .rollback_retention = 1, .max_retained_bytes = std.math.maxInt(u64), .max_retained_leases = 2 };
const Contracts = struct {
    map: m.MigrationMapV1,
    policy: p.RuntimeMigrationPolicyV1,
    context: m.ValidationContext,
    fn init(from: u64, to: u64) !Contracts {
        const inventory = m.Inventory{ .states = &states, .segments = &segments, .selectors = &selectors };
        const context = m.ValidationContext{ .from_build_id = from, .to_build_id = to, .source = inventory, .target = inventory, .required = inventory };
        const state_pairs = [_]m.StateMapping{ .{ .from = states[0], .to = states[0] }, .{ .from = states[1], .to = states[1] } };
        const segment_pairs = [_]m.SegmentMapping{ .{ .from = segments[0], .to = segments[0] }, .{ .from = segments[1], .to = segments[1] }, .{ .from = segments[2], .to = segments[2] } };
        const selector_pairs = [_]m.SelectorMapping{ .{ .from = selectors[0], .to = selectors[0] }, .{ .from = selectors[1], .to = selectors[1] } };
        var map = try m.MigrationMapV1.init(a, .{ .from_build_id = from, .to_build_id = to, .required_capabilities = 15, .history_policy = .remap_exact, .states = &state_pairs, .segments = &segment_pairs, .selectors = &selector_pairs }, context);
        errdefer map.deinit();
        const policy = try p.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = from, .to_build_id = to, .map_hash = map.content_hash, .required_capabilities = 0 }, &map, context, .{ .source = &policy_catalog, .target = &policy_catalog }, null);
        return .{ .map = map, .policy = policy, .context = context };
    }
    fn deinit(self: *Contracts) void { self.policy.deinit(); self.map.deinit(); }
};
fn replacement() ![]u8 {
    // Lower authored generation deliberately differs from fresh runtime identity.
    const source = try std.mem.replaceOwned(u8, a, f.source.source, "generation=26", "generation=5");
    defer a.free(source);
    return f.source.buildSource(a, source);
}
fn preparedContracts(run: *f.Run, ticket: anytype) !Contracts {
    try std.testing.expect(try run.owner.workerOneV1());
    const status = try stage.poll(run.owner, ticket);
    try std.testing.expect(status == .assets_prepared);
    return Contracts.init(status.assets_prepared.source_build_id, status.assets_prepared.target_build_id);
}
fn admit(run: *f.Run, ticket: anytype, contracts: *const Contracts) !model.registry.Admission {
    return registry.admit(run.owner, ticket, &contracts.map, &contracts.policy, profile, null);
}

test "R16-registry initial actual load transfers one owner with zero Control credits" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try run.load();
    const view = try registry.view(run.owner);
    try std.testing.expectEqual(@as(usize, 1), view.count);
    try std.testing.expect(view.candidate == null);
    const entry = try registry.entry(run.owner, view.active.?);
    try std.testing.expect(!entry.candidate);
    try std.testing.expectEqual(@as(u64, 26), entry.runtime_generation.value());
    try std.testing.expectEqual(@as(u64, 0), entry.control_plan_leases);
    try std.testing.expect(entry.retained_bytes > 0);
}

test "R16-registry candidate transfers only after acquire-completed and abort returns both credits" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.memoryUsageV1();
    const initial = try registry.view(run.owner);
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expectEqual(@as(usize, 1), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, initial.active.?)).control_plan_leases);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(@as(usize, 1), (try registry.view(run.owner)).count);
    _ = try stage.poll(run.owner, ticket);
    const held = try registry.view(run.owner);
    try std.testing.expectEqual(@as(usize, 2), held.count);
    const candidate = try registry.entry(run.owner, held.candidate.?);
    try std.testing.expectEqual(@as(u64, 1), candidate.control_plan_leases);
    try std.testing.expectEqual(@as(u64, 27), candidate.runtime_generation.value());
    _ = try stage.abort(run.owner, ticket);
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, held.candidate.?));
    try std.testing.expectEqual(@as(u64, 0), (try registry.entry(run.owner, initial.active.?)).control_plan_leases);
    try std.testing.expectEqual(before, try run.owner.memoryUsageV1());
}

test "R16-registry real Pending acquires before publication and releases after terminal collection" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    const view = try registry.view(run.owner);
    _ = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    try std.testing.expectEqual(@as(u64, 2), (try registry.entry(run.owner, view.active.?)).control_plan_leases);
    const pcm = try run.render(256); defer a.free(pcm);
    // Render alone cannot return the Control-side plan owner.
    try std.testing.expectEqual(@as(u64, 2), (try registry.entry(run.owner, view.active.?)).control_plan_leases);
    try run.pump();
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, view.active.?)).control_plan_leases);
    _ = try stage.abort(run.owner, ticket);
    try std.testing.expectEqual(@as(u64, 0), (try registry.entry(run.owner, view.active.?)).control_plan_leases);
}

test "R16-registry reused candidate slot rejects old incarnation and exact source generation" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const first = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, first); defer contracts.deinit();
    const old = (try registry.view(run.owner)).candidate.?;
    _ = try stage.abort(run.owner, first); try stage.acknowledge(run.owner, first);
    var stale_source = run.bank.?; stale_source.asset_generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, stage.begin(run.owner, stale_source, bytes));
    const second = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1()); _ = try stage.poll(run.owner, second);
    const current = (try registry.view(run.owner)).candidate.?;
    try std.testing.expectEqual(old.index, current.index);
    try std.testing.expect(current.incarnation > old.incarnation);
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, old));
}

test "R16-registry exact retained allocations and real credits admit a fresh runtime identity" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try run.owner.snapshotV1();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    const admission = try admit(run, ticket, &contracts);
    const view = try registry.view(run.owner);
    const active = try registry.entry(run.owner, view.active.?);
    const candidate = try registry.entry(run.owner, view.candidate.?);
    try std.testing.expectEqual(@as(u64, 27), admission.runtime_generation.value());
    try std.testing.expectEqual(@as(u64, 5), (try stage.poll(run.owner, ticket)).assets_prepared.authored_generation);
    try std.testing.expectEqual(@as(usize, 2), admission.totals.generations);
    try std.testing.expectEqual(@as(usize, 1), admission.totals.history);
    try std.testing.expectEqual(@as(u64, 2), admission.totals.leases);
    try std.testing.expectEqual(active.retained_bytes + candidate.retained_bytes + view.shared_storage_bytes + view.contract_storage_bytes, admission.totals.bytes);
    try std.testing.expectEqual(@as(u64, 7 * 16), view.contract_storage_bytes);
    try std.testing.expectEqual((try run.owner.memoryUsageV1()).observedRetainedBytes(), admission.totals.bytes);
    try registry.validate(run.owner, ticket, admission);
    const after = try run.owner.snapshotV1();
    try std.testing.expectEqual(before.bank, after.bank);
    try std.testing.expectEqual(before.transport_epoch, after.transport_epoch);
    try std.testing.expectEqual(before.committed_state, after.committed_state);
    // A caller mutation cannot alter the owned copy. Reusing mutated input is
    // rejected before clearing the previously admitted owned contracts.
    @constCast(contracts.map.description.states)[0].to = .invalid;
    try std.testing.expectError(error.InvalidId, admit(run, ticket, &contracts));
    try registry.validate(run.owner, ticket, admission);
}

test "R16-registry profile count bytes and leases fail without extra ID consumption or partial custody" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    const baseline = try run.owner.memoryUsageV1();
    // Identity was already reserved for possible source preparation. Capacity
    // failure consumes no second ID and cannot publish or activate that ID.
    var limits = profile; limits.history_capacity = 0; limits.rollback_retention = 0;
    try std.testing.expectError(error.HistoryCapacityExceeded, registry.admit(run.owner, ticket, &contracts.map, &contracts.policy, limits, null));
    limits = profile; limits.max_retained_bytes = 1;
    try std.testing.expectError(error.ByteCapacityExceeded, registry.admit(run.owner, ticket, &contracts.map, &contracts.policy, limits, null));
    limits = profile; limits.max_retained_leases = 1;
    try std.testing.expectError(error.LeaseCapacityExceeded, registry.admit(run.owner, ticket, &contracts.map, &contracts.policy, limits, null));
    const view = try registry.view(run.owner);
    try std.testing.expectEqual(@as(u64, 27), view.high_water);
    try std.testing.expectEqual(@as(u64, 0), view.contract_storage_bytes);
    try std.testing.expectEqual(@as(usize, 2), view.count);
    try std.testing.expectEqual(baseline, try run.owner.memoryUsageV1());
    _ = try admit(run, ticket, &contracts);
}

test "R16-registry same content cleans the real candidate without identity or admission churn" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const before = try registry.view(run.owner);
    const memory = try run.owner.memoryUsageV1();
    const bytes = try f.source.build(a); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    try std.testing.expectEqual(.unchanged, try stage.poll(run.owner, ticket));
    try std.testing.expectEqual(before, try registry.view(run.owner));
    try std.testing.expectEqual(memory, try run.owner.memoryUsageV1());
}

test "R16-registry queued Worker and borrowed PCM facts cannot authorize retention admission" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const first = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, first); defer contracts.deinit();
    _ = try stage.abort(run.owner, first); try stage.acknowledge(run.owner, first);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expectError(error.UnknownWorkerMemory, admit(run, ticket, &contracts));
    try std.testing.expect(try run.owner.workerOneV1()); _ = try stage.poll(run.owner, ticket);
    const lease = try run.owner.acquireSound(run.owner.bankGeneration(), f.source.sound_sfx);
    try std.testing.expectError(error.UnknownPhysicalOwnership, admit(run, ticket, &contracts));
    lease.release();
    const admission = try admit(run, ticket, &contracts);
    const pcm = try run.render(1); defer a.free(pcm);
    try std.testing.expectError(error.UnknownPhysicalOwnership, registry.validate(run.owner, ticket, admission));
    try std.testing.expectEqual(@as(u64, 26), run.owner.bankGeneration().value());
}

test "R16-registry admission binds exact builds map hash policy hash and monotonic handle" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    const original = contracts.map.description.from_build_id;
    contracts.map.description.from_build_id += 1;
    try std.testing.expectError(error.BuildIdMismatch, admit(run, ticket, &contracts));
    contracts.map.description.from_build_id = original;
    contracts.map.content_hash[0] ^= 1;
    try std.testing.expectError(error.HashMismatch, admit(run, ticket, &contracts));
    contracts.map.content_hash[0] ^= 1;
    contracts.policy.description.map_hash[0] ^= 1;
    try std.testing.expectError(error.HashMismatch, admit(run, ticket, &contracts));
    contracts.policy.description.map_hash[0] ^= 1;
    const admission = try admit(run, ticket, &contracts);
    var stale = admission; stale.runtime_generation = @enumFromInt(admission.runtime_generation.value() + 1);
    try std.testing.expectError(error.StaleAdmission, registry.validate(run.owner, ticket, stale));
    stale = admission; stale.candidate.incarnation += 1;
    try std.testing.expectError(error.StaleAdmission, registry.validate(run.owner, ticket, stale));
    _ = try stage.abort(run.owner, ticket);
    try std.testing.expectError(error.StaleAdmission, registry.validate(run.owner, ticket, admission));
    try stage.acknowledge(run.owner, ticket);
    try std.testing.expectError(error.InvalidHandle, registry.validate(run.owner, ticket, admission));
    const next = try stage.begin(run.owner, run.bank.?, bytes);
    try std.testing.expect(try run.owner.workerOneV1()); _ = try stage.poll(run.owner, next);
    try std.testing.expectEqual(@as(u64, 28), (try admit(run, next, &contracts)).runtime_generation.value());
}

// This allocator is used by the actual MusicRuntime from creation. Failure is
// induced at one named production boundary, not a bank fuzz/allocation sweep.
const FailingRun = struct {
    run: *f.Run,
    fn init(allocator: std.mem.Allocator) !FailingRun {
        const control = try f.audio.ControlRuntime.create(a); errdefer a.destroy(control);
        const renderer = try a.create(f.audio.RuntimeRenderer); errdefer a.destroy(renderer);
        renderer.* = f.audio.RuntimeRenderer.init(control, 48000);
        const owner = try music.MusicRuntime.createV1(allocator, control, renderer, .{});
        const run = try a.create(f.Run);
        run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = try f.audio.RuntimeOfflineBackend.init(renderer, 256, 2) };
        return .{ .run = run };
    }
};

test "R16-registry actual initial Control activation allocation failure destroys prepared ownership" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = (try FailingRun.init(failing.allocator())).run;
    defer run.finish() catch unreachable;
    const bytes = try f.source.build(a); defer a.free(bytes);
    const baseline = failing.allocated_bytes - failing.freed_bytes;
    const ticket = try run.owner.loadBank(bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    failing.fail_index = failing.alloc_index; // Real Director allocation.
    const status = try run.owner.pollLoad(ticket);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(.out_of_memory, status.failed);
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(baseline, failing.allocated_bytes - failing.freed_bytes);
    try run.owner.acknowledgeLoad(ticket);
    try run.load();
}

test "R16-registry actual candidate Worker allocation failure returns source credit exactly once" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = (try FailingRun.init(failing.allocator())).run;
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const baseline = failing.allocated_bytes - failing.freed_bytes;
    const active = (try registry.view(run.owner)).active.?;
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    failing.fail_index = failing.alloc_index; // First real Worker allocation.
    try std.testing.expect(try run.owner.workerOneV1());
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(.out_of_memory, (try stage.poll(run.owner, ticket)).failed);
    try std.testing.expectEqual(@as(u64, 0), (try registry.entry(run.owner, active)).control_plan_leases);
    try std.testing.expectEqual(@as(usize, 1), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(baseline, failing.allocated_bytes - failing.freed_bytes);
    _ = try stage.abort(run.owner, ticket);
    try std.testing.expectEqual(baseline, failing.allocated_bytes - failing.freed_bytes);
}

test "R16-registry actual owned-map allocation failure preserves held assets and rolls back scratch" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const run = (try FailingRun.init(failing.allocator())).run;
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    const baseline = failing.allocated_bytes - failing.freed_bytes;
    failing.fail_index = failing.alloc_index + 1; // Scratch succeeds, map states fails.
    try std.testing.expectError(error.OutOfMemory, admit(run, ticket, &contracts));
    failing.fail_index = std.math.maxInt(usize);
    const view = try registry.view(run.owner);
    try std.testing.expectEqual(@as(usize, 2), view.count);
    try std.testing.expectEqual(@as(u64, 27), view.high_water);
    try std.testing.expectEqual(@as(u64, 0), view.contract_storage_bytes);
    try std.testing.expectEqual(@as(u64, 1), (try registry.entry(run.owner, view.candidate.?)).control_plan_leases);
    try std.testing.expectEqual(baseline, failing.allocated_bytes - failing.freed_bytes);
    _ = try admit(run, ticket, &contracts);
}

test "R16-registry unload returns admitted candidate contracts and initial custody through real drain" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    _ = try admit(run, ticket, &contracts);
    const view = try registry.view(run.owner);
    try std.testing.expectError(error.DrainPending, run.owner.unloadBank(run.bank.?));
    try run.pump();
    try std.testing.expectEqual(@as(usize, 0), (try registry.view(run.owner)).count);
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, view.active.?));
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, view.candidate.?));
    try std.testing.expectEqual(@as(u64, 0), (try registry.view(run.owner)).contract_storage_bytes);
}

test "R16-registry shutdown releases admitted candidate before final real owner destruction" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    _ = try admit(run, ticket, &contracts);
    const candidate = (try registry.view(run.owner)).candidate.?;
    try run.owner.shutdown();
    try std.testing.expectEqual(@as(usize, 1), (try registry.view(run.owner)).count);
    try std.testing.expectEqual(@as(u64, 0), (try registry.view(run.owner)).contract_storage_bytes);
    try std.testing.expectError(error.InvalidHandle, registry.entry(run.owner, candidate));
}

test "R16-registry validates complete actual catalogs instead of caller required-ID omissions" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const bytes = try replacement(); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var contracts = try preparedContracts(run, ticket); defer contracts.deinit();
    var caller_context = contracts.context; caller_context.required = .{};
    var desc = contracts.map.description; desc.states = &.{};
    var partial = try m.MigrationMapV1.init(a, desc, caller_context); defer partial.deinit();
    var policy = try p.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = desc.from_build_id, .to_build_id = desc.to_build_id, .map_hash = partial.content_hash, .required_capabilities = 0 }, &partial, caller_context, .{ .source = &policy_catalog, .target = &policy_catalog }, null); defer policy.deinit();
    try std.testing.expectError(error.MissingRequiredMapping, registry.admit(run.owner, ticket, &partial, &policy, profile, null));
    try std.testing.expectEqual(@as(u64, 27), (try registry.view(run.owner)).high_water);
    try std.testing.expectEqual(@as(usize, 2), (try registry.view(run.owner)).count);
}

test "R16-registry real stochastic rename rejects caller catalog lie with locatable policy diagnostic" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    const renamed = try std.mem.replaceOwned(u8, a, f.source.source, "early-calm-selector", "reload-calm-selector"); defer a.free(renamed);
    const authored = try std.mem.replaceOwned(u8, a, renamed, "candidates={first=0,count=1}", "kind=\"weighted_random\"\ncandidates={first=0,count=1}"); defer a.free(authored);
    const bytes = try f.source.buildSource(a, authored); defer a.free(bytes);
    const ticket = try stage.begin(run.owner, run.bank.?, bytes);
    var original = try preparedContracts(run, ticket); defer original.deinit();
    const renamed_id = try music.SegmentSelectorId.fromName("reload-calm-selector");
    const target_ids = [_]music.SegmentSelectorId{ renamed_id, selectors[1] };
    var context = original.context; context.target.selectors = &target_ids;
    const pairs = [_]m.SelectorMapping{ .{ .from = selectors[0], .to = renamed_id }, .{ .from = selectors[1], .to = selectors[1] } };
    var desc = original.map.description; desc.selectors = &pairs;
    var map = try m.MigrationMapV1.init(a, desc, context); defer map.deinit();
    const dishonest = [_]p.Selector{ .{ .id = renamed_id, .stochastic = false }, policy_catalog[1] };
    const actual = [_]p.Selector{ .{ .id = renamed_id, .stochastic = true }, policy_catalog[1] };
    var policy_desc = p.Description{ .from_build_id = desc.from_build_id, .to_build_id = desc.to_build_id, .map_hash = map.content_hash, .required_capabilities = 0 };
    var missing = try p.RuntimeMigrationPolicyV1.init(a, policy_desc, &map, context, .{ .source = &policy_catalog, .target = &dishonest }, null); defer missing.deinit();
    var diagnostic: p.Diagnostic = .{};
    try std.testing.expectError(error.MissingEpochPolicy, registry.admit(run.owner, ticket, &map, &missing, profile, &diagnostic));
    try std.testing.expectEqual(selectors[0], diagnostic.from);
    try std.testing.expectEqual(renamed_id, diagnostic.to);
    try std.testing.expectEqual(@as(?usize, 0), diagnostic.source_index);
    try std.testing.expectEqual(@as(?usize, 0), diagnostic.target_index);
    policy_desc.required_capabilities = 1;
    policy_desc.entries = &.{.{ .from = selectors[0], .to = renamed_id, .policy = .preserve_epoch }};
    var explicit = try p.RuntimeMigrationPolicyV1.init(a, policy_desc, &map, context, .{ .source = &policy_catalog, .target = &actual }, null); defer explicit.deinit();
    _ = try registry.admit(run.owner, ticket, &map, &explicit, profile, null);
    // Ownership admission is not selector-State transplantation or activation.
    try std.testing.expectEqual(@as(u64, 26), run.owner.bankGeneration().value());
}
