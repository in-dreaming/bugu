const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
test "bank declarations have explicit fixed-width encoding" {
    try std.testing.expectEqual(@as(usize, 12), bank.wireSize(s.Named));
    _ = bank.MusicBank;
    var bytes: [12]u8 = undefined;
    bank.encode(s.Named, .{ .id = 1234, .name = 12 }, &bytes);
    try std.testing.expectEqualDeep(s.Named{ .id = 1234, .name = 12 }, try bank.decode(s.Named, &bytes));
}
const fixture = @import("sme-bank-fixture");
test "all-table IR fixture deterministically builds and loads owned immutable generation" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    try bank.validateIR(std.testing.allocator, f.ir);
    const bytes = try bank.build(std.testing.allocator, f.ir);
    defer std.testing.allocator.free(bytes);
    const again = try bank.build(std.testing.allocator, f.ir);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
    var loaded = try bank.MusicBank.load(std.testing.allocator, bytes);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.tables.sounds.len);
    const rebuilt = try bank.build(std.testing.allocator, .{ .metadata = loaded.metadata, .tables = loaded.tables });
    defer std.testing.allocator.free(rebuilt);
    try std.testing.expectEqualSlices(u8, bytes, rebuilt);
    try loaded.checkGeneration(@enumFromInt(1));
    try std.testing.expectError(error.StaleAssetGeneration, loaded.checkGeneration(@enumFromInt(2)));
}
fn rehash(bytes: []u8) void {
    @memset(bytes[s.hash_offset..][0..32], 0);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes);
    const digest = h.finalResult();
    @memcpy(bytes[s.hash_offset..][0..32], &digest);
}
fn mutate(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    bank.encode(T, value, bytes[offset..]);
    rehash(bytes);
}
fn golden(allocator: std.mem.Allocator) ![]u8 {
    var f = try fixture.create(allocator);
    defer f.deinit();
    return bank.build(allocator, f.ir);
}
fn expectLoadError(expected: anyerror, bytes: []const u8) !void {
    try std.testing.expectError(expected, bank.MusicBank.load(std.testing.allocator, bytes));
}
test "header versions endian magic capabilities generation and integrity fail distinctly" {
    const original = try golden(std.testing.allocator);
    defer std.testing.allocator.free(original);
    const bytes = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bytes);
    bytes[0] ^= 1;
    try expectLoadError(error.InvalidBankMagic, bytes);
    @memcpy(bytes, original);
    mutate(u32, bytes, 8, 0x04030201);
    try expectLoadError(error.InvalidEndian, bytes);
    @memcpy(bytes, original);
    mutate(u16, bytes, 12, 2);
    try expectLoadError(error.InvalidBankVersion, bytes);
    @memcpy(bytes, original);
    mutate(u64, bytes, 32, s.full_capabilities | (@as(u64, 1) << 63));
    try expectLoadError(error.UnsupportedCapability, bytes);
    @memcpy(bytes, original);
    mutate(u64, bytes, 48, 0);
    try expectLoadError(error.InvalidGeneration, bytes);
    @memcpy(bytes, original);
    mutate(u32, bytes, 56, 44100);
    try expectLoadError(error.InvalidSampleRate, bytes);
    @memcpy(bytes, original);
    bytes[bytes.len - 1] ^= 1;
    try expectLoadError(error.BankHashMismatch, bytes);
    @memcpy(bytes, original);
    mutate(u16, bytes, 14, 41);
    // TASK015 intentionally supports exact minor/capability layouts only.
    try expectLoadError(error.InvalidBankVersion, bytes);
    try std.testing.expectError(error.StaleAssetGeneration, bank.MusicBank.loadNewer(std.testing.allocator, original, 1));
    try expectLoadError(error.TruncatedBank, original[0..127]);
}
test "directory overlap huge count overflow stride ordering and padding fail closed" {
    const original = try golden(std.testing.allocator);
    defer std.testing.allocator.free(original);
    const bytes = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bytes);
    mutate(u64, bytes, s.header_bytes + 8, 0);
    try expectLoadError(error.InvalidBankLayout, bytes);
    @memcpy(bytes, original);
    mutate(u64, bytes, s.header_bytes + 16, std.math.maxInt(u64));
    try expectLoadError(error.ArithmeticOverflow, bytes);
    @memcpy(bytes, original);
    mutate(u32, bytes, s.header_bytes + 4, 999);
    try expectLoadError(error.InvalidBankLayout, bytes);
    @memcpy(bytes, original);
    mutate(u16, bytes, s.header_bytes + s.directory_entry_bytes, 1);
    try expectLoadError(error.DuplicateTable, bytes);
    @memcpy(bytes, original);
    mutate(u32, bytes, s.header_bytes + 24, std.math.maxInt(u32));
    try expectLoadError(error.InvalidBankLayout, bytes);
    @memcpy(bytes, original);
    mutate(u32, bytes, 104, std.math.maxInt(u32));
    try expectLoadError(error.InvalidReference, bytes);
}
test "truncation at every byte fails without out of bounds reads" {
    const bytes = try golden(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    for (0..bytes.len) |len| try expectLoadError(error.TruncatedBank, bytes[0..len]);
}
test "every required primary table must contain a real record" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    inline for (std.meta.fields(s.Tables), 0..) |field, i| {
        const table: s.Table = @enumFromInt(i);
        if (s.mustBeNonempty(table) and f.ir.metadata.required_capabilities & s.requiredCapability(table) != 0) {
            var ir = f.ir;
            @field(ir.tables, field.name) = &.{};
            try std.testing.expectError(error.MissingRequiredTable, bank.validateIR(std.testing.allocator, ir));
        }
    }
}
test "ID collision mismatched hash UTF8 missing references and blob overlap rejected" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const sounds = @constCast(f.ir.tables.sounds);
    const original = sounds[1];
    sounds[1].key = sounds[0].key;
    try std.testing.expectError(error.IdCollision, bank.validateIR(std.testing.allocator, f.ir));
    sounds[1] = original;
    sounds[1].key.id ^= 1;
    try std.testing.expectError(error.IdCollision, bank.validateIR(std.testing.allocator, f.ir));
    sounds[1] = original;
    sounds[1].codec = s.none;
    try std.testing.expectError(error.InvalidReference, bank.validateIR(std.testing.allocator, f.ir));
    sounds[1] = original;
    const text = @constCast(f.ir.tables.string_data);
    const first = text[0];
    text[0] = 0xff;
    try std.testing.expectError(error.InvalidUtf8, bank.validateIR(std.testing.allocator, f.ir));
    text[0] = first;
    const layers = @constCast(f.ir.tables.layers);
    layers[0].sound = s.none;
    try std.testing.expectError(error.InvalidReference, bank.validateIR(std.testing.allocator, f.ir));
    layers[0].sound = 0;
    const cues = @constCast(f.ir.tables.cues);
    cues[0].frame = 961;
    try std.testing.expectError(error.InvalidReference, bank.validateIR(std.testing.allocator, f.ir));
}
test "malicious seek above sound length returns error before subtracting" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    @constCast(f.ir.tables.seeks)[0].logical_frame = std.math.maxInt(u64);
    try std.testing.expectError(error.InvalidSeekIndex, bank.validateIR(std.testing.allocator, f.ir));
}
test "decoded storage limits account all stems exact boundary emergency and overflow" {
    const limit: u64 = 16 * 1024 * 1024;
    const frames = limit / 4;
    try std.testing.expectEqual(s.Storage.resident, (try s.storageDecision(&.{.{ .frames = frames - 1, .channels = 1 }}, limit, .resident, false)).storage);
    try std.testing.expectEqual(s.Storage.resident, (try s.storageDecision(&.{.{ .frames = frames, .channels = 1 }}, limit, .resident, false)).storage);
    const forced = try s.storageDecision(&.{.{ .frames = frames + 1, .channels = 1 }}, limit, .resident, false);
    try std.testing.expectEqual(s.Storage.streaming, forced.storage);
    try std.testing.expect(forced.forced_streaming);
    try std.testing.expect((try s.storageDecision(&.{ .{ .frames = frames, .channels = 1 }, .{ .frames = 1, .channels = 1 } }, limit, .resident, false)).forced_streaming);
    try std.testing.expectError(error.ArithmeticOverflow, s.storageDecision(&.{.{ .frames = std.math.maxInt(u64), .channels = 8 }}, limit, .resident, false));
    try std.testing.expectError(error.EmergencyMustBeResident, s.storageDecision(&.{.{ .frames = frames + 1, .channels = 1 }}, limit, .resident, true));
    try std.testing.expectError(error.EmergencyMustBeResident, s.storageDecision(&.{.{ .frames = 1, .channels = 1 }}, limit, .streaming, true));
}
fn allocationRoundtrip(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var b = try bank.MusicBank.load(allocator, bytes);
    defer b.deinit();
    const rebuilt = try bank.build(allocator, .{ .metadata = b.metadata, .tables = b.tables });
    defer allocator.free(rebuilt);
}
test "every loader builder scratch and owned-table allocation failure cleans up" {
    const bytes = try golden(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationRoundtrip, .{bytes});
}
test "seeded hostile mutation corpus never panics and accepted banks roundtrip" {
    const original = try golden(std.testing.allocator);
    defer std.testing.allocator.free(original);
    const bytes = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bytes);
    var rng = std.Random.DefaultPrng.init(0x534d4503);
    for (0..256) |_| {
        @memcpy(bytes, original);
        const index = rng.random().uintLessThan(usize, bytes.len);
        bytes[index] ^= rng.random().int(u8) | 1;
        rehash(bytes);
        var loaded = bank.MusicBank.load(std.testing.allocator, bytes) catch continue;
        defer loaded.deinit();
        const rebuilt = try bank.build(std.testing.allocator, .{ .metadata = loaded.metadata, .tables = loaded.tables });
        defer std.testing.allocator.free(rebuilt);
        var again = try bank.MusicBank.load(std.testing.allocator, rebuilt);
        again.deinit();
    }
}
test "declared profile byte budget is enforced by loader before allocation" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const bytes = try bank.build(std.testing.allocator, f.ir);
    defer std.testing.allocator.free(bytes);
    const dir = s.header_bytes + @intFromEnum(s.Table.platforms) * s.directory_entry_bytes;
    const offset = try bank.decode(u64, bytes[dir + 8 ..]);
    var profile = f.ir.tables.platforms[0];
    profile.max_bank_bytes = 256;
    bank.encode(s.Platform, profile, bytes[@intCast(offset)..]);
    rehash(bytes);
    try expectLoadError(error.ResourceLimitExceeded, bytes);
}
test "media hash policy failure incomplete stream and loop corruption reject" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const sound = @constCast(f.ir.tables.sounds);
    const before = sound[1];
    sound[1].seeks.count = 0;
    try std.testing.expectError(error.InvalidStorageDecision, bank.validateIR(std.testing.allocator, f.ir));
    sound[1] = before;
    sound[1].audio_hash[0] ^= 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
    sound[1] = before;
    const q = @constCast(f.ir.tables.quality_reports);
    q[0].verdict = .fail;
    try std.testing.expectError(error.AudioQualityGateFailed, bank.validateIR(std.testing.allocator, f.ir));
    q[0].verdict = .pass;
    q[0].integrated_lufs = std.math.nan(f64);
    try std.testing.expectError(error.InvalidRecord, bank.validateIR(std.testing.allocator, f.ir));
    q[0].integrated_lufs = 0;
    const segment = @constCast(f.ir.tables.segments);
    segment[0].loop_end = 961;
    try std.testing.expectError(error.InvalidMusicGraph, bank.validateIR(std.testing.allocator, f.ir));
}
test "music loader refuses legacy TOML rather than silently upgrading" {
    var legacy: [256]u8 = @splat(' ');
    @memcpy(legacy[0..10], "[[sounds]]");
    try expectLoadError(error.InvalidBankMagic, &legacy);
    try std.testing.expect(@hasDecl(@import("bugu_audio").assets, "loadExplicit"));
}
test "TASK015 exact layout rejects additional optional and required directories" {
    const original = try golden(std.testing.allocator);
    defer std.testing.allocator.free(original);
    const debug_offset = (original.len + 32 + 7) & ~@as(usize, 7);
    const bytes = try std.testing.allocator.alloc(u8, debug_offset + 8);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0);
    const count = s.directoryCount(.{});
    const directory_end = s.header_bytes + count * s.directory_entry_bytes;
    @memcpy(bytes[0..directory_end], original[0..directory_end]);
    @memcpy(bytes[directory_end + 32 ..][0 .. original.len - directory_end], original[directory_end..]);
    mutate(u32, bytes, 20, count + 1);
    mutate(u64, bytes, 24, bytes.len);
    for (0..count) |i| {
        const d = s.header_bytes + i * s.directory_entry_bytes;
        const offset = try bank.decode(u64, original[d + 8 ..]);
        bank.encode(u64, offset + 32, bytes[d + 8 ..]);
    }
    bank.encode(u16, 0x8000, bytes[directory_end..]);
    bank.encode(u32, 1, bytes[directory_end + 4 ..]);
    bank.encode(u64, debug_offset, bytes[directory_end + 8 ..]);
    bank.encode(u64, 8, bytes[directory_end + 16 ..]);
    bank.encode(u32, 8, bytes[directory_end + 24 ..]);
    rehash(bytes);
    try expectLoadError(error.InvalidBankLayout, bytes);
    mutate(u16, bytes, directory_end + 2, 1);
    try expectLoadError(error.InvalidBankLayout, bytes);
}
test "TASK015 minor1 golden matches IR and immutable TASK003 minor0 rejects" {
    try expectLoadError(error.InvalidBankVersion, fixture.golden_bank);
    const bytes = try golden(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(u16, 1), try bank.decode(u16, bytes[14..]));
    try std.testing.expectEqual(@as(u32, 50), try bank.decode(u32, bytes[20..]));
    try std.testing.expectEqualSlices(u8, fixture.current_golden_bank, bytes);
    var current_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture.current_golden_bank, &current_hash, .{});
    var current_expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&current_expected, "803003217b01241b77b9fb12ace3cd2eb22a41659170b975ad760815ce7e803d");
    try std.testing.expectEqualSlices(u8, &current_expected, &current_hash);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture.media_report, &hash, .{});
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "f2534311ce8bef245f0a8595acd608eea01696433d6242e4136a0c0f710c8bee");
    try std.testing.expectEqualSlices(u8, &expected, &hash);
}
const MeteredAllocator = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    fn allocator(self: *MeteredAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(context));
        const ptr = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return ptr;
    }
    fn resize(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *MeteredAllocator = @ptrCast(@alignCast(context));
        if (!self.backing.rawResize(bytes, alignment, len, ret)) return false;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        return true;
    }
    fn remap(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(context));
        const ptr = self.backing.rawRemap(bytes, alignment, len, ret) orelse return null;
        self.live = self.live - bytes.len + len;
        self.peak = @max(self.peak, self.live);
        return ptr;
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *MeteredAllocator = @ptrCast(@alignCast(context));
        self.live -= bytes.len;
        self.backing.rawFree(bytes, alignment, ret);
    }
};
test "measured loader peak includes typed tables and validation scratch" {
    const bytes = try golden(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var meter = MeteredAllocator{ .backing = std.testing.allocator };
    var loaded = try bank.MusicBank.load(meter.allocator(), bytes);
    const owned_bytes = meter.live;
    try std.testing.expect(meter.peak >= owned_bytes);
    try std.testing.expect(meter.peak + bytes.len <= s.Limits.loader_peak_bytes);
    std.debug.print("bank fixture: serialized={d} owned={d} peak_allocated={d} peak_with_input={d}\n", .{ bytes.len, owned_bytes, meter.peak, meter.peak + bytes.len });
    loaded.deinit();
    try std.testing.expectEqual(@as(usize, 0), meter.live);
}
test "real stereo PCM stem conflicts with otherwise valid mono group layout" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const a = f.arena.allocator();
    // Both byte streams are real finite silence PCM. The stereo stem has twice
    // the bytes, not a mono file relabeled as stereo or guessed Opus metadata.
    const blob = try a.alloc(u8, 3840 + 7680);
    @memset(blob, 0);
    f.ir.tables.blob = blob;
    var stereo_hash: s.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(blob[3840..], &stereo_hash, .{});
    const sounds = @constCast(f.ir.tables.sounds);
    sounds[1] = .{ .key = sounds[1].key, .frames = 960, .codec = 0, .import_report = 1, .quality_report = 1, .storage = .resident, .layout = .stereo, .channels = 2, .channel_mask = 3, .blob_offset = 3840, .blob_length = 7680, .audio_hash = stereo_hash, .normalized_hash = stereo_hash };
    const imports = @constCast(f.ir.tables.import_reports);
    imports[1].source_hash = stereo_hash;
    imports[1].normalized_hash = stereo_hash;
    imports[1].channels = 2;
    imports[1].layout = .stereo;
    imports[1].channel_mask = 3;
    const quality = @constCast(f.ir.tables.quality_reports);
    // Actual scanner output replaces obsolete hand-filled quality defaults.
    const stereo_pcm = try std.testing.allocator.alloc(f32, 1920);
    defer std.testing.allocator.free(stereo_pcm);
    @memset(stereo_pcm, 0);
    quality[1] = try @import("sme-quality-record").fromReport(try @import("sme-audio-quality").scan(std.testing.allocator, .{
        .samples = stereo_pcm,
        .layout = .stereo,
        .channel_mask = 3,
        .source_hash = stereo_hash,
        .profile_hash = quality[1].profile_hash,
        .loop = .{ .start = 0, .end = 960 },
    }, .{ .require_loop = true }));
    f.ir.metadata.required_capabilities &= ~s.bit(.streaming);
    f.ir.tables.chunks = &.{};
    f.ir.tables.seeks = &.{};
    @constCast(f.ir.tables.layers)[1].segment = 0;
    f.ir.tables.segments = f.ir.tables.segments[0..1];
    const segment = @constCast(f.ir.tables.segments);
    segment[0].layers.count = 2;
    segment[0].decoded_bytes = 11520;
    f.ir.tables.cues = f.ir.tables.cues[0..2];
    @constCast(f.ir.tables.fill_steps)[0] = .{ .segment = 0, .entry = 0, .exit = 1 };
    try std.testing.expectError(error.MisalignedStems, bank.validateIR(std.testing.allocator, f.ir));
    // Positive control: the same genuine stereo asset is legal as its own group
    // with a matching bus, proving the rejection is group layout, not bad media.
    segment[0].layers = .{ .first = 1, .count = 1 };
    segment[0].decoded_bytes = 7680;
    f.ir.tables.layers = f.ir.tables.layers[1..2];
    segment[0].layers.first = 0;
    for (@constCast(f.ir.tables.buses)) |*bus| {
        bus.layout = .stereo;
        bus.channel_mask = 3;
    }
    try bank.validateIR(std.testing.allocator, f.ir);
}
test "bus parent sends and layer routing never perform implicit layout conversion" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const buses = @constCast(f.ir.tables.buses);
    buses[1].layout = .stereo;
    buses[1].channel_mask = 3;
    try std.testing.expectError(error.UnsupportedOperation, bank.validateIR(std.testing.allocator, f.ir));
    buses[1].layout = .mono;
    buses[1].channel_mask = 4;
    buses[0].layout = .stereo;
    buses[0].channel_mask = 3;
    try std.testing.expectError(error.UnsupportedOperation, bank.validateIR(std.testing.allocator, f.ir));
}
test "explicit bank dispatch preserves legacy PCM and loads compiled music" {
    const assets = @import("bugu_audio").assets;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const manifest = "[[sounds]]\nid = \"legacy\"\nsample_rate = 48000\nsource_channels = 1\nframes = 4\noffset_bytes = 0\npeak = 0\nrms = 0\n";
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "bank.toml", .data = manifest });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "bank.pcm", .data = &@as([16]u8, @splat(0)) });
    const manifest_path = try temporary.dir.realPathFileAlloc(std.testing.io, "bank.toml", std.testing.allocator);
    defer std.testing.allocator.free(manifest_path);
    const blob_path = try temporary.dir.realPathFileAlloc(std.testing.io, "bank.pcm", std.testing.allocator);
    defer std.testing.allocator.free(blob_path);
    var legacy = try assets.loadExplicit(std.testing.io, std.testing.allocator, .{ .legacy_sfx = .{ .manifest_path = manifest_path, .blob_path = blob_path } });
    defer legacy.deinit();
    try std.testing.expectEqual(@as(usize, 4), legacy.legacy_sfx.find("legacy").?.samples.len);
    var music = try assets.loadExplicit(std.testing.io, std.testing.allocator, .{ .compiled_music = fixture.current_golden_bank });
    defer music.deinit();
    try std.testing.expectEqual(@as(usize, 2), music.compiled_music.tables.sounds.len);
}
test "rate conversion report frame mapping is rational ties-to-even and bound" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const imports = @constCast(f.ir.tables.import_reports);
    const old = imports[0];
    imports[0].source_sample_rate = 44100;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
    imports[0] = old;
    @constCast(f.ir.tables.remaps)[1].target_frame = 959;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
}
test "serialized quality provenance and diagnostics cannot be silently rewritten" {
    // Numeric policy/stage cases moved to the focused quality_record_test suite;
    // this legacy bank fixture now retains real scanner-produced records.
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const reports = @constCast(f.ir.tables.quality_reports);
    const original = reports[0];
    reports[0].warnings = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
    reports[0] = original;
    reports[0].channel[0].loop.seam_delta = 0.001;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
    reports[0] = original;
    reports[0].policy.normalized_true_peak_maximum_dbtp = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateIR(std.testing.allocator, f.ir));
    reports[0] = original;
    reports[0].completed_measurements = 0;
    try std.testing.expectError(error.MissingRequiredPass, bank.validateIR(std.testing.allocator, f.ir));
}
test "orphan flat instructions and grids cannot hide invalid cross references" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const instructions = try f.arena.allocator().alloc(s.Instruction, 3);
    @memcpy(instructions[0..2], f.ir.tables.instructions);
    instructions[2] = .{ .op = .load_state, .reference = s.none };
    f.ir.tables.instructions = instructions;
    try std.testing.expectError(error.InvalidMusicGraph, bank.build(std.testing.allocator, f.ir));
    instructions[2] = .{};
    const beats = try f.arena.allocator().alloc(s.Grid, 2);
    beats[0] = f.ir.tables.beats[0];
    beats[1] = .{ .span = s.none };
    f.ir.tables.beats = beats;
    try std.testing.expectError(error.InvalidReference, bank.build(std.testing.allocator, f.ir));
    f.ir.tables.beats = beats[0..1];
    f.ir.tables.bars = beats;
    try std.testing.expectError(error.InvalidReference, bank.build(std.testing.allocator, f.ir));
}
test "capability declarations cannot be downgraded below populated domain tables" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    f.ir.metadata.required_capabilities = s.bit(.core) | s.bit(.streaming);
    try std.testing.expectError(error.InvalidCapabilityDeclaration, bank.build(std.testing.allocator, f.ir));
    const bytes = try std.testing.allocator.dupe(u8, fixture.current_golden_bank);
    defer std.testing.allocator.free(bytes);
    mutate(u64, bytes, 32, f.ir.metadata.required_capabilities);
    try expectLoadError(error.InvalidCapabilityDeclaration, bytes);
}
test "overlap is rejected before content hashing and orphan chunks cannot multiply hashing" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const sounds = @constCast(f.ir.tables.sounds);
    const before = sounds[1];
    sounds[1].blob_offset = 0; // Deliberately wrong hash too: overlap must win first.
    try std.testing.expectError(error.InvalidBankLayout, bank.build(std.testing.allocator, f.ir));
    sounds[1] = before;
    const chunks = try f.arena.allocator().alloc(s.Chunk, 2);
    chunks[0] = f.ir.tables.chunks[0];
    chunks[1] = chunks[0];
    f.ir.tables.chunks = chunks;
    try std.testing.expectError(error.InvalidReference, bank.build(std.testing.allocator, f.ir));
}
test "stereo data and stereo buses require explicit multichannel capability" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    f.ir.metadata.required_capabilities &= ~s.bit(.multichannel);
    @constCast(f.ir.tables.sounds)[0].channels = 2;
    try std.testing.expectError(error.InvalidCapabilityDeclaration, bank.validateIR(std.testing.allocator, f.ir));
    @constCast(f.ir.tables.sounds)[0].channels = 1;
    @constCast(f.ir.tables.buses)[0].channel_mask = 3;
    try std.testing.expectError(error.InvalidCapabilityDeclaration, bank.validateIR(std.testing.allocator, f.ir));
}
test "loader rejects malformed auxiliary records outside all owner ranges" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const instructions = try f.arena.allocator().alloc(s.Instruction, 3);
    @memcpy(instructions[0..2], f.ir.tables.instructions);
    instructions[2] = .{};
    f.ir.tables.instructions = instructions;
    const grids = try f.arena.allocator().alloc(s.Grid, 2);
    grids[0] = .{};
    grids[1] = .{};
    f.ir.tables.beats = grids;
    f.ir.tables.bars = grids;
    const original = try bank.build(std.testing.allocator, f.ir);
    defer std.testing.allocator.free(original);
    const bytes = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bytes);
    const instruction_dir = s.header_bytes + @intFromEnum(s.Table.instructions) * s.directory_entry_bytes;
    const instruction_offset = try bank.decode(u64, bytes[instruction_dir + 8 ..]);
    bank.encode(s.Instruction, .{ .op = .load_state, .reference = s.none }, bytes[@as(usize, @intCast(instruction_offset)) + 2 * bank.wireSize(s.Instruction) ..]);
    rehash(bytes);
    try expectLoadError(error.InvalidMusicGraph, bytes);
    inline for (.{ s.Table.beats, s.Table.bars }) |table| {
        @memcpy(bytes, original);
        const d = s.header_bytes + @intFromEnum(table) * s.directory_entry_bytes;
        const offset = try bank.decode(u64, bytes[d + 8 ..]);
        bank.encode(s.Grid, .{ .span = s.none }, bytes[@as(usize, @intCast(offset)) + bank.wireSize(s.Grid) ..]);
        rehash(bytes);
        try expectLoadError(error.InvalidReference, bytes);
    }
}
test "string range aliasing cannot amplify repeated UTF8 scans" {
    var f = try fixture.create(std.testing.allocator);
    defer f.deinit();
    const strings = @constCast(f.ir.tables.strings);
    strings[strings.len - 1] = strings[0];
    try std.testing.expectError(error.InvalidBankLayout, bank.build(std.testing.allocator, f.ir));
}
