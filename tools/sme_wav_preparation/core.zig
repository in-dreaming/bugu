//! Isolated, deterministic single-original WAV preparation. The shared importer
//! and its frozen SBC1 kernel remain unchanged. No project/musical admission.
const std = @import("std");
pub const importer = @import("sme-import");
pub const max_original_bytes = 16 * 1024 * 1024;
pub const max_json_bytes = 16 * 1024;
pub const allocator_budget = 128 * 1024 * 1024;
// These remain maximum bounds and the legacy output size.
pub const output_frames = 384_000;
pub const output_bytes = 44 + output_frames * 2;
pub const Request = struct {
    schema: []const u8,
    profile: []const u8,
    filename: []const u8,
    license: []const u8,
    original_bytes: u32,
    original_sha256: []const u8,
    start_frame_48k: u32,
    channel_policy: []const u8,
    quantization: []const u8,
    acknowledged: bool,
    bpm: ?u32 = null,
};
pub fn selectedFrames(r: Request) !u32 {
    return if (r.bpm) |bpm| switch (bpm) {
        120 => 384_000,
        125 => 368_640,
        128 => 360_000,
        144 => 320_000,
        150 => 307_200,
        else => error.InvalidRequest,
    } else output_frames;
}
pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn hash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
fn whitespace(c: u21) bool {
    return c == 0x20 or (c >= 9 and c <= 13) or c == 0x85 or c == 0xa0 or c == 0x1680 or (c >= 0x2000 and c <= 0x200a) or c == 0x2028 or c == 0x2029 or c == 0x202f or c == 0x205f or c == 0x3000 or c == 0xfeff;
}
fn textValid(value: []const u8, cap: usize, trimmed: bool) bool {
    if (value.len == 0 or value.len > cap) return false;
    const view = std.unicode.Utf8View.init(value) catch return false;
    var it = view.iterator();
    var first = true;
    var last: u21 = 0;
    while (it.nextCodepoint()) |c| {
        if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
        if (first and trimmed and whitespace(c)) return false;
        first = false;
        last = c;
    }
    return !trimmed or !whitespace(last);
}
pub fn parseRequest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Request) {
    if (bytes.len == 0 or bytes.len > max_json_bytes) return error.ResourceLimitExceeded;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRequest;
    const value = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error", .max_value_len = max_json_bytes }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    };
    defer value.deinit();
    if (value.value != .object) return error.InvalidRequest;
    const schema = value.value.object.get("schema") orelse return error.InvalidRequest;
    if (schema != .string) return error.InvalidRequest;
    const constant_tempo = same(schema.string, "bugu.sme.wav-preparation-request/constant-tempo-v1");
    if (!constant_tempo and !same(schema.string, "bugu.sme.wav-preparation-request/v1")) return error.InvalidRequest;
    if (value.value.object.count() != @as(usize, if (constant_tempo) 11 else 10)) return error.InvalidRequest;
    inline for (std.meta.fields(Request)) |field| {
        if (comptime field.type == ?u32) {
            if (constant_tempo) {
                const v = value.value.object.get(field.name) orelse return error.InvalidRequest;
                if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return error.InvalidRequest;
            } else if (value.value.object.contains(field.name)) return error.InvalidRequest;
            continue;
        }
        const v = value.value.object.get(field.name) orelse return error.InvalidRequest;
        if (comptime field.type == u32) {
            if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return error.InvalidRequest;
        } else if (comptime field.type == bool) {
            if (v != .bool or !v.bool) return error.InvalidRequest;
        } else if (v != .string) return error.InvalidRequest;
    }
    var parsed = std.json.parseFromSlice(Request, a, bytes, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always, .max_value_len = max_json_bytes }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRequest,
    };
    errdefer parsed.deinit();
    const r = parsed.value;
    if (!same(r.profile, if (constant_tempo) "mono48k-four-bar-constant-tempo/v1" else "mono48k-eight-second/v1") or !same(r.channel_policy, "mono_or_stereo_mean/v1") or !same(r.quantization, "pcm16_symmetric32767_rne/v1")) return error.InvalidRequest;
    _ = try selectedFrames(r);
    if (!textValid(r.filename, 255, false) or std.mem.indexOfAny(u8, r.filename, "/\\") != null or r.filename.len < 4 or !std.ascii.eqlIgnoreCase(r.filename[r.filename.len - 4 ..], ".wav")) return error.InvalidRequest;
    if (!textValid(r.license, 1024, true) or r.original_bytes < 12 or r.original_bytes > max_original_bytes or r.start_frame_48k > output_frames) return error.InvalidRequest;
    if (r.original_sha256.len != 64) return error.InvalidRequest;
    for (r.original_sha256) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return error.InvalidRequest;
    return parsed;
}
fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
pub const Source = struct { rate: u32, channels: u16, bits: u16, valid_bits: u16, mask: u32, frames: u64, floating: bool, fact_present: bool };
/// Extra, stricter preparation profile gate before the unchanged importer.
pub fn inspect(bytes: []const u8) !Source {
    if (bytes.len > max_original_bytes) return error.ResourceLimitExceeded;
    if (bytes.len < 12 or !same(bytes[0..4], "RIFF") or !same(bytes[8..12], "WAVE") or @as(u64, read(u32, bytes, 4)) + 8 != bytes.len) return error.InvalidWav;
    var fmt: ?[]const u8 = null;
    var data: ?[]const u8 = null;
    var fact: ?[]const u8 = null;
    var pos: usize = 12;
    while (pos < bytes.len) {
        if (bytes.len - pos < 8) return error.InvalidWav;
        const name = bytes[pos..][0..4];
        const size: usize = read(u32, bytes, pos + 4);
        pos += 8;
        if (size > bytes.len - pos) return error.InvalidWav;
        const chunk = bytes[pos..][0..size];
        if (same(name, "fmt ")) {
            if (fmt != null) return error.InvalidWav;
            fmt = chunk;
        } else if (same(name, "data")) {
            if (data != null or fmt == null) return error.InvalidWav;
            data = chunk;
        } else if (same(name, "fact")) {
            if (fact != null or size != 4) return error.InvalidWav;
            fact = chunk;
        } else return error.UnsupportedWavMetadata;
        pos += size;
        if (size & 1 != 0) {
            if (pos == bytes.len) return error.InvalidWav;
            pos += 1;
        }
    }
    const f = fmt orelse return error.InvalidWav;
    const d = data orelse return error.InvalidWav;
    if (f.len < 16 or d.len == 0) return error.InvalidWav;
    const rate = read(u32, f, 4);
    if (rate != 44_100 and rate != 48_000 and rate != 96_000) return error.InvalidSampleRate;
    const channels = read(u16, f, 2);
    if (channels != 1 and channels != 2) return error.UnsupportedLayout;
    const mask: u32 = if (channels == 1) 4 else 3;
    const bits = read(u16, f, 14);
    var valid_bits = bits;
    var tag = read(u16, f, 0);
    if (tag == 0xfffe) {
        if (f.len != 40 or read(u16, f, 16) != 22) return error.InvalidWav;
        if (read(u32, f, 20) != mask) return error.UnsupportedLayout;
        valid_bits = read(u16, f, 18);
        const suffix = [_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 };
        if (!same(f[26..40], &suffix)) return error.UnsupportedWavFormat;
        tag = read(u16, f, 24);
    } else if (f.len != 16 and !(f.len == 18 and read(u16, f, 16) == 0)) return error.InvalidWav;
    if (tag != 1 and tag != 3) return error.UnsupportedWavFormat;
    const floating = tag == 3;
    if (floating) {
        if ((bits != 32 and bits != 64) or valid_bits != bits) return error.UnsupportedWavFormat;
    } else if ((bits != 8 and bits != 16 and bits != 24 and bits != 32) or valid_bits == 0 or valid_bits > bits) return error.UnsupportedWavFormat;
    const block_align: u32 = @as(u32, channels) * (bits / 8);
    if (read(u16, f, 12) != block_align or @as(u64, read(u32, f, 8)) != @as(u64, rate) * block_align or d.len % block_align != 0) return error.InvalidWav;
    const frames: u64 = d.len / block_align;
    if (fact) |v| if (read(u32, v, 0) != frames) return error.InvalidWav;
    if (frames < @as(u64, rate) * 8 or frames > @as(u64, rate) * 16) return error.InvalidDuration;
    if (frames * channels > 3_072_000) return error.ResourceLimitExceeded;
    return .{ .rate = rate, .channels = channels, .bits = bits, .valid_bits = valid_bits, .mask = mask, .frames = frames, .floating = floating, .fact_present = fact != null };
}
pub fn stereoMean(left: f32, right: f32) !f32 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(left) or !std.math.isFinite(right)) return error.InvalidSample;
    if (@abs(left) > 1 or @abs(right) > 1) return error.SampleOutOfRange;
    const value: f64 = (@as(f64, left) + @as(f64, right)) * 0.5;
    if (!std.math.isFinite(value) or @abs(value) > 1) return error.SampleOutOfRange;
    return @floatCast(value);
}
pub fn quantize(sample: f32) !i16 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(sample)) return error.InvalidSample;
    if (@abs(sample) > 1) return error.SampleOutOfRange;
    const scaled: f64 = @as(f64, sample) * 32767.0;
    const lower = @floor(scaled);
    const integer: i32 = @intFromFloat(lower);
    const fraction = scaled - lower;
    const rounded = integer + @as(i32, @intFromBool(fraction > 0.5 or (fraction == 0.5 and @mod(integer, 2) != 0)));
    return std.math.cast(i16, rounded) orelse error.SampleOutOfRange;
}
fn hashSample(h: *std.crypto.hash.sha2.Sha256, sample: f32) void {
    var b: [4]u8 = undefined;
    put(u32, &b, 0, @bitCast(sample));
    h.update(&b);
}
pub const Product = struct {
    allocator: std.mem.Allocator,
    wav: []u8,
    manifest: []u8,
    frames: u32,
    constant_tempo: bool,
    pub fn deinit(self: *Product) void {
        self.allocator.free(self.wav);
        self.allocator.free(self.manifest);
        self.* = undefined;
    }
};
pub fn convert(a: std.mem.Allocator, request_bytes: []const u8, original: []const u8) !Product {
    @setFloatMode(.strict);
    var parsed = try parseRequest(a, request_bytes);
    defer parsed.deinit();
    const r = parsed.value;
    const original_hash = hash(original);
    if (original.len != r.original_bytes or !same(&original_hash, r.original_sha256)) return error.OriginalMismatch;
    const source = try inspect(original);
    if (!importer.verifyFrozenKernel()) return error.FrozenKernelMismatch;
    var normalized = try importer.importWav(a, original, .{ .limits = .{ .encoded_bytes = max_original_bytes, .decoded_samples = 3_072_000, .normalized_samples = 1_536_000, .markers = 1, .wav_chunks = 3 } });
    defer normalized.deinit();
    const frames = try selectedFrames(r);
    const bytes = 44 + frames * 2;
    if (normalized.frames < @as(u64, r.start_frame_48k) + frames) return error.InvalidWindow;
    const wav = try a.alloc(u8, bytes);
    errdefer a.free(wav);
    @memcpy(wav[0..4], "RIFF");
    put(u32, wav, 4, bytes - 8);
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    put(u32, wav, 16, 16);
    put(u16, wav, 20, 1);
    put(u16, wav, 22, 1);
    put(u32, wav, 24, 48000);
    put(u32, wav, 28, 96000);
    put(u16, wav, 32, 2);
    put(u16, wav, 34, 16);
    @memcpy(wav[36..40], "data");
    put(u32, wav, 40, frames * 2);
    var selected = std.crypto.hash.sha2.Sha256.init(.{});
    var decoded = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..frames) |i| {
        const index = (@as(usize, r.start_frame_48k) + i) * normalized.channels;
        const sample = if (normalized.channels == 1) normalized.samples[index] else try stereoMean(normalized.samples[index], normalized.samples[index + 1]);
        hashSample(&selected, sample);
        const q = try quantize(sample);
        put(i16, wav, 44 + i * 2, q);
        const value: f32 = @floatCast(@as(f64, @floatFromInt(q)) / 32768.0);
        hashSample(&decoded, value);
    }
    const rh = hash(request_bytes);
    const nh = std.fmt.bytesToHex(normalized.report.normalized_hash, .lower);
    const kh = std.fmt.bytesToHex(normalized.report.coefficients_hash, .lower);
    const sh = std.fmt.bytesToHex(selected.finalResult(), .lower);
    const dh = std.fmt.bytesToHex(decoded.finalResult(), .lower);
    const wh = hash(wav);
    const ph = hash(wav[44..]);
    const end = @as(u64, r.start_frame_48k) + frames;
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .schema = @as([]const u8, if (r.bpm != null) "bugu.sme.wav-preparation-manifest/constant-tempo-v1" else "bugu.sme.wav-preparation-manifest/v1"),
        .profile = r.profile,
        .request_sha256 = @as([]const u8, &rh),
        .request_bytes = request_bytes.len,
        .request = r,
        .original = .{ .filename = r.filename, .license = r.license, .rights_verified = false, .bytes = original.len, .sha256 = @as([]const u8, &original_hash), .container = "riff-wave-le", .encoding = @as([]const u8, if (source.floating) "ieee_float" else "pcm_integer"), .bits_per_sample = source.bits, .valid_bits_per_sample = source.valid_bits, .sample_rate_hz = source.rate, .channels = source.channels, .channel_mask = source.mask, .frames = source.frames, .fact_present = source.fact_present, .metadata_policy = "fmt_data_optional_exact_fact_only/v1" },
        .normalized = .{ .sample_rate_hz = 48000, .channels = normalized.channels, .channel_mask = normalized.channel_mask, .frames = normalized.frames, .samples = normalized.samples.len, .interleaved_f32le_sha256 = @as([]const u8, &nh), .src_algorithm = "SBC1", .src_algorithm_id = importer.algorithm_id, .src_version = importer.algorithm_version, .src_kernel_sha256 = @as([]const u8, &kh), .src_bypass = normalized.report.bypass },
        .selection = .{ .start_frame = r.start_frame_48k, .end_frame = end, .frames = frames, .excluded_prefix = .{ .start_frame = 0, .end_frame = r.start_frame_48k, .frames = r.start_frame_48k }, .excluded_suffix = .{ .start_frame = end, .end_frame = normalized.frames, .frames = normalized.frames - end }, .channel_operation = @as([]const u8, if (normalized.channels == 1) "mono_copy_f32/v1" else "stereo_mean_f64_then_f32/v1"), .mono_f32le_sha256 = @as([]const u8, &sh) },
        .prepared = .{ .filename = "prepared.wav", .bytes = wav.len, .sha256 = @as([]const u8, &wh), .container = "canonical_riff_wave_pcm16/v1", .sample_rate_hz = 48000, .channels = 1, .channel_mask = 4, .frames = frames, .bits_per_sample = 16, .pcm16le_bytes = frames * 2, .pcm16le_sha256 = @as([]const u8, &ph), .decoded_f32le_sha256 = @as([]const u8, &dh), .quantization = "pcm16_symmetric32767_rne/v1" },
        .scope = .{ .lossless = false, .original_retained_separately = true, .preparation_provenance = "separate_package_not_project_portable_zip", .musical_quality_gates_passed = false, .clipping = false, .gain = false, .dither = false, .padding = false, .automatic_silence_trim = false },
    }, .{ .emit_null_optional_fields = false });
    errdefer a.free(manifest);
    if (manifest.len > max_json_bytes) return error.ResourceLimitExceeded;
    return .{ .allocator = a, .wav = wav, .manifest = manifest, .frames = frames, .constant_tempo = r.bpm != null };
}
