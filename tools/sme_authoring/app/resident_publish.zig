//! Owned author-side catalogs for the bounded same-ID resident reload consumer.
//! Runtime owns actual generations, migration admission and Render activation.
const std = @import("std");
const bank = @import("sme-bank");
const runtime = @import("sme-author-preview-v1");
const music = runtime.music;
const reload = music.ResidentReloadV1;
pub const Identity = @import("offline_preview.zig").Identity;
pub const record_capacity = 4; // Active, two retained histories, one candidate.
pub const host_byte_limit: u64 = 256 * 1024 * 1024;
pub const Record = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    loaded: bank.MusicBank,
    identity: Identity,
    generation: ?u64 = null,
    provider_v2: ?*music.BankSourceProviderV2 = null,
    pub fn create(a: std.mem.Allocator, bytes: []const u8, identity: Identity) !*Record {
        if (bytes.len == 0 or bytes.len > host_byte_limit) return error.ResourceLimitExceeded;
        const owned = try a.dupe(u8, bytes);
        errdefer a.free(owned);
        var loaded = try bank.MusicBank.load(a, owned);
        errdefer loaded.deinit();
        const self = try a.create(Record);
        self.* = .{ .allocator = a, .bytes = owned, .loaded = loaded, .identity = identity };
        return self;
    }
    pub fn destroy(self: *Record) void {
        // A runtime-borrowed provider must cross its fallible release frontier
        // before ordinary immutable-catalog disposal can occur.
        std.debug.assert(self.provider_v2 == null);
        const a = self.allocator;
        self.loaded.deinit();
        a.free(self.bytes);
        a.destroy(self);
    }
    pub fn requireResident(self: *const Record) !void {
        for (self.loaded.tables.sounds) |sound| if (sound.storage != .resident) return error.UnsupportedResidentPublish;
        if (self.loaded.bus_graph != null) return error.UnsupportedResidentPublish;
    }
    pub fn requireMode(self: *const Record, mode: runtime.SourceMode) !void {
        if (mode == .legacy_v1) return self.requireResident();
        if (self.loaded.bus_graph != null or self.loaded.tables.sounds.len == 0) return error.UnsupportedStreamPublish;
        for (self.loaded.tables.sounds) |sound| if (sound.storage != .streaming) return error.UnsupportedStreamPublish;
    }
    pub fn releaseProviderV2(self: *Record, released: *runtime.ProviderReleaseV2) !void {
        try released.release(&self.provider_v2);
    }
    pub fn storageBytes(self: *const Record) !u64 {
        return self.storageBytesForMode(.legacy_v1);
    }
    pub fn storageBytesForMode(self: *const Record, mode: runtime.SourceMode) !u64 {
        try self.requireMode(mode); // No unaccounted optional graph storage.
        var total = try std.math.add(u64, @sizeOf(Record), self.bytes.len);
        inline for (std.meta.fields(bank.schema.Tables)) |field| {
            const values = @field(self.loaded.tables, field.name);
            total = try std.math.add(u64, total, try std.math.mul(u64, values.len, @sizeOf(std.meta.Child(@TypeOf(values)))));
        }
        if (self.provider_v2) |provider| total = try std.math.add(u64, total, try provider.retainedBytes());
        return total;
    }
};
pub fn buildId(hash: [32]u8) u64 {
    return std.mem.readInt(u64, hash[0..8], .little) | 1;
}
const capacity = reload.migration.max_entries_per_category;
const Inventory = struct {
    states: [capacity]music.MusicStateId = undefined,
    segments: [capacity]music.SegmentId = undefined,
    selectors: [capacity]music.SegmentSelectorId = undefined,
    kinds: [capacity]reload.epoch_policy.Selector = undefined,
    value: reload.migration.Inventory = .{},
    fn init(self: *Inventory, value: *const bank.MusicBank) !void {
        const tables = value.tables;
        if (tables.states.len > capacity or tables.segments.len > capacity or tables.selectors.len > capacity) return error.ResourceLimitExceeded;
        for (tables.states, 0..) |row, i| self.states[i] = @enumFromInt(row.key.id);
        for (tables.segments, 0..) |row, i| self.segments[i] = @enumFromInt(row.key.id);
        for (tables.selectors, 0..) |row, i| {
            self.selectors[i] = @enumFromInt(row.key.id);
            self.kinds[i] = .{ .id = self.selectors[i], .stochastic = switch (row.kind) {
                .weighted_random, .shuffle, .no_repeat => true,
                else => false,
            } };
        }
        self.value = .{ .states = self.states[0..tables.states.len], .segments = self.segments[0..tables.segments.len], .selectors = self.selectors[0..tables.selectors.len] };
    }
};
const Scratch = struct {
    source: Inventory = .{},
    target: Inventory = .{},
    states: [capacity]reload.migration.StateMapping = undefined,
    segments: [capacity]reload.migration.SegmentMapping = undefined,
    selectors: [capacity]reload.migration.SelectorMapping = undefined,
};
pub const Maps = struct {
    map: reload.migration.MigrationMapV1,
    rules: reload.epoch_policy.RuntimeMigrationPolicyV1,
    pub fn init(a: std.mem.Allocator, old: *const Record, fresh: *const Record) !Maps {
        return initForMode(a, old, fresh, .legacy_v1);
    }
    pub fn initForMode(a: std.mem.Allocator, old: *const Record, fresh: *const Record, mode: runtime.SourceMode) !Maps {
        try old.requireMode(mode);
        try fresh.requireMode(mode);
        const scratch = try a.create(Scratch);
        defer a.destroy(scratch);
        scratch.* = .{};
        try scratch.source.init(&old.loaded);
        try scratch.target.init(&fresh.loaded);
        inline for (.{ "states", "segments", "selectors" }) |field| {
            const source = @field(scratch.source.value, field);
            const target = @field(scratch.target.value, field);
            if (source.len != target.len) return error.UnsupportedResidentPublish;
            for (source, 0..) |id, i| {
                for (target) |other| {
                    if (id == other) break;
                } else return error.UnsupportedResidentPublish;
                @field(scratch, field)[i] = .{ .from = id, .to = id };
            }
        }
        const context: reload.migration.ValidationContext = .{ .from_build_id = buildId(old.loaded.content_hash), .to_build_id = buildId(fresh.loaded.content_hash), .source = scratch.source.value, .target = scratch.target.value, .required = scratch.source.value };
        var map = try reload.migration.MigrationMapV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .required_capabilities = 15, .history_policy = .remap_exact, .states = scratch.states[0..old.loaded.tables.states.len], .segments = scratch.segments[0..old.loaded.tables.segments.len], .selectors = scratch.selectors[0..old.loaded.tables.selectors.len] }, context);
        errdefer map.deinit();
        const rules = try reload.epoch_policy.RuntimeMigrationPolicyV1.init(a, .{ .from_build_id = context.from_build_id, .to_build_id = context.to_build_id, .map_hash = map.content_hash, .required_capabilities = 0 }, &map, context, .{ .source = scratch.source.kinds[0..old.loaded.tables.selectors.len], .target = scratch.target.kinds[0..fresh.loaded.tables.selectors.len] }, null);
        return .{ .map = map, .rules = rules };
    }
    pub fn deinit(self: *Maps) void {
        self.map.deinit();
        self.rules.deinit();
    }
};
