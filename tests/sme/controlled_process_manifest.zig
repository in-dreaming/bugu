//! Private, fixed-size recording manifest for the controlled-overlap fixture.
//! This binds original process observations to copied files, not replay success,
//! source authenticity, public admission, or independent concurrent capture.
//! The default API remains v1 post-load; Lifecycle is an explicit v2 opt-in
//! for the actual successful loaded lifecycle dispatcher, never empty cleanup.
//! The fixture must separately validate compact headers, bank identities, actual
//! file lengths and hashes, and literal replay emissions. No allocation or I/O.
const std = @import("std");
const C = @import("controlled_packet.zig");
const CS = @import("controlled_comparison.zig");
pub const codec = C.codec;

pub const publication_enabled = false;
pub const file_limit: u64 = 512 * 1024 * 1024;
pub const bank_limit: u64 = 32 * 1024 * 1024;
pub const completion_allowance: u64 = 8 * 1024;

/// SHA256 of concatenated actual interleaved sample f32 bits, each encoded as
/// u32 little-endian, with no framing. Counts are stereo frames, not samples.
pub const pcm_digest_v1: u16 = 1;
/// SHA256 of u32LE encoded byte length followed by trace.codec v2 Input bytes,
/// repeated in actual drain order, without an overall count or other framing.
pub const input_digest_v1: u16 = 1;
/// SHA256 of u32LE encoded byte length followed by trace.codec v2 ScheduleEntry
/// bytes, repeated in actual drain order, without an overall count or framing.
pub const schedule_digest_v1: u16 = 1;

const PostLoadScope = enum(u8) {
    // Same-build serially interleaved post-load Play/Stop; nested Render256 at
    // captured after_scan cuts. No independent concurrent Host claim.
    controlled_post_load = 1,
};

/// Whole-file identity, including that file's own header and terminal bytes.
pub const Blob = struct {
    bytes: u64,
    sha256: [32]u8,
};

const LifecycleScope = enum(u8) {
    // Same controlled playback, with actual constructor/load and complete
    // cleanup, join, and provider release. Not independent concurrent Hosts.
    controlled_lifecycle = 2,
};
const FormatScope = enum { post_load, lifecycle };
const PostLoad = ManifestFor(.post_load);
/// Explicit opt-in for the successful loaded full controlled lifecycle.
/// Decoding this claim is not evidence that native lifecycle actions ran.
/// Failed-load and never-started cleanup remain separate actual fixture gates.
pub const Lifecycle = ManifestFor(.lifecycle);
pub const Manifest = PostLoad.Manifest;
pub const Scope = PostLoad.Scope;
pub const marker = PostLoad.marker;
pub const format_version = PostLoad.format_version;
pub const manifest_bytes = PostLoad.manifest_bytes;
pub const encode = PostLoad.encode;
pub const decode = PostLoad.decode;
pub const validate = PostLoad.validate;
pub const aggregateBytes = PostLoad.aggregateBytes;

const shared_codec = codec;
const shared_Blob = Blob;
const shared_publication_enabled = publication_enabled;
const shared_file_limit = file_limit;
const shared_bank_limit = bank_limit;
const shared_completion_allowance = completion_allowance;
const shared_pcm_digest_v1 = pcm_digest_v1;
const shared_input_digest_v1 = input_digest_v1;
const shared_schedule_digest_v1 = schedule_digest_v1;

/// One canonical layout, codec, budget, identity, and proof implementation.
/// Scope selection is compile time only; neither reader auto-detects the other.
fn ManifestFor(comptime format: FormatScope) type {
    const P = if (format == .post_load) C else C.Lifecycle;
    const S = if (format == .post_load) CS else CS.Lifecycle;
    const selected_marker: [8]u8 = if (format == .post_load) "SMECRM01".* else "SMECRM02".*;
    const selected_version: u16 = if (format == .post_load) 1 else 2;
    const ScopedScope = if (format == .post_load) PostLoadScope else LifecycleScope;
    const selected_scope: ScopedScope = if (format == .post_load) .controlled_post_load else .controlled_lifecycle;
    const full_lifecycle = format == .lifecycle;
    return struct {
        pub const Manifest = ScopedManifest;
        pub const Scope = ScopedScope;
        pub const marker = selected_marker;
        pub const format_version = selected_version;
        pub const manifest_bytes = scoped_manifest_bytes;
        pub const encode = scopedEncode;
        pub const decode = scopedDecode;
        pub const validate = scopedValidate;
        pub const aggregateBytes = scopedAggregateBytes;
        pub const codec = shared_codec;
        pub const Blob = shared_Blob;
        pub const publication_enabled = shared_publication_enabled;
        pub const file_limit = shared_file_limit;
        pub const bank_limit = shared_bank_limit;
        pub const completion_allowance = shared_completion_allowance;
        pub const pcm_digest_v1 = shared_pcm_digest_v1;
        pub const input_digest_v1 = shared_input_digest_v1;
        pub const schedule_digest_v1 = shared_schedule_digest_v1;

        /// Field declaration order and explicit integer widths are the wire format.
        /// Operation count includes the original top-level operations; their literal
        /// summaries and complete reference emissions live in the comparison blob.
        const ScopedManifest = struct {
            magic: [8]u8 = selected_marker,
            version: u16 = selected_version,
            test_only: bool = true,
            publication_enabled: bool = false,
            scope: ScopedScope = selected_scope,
            independent_concurrent_host: bool = false,
            full_lifecycle_captured: bool = full_lifecycle,
            public_replay_command: bool = false,
            recording_only: bool = true,
            original_pid: u64,
            /// SHA256 of all selected-scope P.header_bytes, including the header's own trailing hash.
            compact_header_sha256: [32]u8,
            executable_sha256: [32]u8,
            compiled_bank: shared_Blob,
            compact: shared_Blob,
            control: shared_Blob,
            comparison: shared_Blob,
            operations: u64,
            pcm_frames: u64,
            input_count: u64,
            schedule_count: u64,
            pcm_digest_version: u16 = shared_pcm_digest_v1,
            input_digest_version: u16 = shared_input_digest_v1,
            schedule_digest_version: u16 = shared_schedule_digest_v1,
            pcm_sha256: [32]u8,
            input_sha256: [32]u8,
            schedule_sha256: [32]u8,
            two_cut_mode: bool,
            cuts: u64,
            multi_frame_ticks: u64,
            first_multi_tick: u64,
            accepted_first: u64,
            accepted_last: u64,
        };

        const scoped_manifest_bytes = shared_codec.maxSize(ScopedManifest) + 32;
        comptime {
            @setEvalBranchQuota(50_000);
            if (scoped_manifest_bytes != 456) @compileError("controlled recording manifest layout changed");
        }

        fn nonzero(digest: [32]u8) bool {
            return !std.mem.allEqual(u8, &digest, 0);
        }

        fn validateBlob(blob: shared_Blob, maximum: u64) !void {
            if (blob.bytes == 0 or blob.bytes > maximum) return error.ProcessManifestBudget;
            if (!nonzero(blob.sha256)) return error.ProcessManifestIdentity;
        }

        /// Checked aggregate reservation, including this manifest and the maximum
        /// subsequent completion file. This is a budget, not observed completion size.
        fn scopedAggregateBytes(manifest: ScopedManifest) !u64 {
            var remaining: u64 = shared_file_limit;
            const parts = [_]u64{
                scoped_manifest_bytes,
                shared_completion_allowance,
                manifest.compiled_bank.bytes,
                manifest.compact.bytes,
                manifest.control.bytes,
                manifest.comparison.bytes,
            };
            for (parts) |part| {
                if (part > remaining) return error.ProcessManifestBudget;
                remaining -= part;
            }
            return shared_file_limit - remaining;
        }

        fn scopedValidate(manifest: ScopedManifest) !void {
            if (!std.mem.eql(u8, &manifest.magic, &selected_marker) or manifest.version != selected_version or
                !manifest.test_only or manifest.publication_enabled or manifest.scope != selected_scope or
                manifest.independent_concurrent_host or manifest.full_lifecycle_captured != full_lifecycle or
                manifest.public_replay_command or !manifest.recording_only or
                manifest.pcm_digest_version != shared_pcm_digest_v1 or
                manifest.input_digest_version != shared_input_digest_v1 or
                manifest.schedule_digest_version != shared_schedule_digest_v1)
                return error.ProcessManifestUnsupported;

            if (manifest.original_pid == 0 or !nonzero(manifest.compact_header_sha256) or
                !nonzero(manifest.executable_sha256) or !nonzero(manifest.pcm_sha256) or
                !nonzero(manifest.input_sha256) or !nonzero(manifest.schedule_sha256))
                return error.ProcessManifestIdentity;

            try validateBlob(manifest.compiled_bank, shared_bank_limit);
            try validateBlob(manifest.compact, P.file_limit);
            try validateBlob(manifest.control, shared_file_limit);
            try validateBlob(manifest.comparison, S.file_limit);
            _ = try scopedAggregateBytes(manifest);

            if (manifest.compact.bytes < P.header_bytes or manifest.comparison.bytes < S.minimum_block or
                manifest.operations == 0 or manifest.operations > P.max_calls or
                manifest.operations > manifest.comparison.bytes / S.minimum_block or
                manifest.pcm_frames == 0 or manifest.pcm_frames % 256 != 0 or
                manifest.pcm_frames > manifest.comparison.bytes / (2 * @sizeOf(u32)) or
                manifest.input_count == 0 or manifest.input_count > S.max_appends or
                manifest.schedule_count == 0 or manifest.schedule_count > S.max_appends - manifest.input_count)
                return error.ProcessManifestCounts;

            if (manifest.cuts == 0 or manifest.cuts > manifest.operations * 2 or
                manifest.multi_frame_ticks > manifest.operations)
                return error.ProcessManifestProof;
            if (manifest.multi_frame_ticks == 0) {
                if (manifest.two_cut_mode or manifest.first_multi_tick != 0 or
                    manifest.accepted_first != 0 or manifest.accepted_last != 0)
                    return error.ProcessManifestProof;
            } else {
                if (manifest.first_multi_tick == 0 or manifest.accepted_last < manifest.accepted_first or
                    manifest.accepted_last - manifest.accepted_first < 256)
                    return error.ProcessManifestProof;
            }
            if (manifest.two_cut_mode and manifest.cuts < 2) return error.ProcessManifestProof;
        }

        fn scopedEncode(manifest: ScopedManifest, out: *[scoped_manifest_bytes]u8) !void {
            try scopedValidate(manifest);
            var encoder: shared_codec.Encoder = .{ .bytes = out[0 .. scoped_manifest_bytes - 32] };
            try encoder.put(manifest);
            if (encoder.offset != scoped_manifest_bytes - 32) return error.ProcessManifestNoncanonical;
            @memcpy(out[scoped_manifest_bytes - 32 ..], &P.hash(out[0 .. scoped_manifest_bytes - 32]));
        }

        fn scopedDecode(bytes: []const u8) !ScopedManifest {
            if (bytes.len != scoped_manifest_bytes) return error.ProcessManifestLength;
            if (!std.mem.eql(u8, bytes[scoped_manifest_bytes - 32 ..], &P.hash(bytes[0 .. scoped_manifest_bytes - 32])))
                return error.ProcessManifestHash;
            var decoder: shared_codec.Decoder = .{ .bytes = bytes[0 .. scoped_manifest_bytes - 32] };
            const manifest = try decoder.get(ScopedManifest);
            try decoder.finish();
            try scopedValidate(manifest);
            return manifest;
        }
    };
}

fn sample() Manifest {
    return .{
        .original_pid = 123,
        .compact_header_sha256 = @splat(1),
        .executable_sha256 = @splat(2),
        .compiled_bank = .{ .bytes = 4096, .sha256 = @splat(3) },
        .compact = .{ .bytes = 2048, .sha256 = @splat(4) },
        .control = .{ .bytes = 1024, .sha256 = @splat(5) },
        .comparison = .{ .bytes = 512 * 1024, .sha256 = @splat(6) },
        .operations = 100,
        .pcm_frames = 32768,
        .input_count = 100,
        .schedule_count = 100,
        .pcm_sha256 = @splat(7),
        .input_sha256 = @splat(8),
        .schedule_sha256 = @splat(9),
        .two_cut_mode = true,
        .cuts = 3,
        .multi_frame_ticks = 1,
        .first_multi_tick = 12,
        .accepted_first = 256,
        .accepted_last = 512,
    };
}

// Test-only construction of invalid but correctly checksummed wire values.
fn unchecked(manifest: Manifest, out: *[manifest_bytes]u8) !void {
    var encoder: codec.Encoder = .{ .bytes = out[0 .. manifest_bytes - 32] };
    try encoder.put(manifest);
    rehash(out);
}

fn rehash(bytes: *[manifest_bytes]u8) void {
    @memcpy(bytes[manifest_bytes - 32 ..], &C.hash(bytes[0 .. manifest_bytes - 32]));
}

test "controlled process manifest canonical fixed-size roundtrip" {
    const expected = sample();
    var bytes: [manifest_bytes]u8 = undefined;
    try encode(expected, &bytes);
    const actual = try decode(&bytes);
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqual(@as(usize, 456), bytes.len);
    try std.testing.expectEqualSlices(u8, &marker, bytes[0..8]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[8..10], .little));
    try std.testing.expectEqual(@as(u64, 123), std.mem.readInt(u64, bytes[17..25], .little));
    var again: [manifest_bytes]u8 = undefined;
    try encode(actual, &again);
    try std.testing.expectEqualSlices(u8, &bytes, &again);
    try std.testing.expectEqual(@as(u64, manifest_bytes + completion_allowance + 4096 + 2048 + 1024 + 512 * 1024), try aggregateBytes(actual));
}

test "controlled process manifest checked aggregate and per-file bounds" {
    var manifest = sample();
    manifest.compiled_bank.bytes = bank_limit;
    manifest.comparison.bytes = file_limit - manifest_bytes - completion_allowance -
        manifest.compiled_bank.bytes - manifest.compact.bytes - manifest.control.bytes;
    try validate(manifest);
    try std.testing.expectEqual(file_limit, try aggregateBytes(manifest));
    manifest.comparison.bytes += 1;
    try std.testing.expectError(error.ProcessManifestBudget, validate(manifest));
    manifest = sample();
    manifest.compiled_bank.bytes = bank_limit + 1;
    try std.testing.expectError(error.ProcessManifestBudget, validate(manifest));
    manifest = sample();
    manifest.comparison.bytes = CS.file_limit + 1;
    try std.testing.expectError(error.ProcessManifestBudget, validate(manifest));
    manifest = sample();
    manifest.control.bytes = std.math.maxInt(u64);
    try std.testing.expectError(error.ProcessManifestBudget, aggregateBytes(manifest));
    try std.testing.expectError(error.ProcessManifestBudget, validate(manifest));
    manifest = sample();
    manifest.compact.bytes = 0;
    try std.testing.expectError(error.ProcessManifestBudget, validate(manifest));
}

test "controlled process manifest rejects old versions markers and scope claims" {
    var bytes: [manifest_bytes]u8 = undefined;
    var manifest = sample();
    manifest.version = 0;
    try unchecked(manifest, &bytes);
    try std.testing.expectError(error.ProcessManifestUnsupported, decode(&bytes));
    manifest = sample();
    manifest.magic = "SMECRM00".*;
    try unchecked(manifest, &bytes);
    try std.testing.expectError(error.ProcessManifestUnsupported, decode(&bytes));
    inline for (.{ "pcm_digest_version", "input_digest_version", "schedule_digest_version" }) |field| {
        manifest = sample();
        @field(manifest, field) = 0;
        try unchecked(manifest, &bytes);
        try std.testing.expectError(error.ProcessManifestUnsupported, decode(&bytes));
    }
    inline for (.{ "test_only", "publication_enabled", "independent_concurrent_host", "full_lifecycle_captured", "public_replay_command", "recording_only" }) |field| {
        manifest = sample();
        @field(manifest, field) = !@field(manifest, field);
        try unchecked(manifest, &bytes);
        try std.testing.expectError(error.ProcessManifestUnsupported, decode(&bytes));
    }
}

test "controlled process manifest rejects malformed and tampered bytes" {
    var bytes: [manifest_bytes]u8 = undefined;
    try encode(sample(), &bytes);
    try std.testing.expectError(error.ProcessManifestLength, decode(bytes[0 .. bytes.len - 1]));
    var extended: [manifest_bytes + 1]u8 = undefined;
    @memcpy(extended[0..manifest_bytes], &bytes);
    extended[manifest_bytes] = 0;
    try std.testing.expectError(error.ProcessManifestLength, decode(&extended));
    bytes[25] ^= 1;
    try std.testing.expectError(error.ProcessManifestHash, decode(&bytes));
    try encode(sample(), &bytes);
    bytes[manifest_bytes - 1] ^= 1;
    try std.testing.expectError(error.ProcessManifestHash, decode(&bytes));
    try encode(sample(), &bytes);
    bytes[10] = 2; // Canonical booleans are exclusively 0 or 1.
    rehash(&bytes);
    try std.testing.expectError(error.InvalidBoolean, decode(&bytes));
    try encode(sample(), &bytes);
    bytes[12] = 0; // Scope has an explicit code of 1, never native ordinals.
    rehash(&bytes);
    try std.testing.expectError(error.InvalidEnum, decode(&bytes));
}

test "controlled process manifest rejects absent identity and inconsistent counts" {
    var manifest = sample();
    manifest.original_pid = 0;
    try std.testing.expectError(error.ProcessManifestIdentity, validate(manifest));
    inline for (.{ "compact_header_sha256", "executable_sha256", "pcm_sha256", "input_sha256", "schedule_sha256" }) |field| {
        manifest = sample();
        @field(manifest, field) = @splat(0);
        try std.testing.expectError(error.ProcessManifestIdentity, validate(manifest));
    }
    inline for (.{ "compiled_bank", "compact", "control", "comparison" }) |field| {
        manifest = sample();
        @field(manifest, field).sha256 = @splat(0);
        try std.testing.expectError(error.ProcessManifestIdentity, validate(manifest));
    }
    inline for (.{ "operations", "pcm_frames", "input_count", "schedule_count" }) |field| {
        manifest = sample();
        @field(manifest, field) = 0;
        try std.testing.expectError(error.ProcessManifestCounts, validate(manifest));
    }
    manifest = sample();
    manifest.input_count = std.math.maxInt(u64);
    try std.testing.expectError(error.ProcessManifestCounts, validate(manifest));
    manifest = sample();
    manifest.multi_frame_ticks = 0;
    try std.testing.expectError(error.ProcessManifestProof, validate(manifest));
    manifest = sample();
    manifest.accepted_first = std.math.maxInt(u64);
    manifest.accepted_last = std.math.maxInt(u64);
    try std.testing.expectError(error.ProcessManifestProof, validate(manifest));
    manifest = sample();
    manifest.two_cut_mode = false;
    manifest.multi_frame_ticks = 0;
    manifest.first_multi_tick = 0;
    manifest.accepted_first = 0;
    manifest.accepted_last = 0;
    try validate(manifest);
}

fn lifecycleSample() Lifecycle.Manifest {
    return .{
        .original_pid = 123,
        .compact_header_sha256 = @splat(1),
        .executable_sha256 = @splat(2),
        .compiled_bank = .{ .bytes = 4096, .sha256 = @splat(3) },
        .compact = .{ .bytes = 2048, .sha256 = @splat(4) },
        .control = .{ .bytes = 1024, .sha256 = @splat(5) },
        .comparison = .{ .bytes = 512 * 1024, .sha256 = @splat(6) },
        .operations = 100,
        .pcm_frames = 32768,
        .input_count = 100,
        .schedule_count = 100,
        .pcm_sha256 = @splat(7),
        .input_sha256 = @splat(8),
        .schedule_sha256 = @splat(9),
        .two_cut_mode = true,
        .cuts = 3,
        .multi_frame_ticks = 1,
        .first_multi_tick = 12,
        .accepted_first = 256,
        .accepted_last = 512,
    };
}

test "controlled lifecycle manifest explicit v2 canonical fixed-size framing" {
    const expected = lifecycleSample();
    var bytes: [Lifecycle.manifest_bytes]u8 = undefined;
    try Lifecycle.encode(expected, &bytes);
    try std.testing.expectEqualDeep(expected, try Lifecycle.decode(&bytes));
    try std.testing.expectEqual(@as(usize, 456), bytes.len);
    try std.testing.expectEqualSlices(u8, "SMECRM02\x02\x00\x01\x00\x02\x00\x01\x00\x01", bytes[0..17]);
    try std.testing.expectEqual(@as(u64, 123), std.mem.readInt(u64, bytes[17..25], .little));
    var v1: [manifest_bytes]u8 = undefined;
    try encode(sample(), &v1);
    // Only scope prefix and its covering trailing hash differ from v1.
    try std.testing.expectEqualSlices(u8, v1[17 .. manifest_bytes - 32], bytes[17 .. Lifecycle.manifest_bytes - 32]);
    try std.testing.expectEqual(try aggregateBytes(sample()), try Lifecycle.aggregateBytes(expected));
    var again: [Lifecycle.manifest_bytes]u8 = undefined;
    try Lifecycle.encode(try Lifecycle.decode(&bytes), &again);
    try std.testing.expectEqualSlices(u8, &bytes, &again);
}

test "controlled process manifest readers reject the other explicit scope" {
    var bytes: [manifest_bytes]u8 = undefined;
    try Lifecycle.encode(lifecycleSample(), &bytes);
    // Explicit enum codes fail before later header/claim validation.
    try std.testing.expectError(error.InvalidEnum, decode(&bytes));
    try encode(sample(), &bytes);
    try std.testing.expectError(error.InvalidEnum, Lifecycle.decode(&bytes));

    inline for (.{ @as(u8, 0), @as(u8, 1), @as(u8, 3), @as(u8, 255) }) |scope| {
        try Lifecycle.encode(lifecycleSample(), &bytes);
        bytes[12] = scope;
        rehash(&bytes);
        try std.testing.expectError(error.InvalidEnum, Lifecycle.decode(&bytes));
    }
    // Changing just the enum cannot turn a v1 manifest into a v2 manifest.
    try encode(sample(), &bytes);
    bytes[12] = 2;
    rehash(&bytes);
    try std.testing.expectError(error.ProcessManifestUnsupported, Lifecycle.decode(&bytes));
    try Lifecycle.encode(lifecycleSample(), &bytes);
    bytes[12] = 1;
    rehash(&bytes);
    try std.testing.expectError(error.ProcessManifestUnsupported, decode(&bytes));
}

test "controlled lifecycle manifest rejects wrong versions markers and claims" {
    var bytes: [Lifecycle.manifest_bytes]u8 = undefined;
    // All mutations retain exact length and a correct covering SHA256.
    inline for (.{ @as(usize, 7), @as(usize, 8), @as(usize, 10), @as(usize, 11), @as(usize, 13), @as(usize, 14), @as(usize, 15), @as(usize, 16) }) |offset| {
        try Lifecycle.encode(lifecycleSample(), &bytes);
        bytes[offset] ^= 1;
        rehash(&bytes);
        try std.testing.expectError(error.ProcessManifestUnsupported, Lifecycle.decode(&bytes));
    }
    try Lifecycle.encode(lifecycleSample(), &bytes);
    bytes[14] = 2;
    rehash(&bytes);
    try std.testing.expectError(error.InvalidBoolean, Lifecycle.decode(&bytes));
    var manifest = lifecycleSample();
    manifest.full_lifecycle_captured = false;
    try std.testing.expectError(error.ProcessManifestUnsupported, Lifecycle.validate(manifest));
    try std.testing.expectError(error.ProcessManifestUnsupported, Lifecycle.encode(manifest, &bytes));
}

test "controlled lifecycle manifest retains nonempty budgets counts and proof gates" {
    var manifest = lifecycleSample();
    manifest.control.bytes = std.math.maxInt(u64);
    try std.testing.expectError(error.ProcessManifestBudget, Lifecycle.aggregateBytes(manifest));
    try std.testing.expectError(error.ProcessManifestBudget, Lifecycle.validate(manifest));
    inline for (.{ "operations", "pcm_frames", "input_count", "schedule_count" }) |field| {
        manifest = lifecycleSample();
        @field(manifest, field) = 0;
        try std.testing.expectError(error.ProcessManifestCounts, Lifecycle.validate(manifest));
    }
    manifest = lifecycleSample();
    manifest.cuts = 1;
    try std.testing.expectError(error.ProcessManifestProof, Lifecycle.validate(manifest));
    manifest = lifecycleSample();
    manifest.multi_frame_ticks = 0;
    try std.testing.expectError(error.ProcessManifestProof, Lifecycle.validate(manifest));
}
