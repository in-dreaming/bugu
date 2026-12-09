//! Bounded real NegotiatedOutput component equivalence/timing; no device/Worker.
//! Build this unchanged source twice, against the original and candidate modules.
const std = @import("std");
const audio = @import("bugu_audio");
const device = audio.device;
const channels = device.channel_layout;
const Sha = std.crypto.hash.sha2.Sha256;
const budget = 512 * 1024 * 1024;
const wire_cap = 16 * 1024 * 1024;
const case_count = 42;
const output_samples = 4104;
const scratch_samples = device.max_pending_samples + 4;
const source_samples = 2048;
const record_bytes = 64 + 4 * (output_samples + scratch_samples + device.max_pending_samples + 64 + source_samples) + 8;
const guard: u32 = 0x4e123456;
const scratch_fill: u32 = 0x4d654321;
const patterns = [_]u32{ 0, 0x80000000, 0x3f800000, 0xbf800000, 0x7f7fffff, 0xff7fffff, 0x00800000, 0x80800000, 1, 0x80000001, 0x007fffff, 0x807fffff, 0x7f800000, 0xff800000, 0x7fc12345, 0xffc12345, 0x7f812345, 0xff812345 };
const Mode = enum { equivalence, timing };
const Alias = enum(u32) { separate, scratch_same, scratch_shift_two, coefficients };
const Supply = enum(u32) { pending, engine_music };
const Case = struct { id: u32, frames: u32, input_channels: u16, output_channels: u16, alias: Alias, supply: Supply, swapped: bool = false, dynamic: bool = false, permutation_count_one: bool = false, quantum_frames: u32 = 1024 };
const CaseFact = struct { id: u32, frames: u32, input_channels: u16, output_channels: u16, alias: u32, supply: u32, permutation_count: u16, swapped: bool, dynamic: bool, permutation_count_one: bool, callback_count: u64, rendered_frames: u64, pending_start: usize, pending_len: usize };
const Result = struct { mode: []const u8, file: []const u8, bytes: usize, sha256: [64]u8, cases: [case_count]CaseFact = undefined, case_count: usize = 0, warmup: usize = 0, measured: usize = 0, callback_count: u64 = 0, rendered_frames: u64 = 0, pending_len: usize = 0, input_sha256: [64]u8 = @splat(0), output_sha256: [64]u8 = @splat(0), peak_bytes: usize = 0, cleanup_render_calls: usize = 0 };
const Tracked = struct {
    child: std.mem.Allocator,
    // Counts only requests routed through this supplied allocator, not C/OS
    // allocation or unrelated allocator instances.
    calls: u64 = 0,
    live: usize = 0,
    peak: usize = 0,
    measuring: bool = false,
    measured_peak: usize = 0,
    limit: ?usize = null,
    budget_exhausted: bool = false,
    fn permits(self: *Tracked, old: usize, new: usize) bool {
        const limit = self.limit orelse return true;
        const retained = self.live - old;
        if (retained > limit or new > limit - retained) {
            self.budget_exhausted = true;
            return false;
        }
        return true;
    }
    fn allocator(self: *Tracked) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(self: *Tracked, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
        if (self.measuring) self.measured_peak = @max(self.measured_peak, self.live);
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(0, n)) return null;
        const result = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.grow(0, n);
        return result;
    }
    fn resize(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return false;
        if (!self.child.rawResize(mem, alignment, n, ra)) return false;
        self.grow(mem.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return null;
        const result = self.child.rawRemap(mem, alignment, n, ra) orelse return null;
        self.grow(mem.len, n);
        return result;
    }
    fn free(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.child.rawFree(mem, alignment, ra);
        self.grow(mem.len, 0);
    }
};
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void { std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little); }
fn hash(bytes: []const u8) [64]u8 { var value: [32]u8 = undefined; Sha.hash(bytes, &value, .{}); return std.fmt.bytesToHex(value, .lower); }
fn bits(value: f32) u32 { return @bitCast(value); }
fn fill(buffer: []f32, value: u32) void { @memset(buffer, @as(f32, @bitCast(value))); }
fn finiteSample(i: usize) f32 { return @as(f32, @floatFromInt(@as(i32, @intCast(i % 31)) - 15)) / 32.0; }
fn specialSample(i: usize, count: usize) f32 {
    const frame = i / count;
    const index = if (i % count == 0) frame % patterns.len else (frame / patterns.len + i % count - 1) % patterns.len;
    return @bitCast(patterns[index]);
}
fn check(ok: bool) !void { if (!ok) return error.ComponentInvariant; }
fn writeFile(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ root, name }); defer a.free(path);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }); defer file.close(io);
    var writer = file.writerStreaming(io, &.{}); try writer.interface.writeAll(bytes); try writer.interface.flush();
}
fn caseAt(id: usize) Case {
    if (id < 28) {
        const frames = [_]u32{ 0, 1, 127, 255, 256, 257, 1024 };
        return .{ .id = @intCast(id), .frames = frames[id / 4], .input_channels = 2, .output_channels = 2, .alias = switch (id % 4) { 2 => .scratch_same, 3 => .scratch_shift_two, else => .separate }, .supply = .pending, .swapped = id % 4 == 1 };
    }
    if (id < 31) return .{ .id = @intCast(id), .frames = ([_]u32{ 1, 256, 1024 })[id - 28], .input_channels = 6, .output_channels = 2, .alias = .separate, .supply = .pending };
    return switch (id) {
        31 => .{ .id = 31, .frames = 256, .input_channels = 2, .output_channels = 1, .alias = .separate, .supply = .pending },
        32, 33 => .{ .id = @intCast(id), .frames = 256, .input_channels = if (id == 32) 6 else 8, .output_channels = if (id == 32) 6 else 8, .alias = .separate, .supply = .pending },
        34, 35, 36 => .{ .id = @intCast(id), .frames = 256, .input_channels = 2, .output_channels = 2, .alias = .separate, .supply = .pending, .dynamic = id != 34, .swapped = id == 35 },
        37, 38 => .{ .id = @intCast(id), .frames = if (id == 37) 1 else 4, .input_channels = 2, .output_channels = 2, .alias = .coefficients, .supply = .pending },
        39, 40 => .{ .id = @intCast(id), .frames = if (id == 39) 1025 else 2051, .input_channels = 2, .output_channels = 2, .alias = .separate, .supply = .engine_music },
        41 => .{ .id = 41, .frames = 256, .input_channels = 2, .output_channels = 2, .alias = .separate, .supply = .pending, .dynamic = true, .permutation_count_one = true },
        else => unreachable,
    };
}
const Fixture = struct {
    a: std.mem.Allocator, engine: *audio.Engine, adapter: *device.FixedQuantumAdapter,
    negotiated: *device.NegotiatedOutput, output: *[output_samples]f32, scratch_arena: *[scratch_samples]f32, source: *[source_samples]f32,
    fn create(a: std.mem.Allocator) !Fixture {
        const engine = try a.create(audio.Engine); errdefer a.destroy(engine);
        const adapter = try a.create(device.FixedQuantumAdapter); errdefer a.destroy(adapter);
        const negotiated = try a.create(device.NegotiatedOutput); errdefer a.destroy(negotiated);
        const output = try a.create([output_samples]f32); errdefer a.destroy(output);
        const scratch_arena = try a.create([scratch_samples]f32); errdefer a.destroy(scratch_arena);
        const source = try a.create([source_samples]f32);
        return .{ .a = a, .engine = engine, .adapter = adapter, .negotiated = negotiated, .output = output, .scratch_arena = scratch_arena, .source = source };
    }
    fn destroy(self: Fixture) void { self.a.destroy(self.source); self.a.destroy(self.scratch_arena); self.a.destroy(self.output); self.a.destroy(self.negotiated); self.a.destroy(self.adapter); self.a.destroy(self.engine); }
    fn scratch(self: Fixture) *[device.max_pending_samples]f32 { return self.scratch_arena[2..][0..device.max_pending_samples]; }
    fn reset(self: Fixture, c: Case) !void {
        const input = try channels.ChannelLayout.fromCount(c.input_channels);
        const output = try channels.ChannelLayout.fromCount(c.output_channels);
        // Actual public constructors, final owners allocated on heap.
        self.engine.* = try audio.Engine.init(.{ .channels = input.count, .output_layout = input, .quantum_frames = c.quantum_frames });
        self.adapter.* = try device.FixedQuantumAdapter.init(self.engine);
        fill(self.output, guard); fill(self.scratch_arena, scratch_fill); fill(&self.adapter.pending, guard);
        for (self.source, 0..) |*sample, i| sample.* = finiteSample(i);
        if (!c.dynamic) {
            const request: channels.OutputLayoutRequest = if (c.input_channels == c.output_channels) .{ .layout = input } else .{ .layout = input, .policy = .explicit_conversion, .conversion_target = output };
            self.negotiated.* = try device.NegotiatedOutput.prepare(request, output.order[0..output.count], output.order[0..output.count]);
        }
        if (c.input_channels == 2 and c.output_channels == 2) {
            self.negotiated.permutation.count = if (c.permutation_count_one) 1 else 2;
            self.negotiated.permutation.source_for_destination[0] = if (c.swapped) 1 else 0;
            self.negotiated.permutation.source_for_destination[1] = if (c.swapped) 0 else 1;
        }
        if (c.supply == .pending) {
            const n = @as(usize, c.frames) * c.input_channels;
            for (self.adapter.pending[0..n], 0..) |*sample, i| sample.* = specialSample(i, c.input_channels);
            self.adapter.pending_start = 0; self.adapter.pending_len = n;
        } else {
            _ = try self.engine.startMusicGroup(.{ .segment = 1, .generation = 1, .layout = input, .layers = &.{.{ .samples = self.source, .layout = input, .generation = 1 }}, .loop = .{ .start = 0, .end = 1024 } });
        }
    }
    fn destination(self: Fixture, c: Case) []f32 {
        const n = @as(usize, c.frames) * c.output_channels;
        return switch (c.alias) { .separate => self.output[1..][0..n], .scratch_same => self.scratch()[0..n], .scratch_shift_two => self.scratch()[2..][0..n], .coefficients => self.negotiated.matrix.coefficients[0][0..n] };
    }
    fn verifyGuards(self: Fixture) !void {
        try check(bits(self.output[0]) == guard and bits(self.output[output_samples - 1]) == guard);
        try check(bits(self.scratch_arena[0]) == scratch_fill and bits(self.scratch_arena[1]) == scratch_fill and bits(self.scratch_arena[scratch_samples - 2]) == scratch_fill and bits(self.scratch_arena[scratch_samples - 1]) == scratch_fill);
        for (self.source, 0..) |sample, i| try check(bits(sample) == bits(finiteSample(i)));
    }
};
fn appendFloats(wire: []u8, offset: *usize, samples: []const f32) void { for (samples) |sample| { put(u32, wire, offset.*, bits(sample)); offset.* += 4; } }
fn equivalence(a: std.mem.Allocator, io: std.Io, out: []const u8) !Result {
    const f = try Fixture.create(a); defer f.destroy();
    const wire = try a.alloc(u8, wire_cap); defer a.free(wire); @memset(wire, 0);
    @memcpy(wire[0..8], "PERMEQ01"); put(u32, wire, 8, 1); put(u32, wire, 12, case_count); put(u64, wire, 16, record_bytes);
    put(u32, wire, 24, output_samples); put(u32, wire, 28, scratch_samples); put(u32, wire, 32, device.max_pending_samples); put(u32, wire, 36, 64); put(u32, wire, 40, 8); put(u32, wire, 44, source_samples);
    var result: Result = .{ .mode = "equivalence", .file = "equivalence.bin", .bytes = 64 + case_count * record_bytes, .sha256 = undefined, .case_count = case_count };
    for (0..case_count) |id| {
        const c = caseAt(id); try f.reset(c);
        try f.negotiated.render(f.adapter, f.scratch(), f.destination(c), c.frames);
        try f.verifyGuards();
        const counters = f.engine.telemetrySnapshot();
        try check(counters.callback_count == 1);
        if (c.supply == .pending) {
            try check(counters.rendered_frames == 0 and f.adapter.pending_len == 0 and f.adapter.pending_start == 0);
        } else {
            try check(counters.rendered_frames == (if (id == 39) @as(u64, 2048) else 3072));
            try check(f.adapter.pending_start == (if (id == 39) @as(usize, 2) else 6));
            try check(f.adapter.pending_len == (if (id == 39) @as(usize, 2046) else 2042));
        }
        try check(f.engine.config.quantum_frames == 1024);
        const fact: CaseFact = .{ .id = c.id, .frames = c.frames, .input_channels = c.input_channels, .output_channels = c.output_channels, .alias = @intFromEnum(c.alias), .supply = @intFromEnum(c.supply), .permutation_count = f.negotiated.permutation.count, .swapped = c.swapped, .dynamic = c.dynamic, .permutation_count_one = c.permutation_count_one, .callback_count = counters.callback_count, .rendered_frames = counters.rendered_frames, .pending_start = f.adapter.pending_start, .pending_len = f.adapter.pending_len };
        result.cases[id] = fact;
        var at: usize = 64 + id * record_bytes;
        put(u32, wire, at, c.id); put(u32, wire, at + 4, c.frames); put(u32, wire, at + 8, c.input_channels); put(u32, wire, at + 12, c.output_channels); put(u32, wire, at + 16, @intFromEnum(c.alias)); put(u32, wire, at + 20, @intFromEnum(c.supply)); put(u32, wire, at + 24, f.negotiated.permutation.count);
        put(u64, wire, at + 32, counters.callback_count); put(u64, wire, at + 40, counters.rendered_frames); put(u64, wire, at + 48, f.adapter.pending_start); put(u64, wire, at + 56, f.adapter.pending_len); at += 64;
        appendFloats(wire, &at, f.output); appendFloats(wire, &at, f.scratch_arena); appendFloats(wire, &at, &f.adapter.pending);
        for (f.negotiated.matrix.coefficients) |row| appendFloats(wire, &at, &row);
        @memcpy(wire[at..][0..8], &f.negotiated.permutation.source_for_destination); at += 8; appendFloats(wire, &at, f.source);
        try check(at == 64 + (id + 1) * record_bytes);
        if (c.supply == .engine_music) {
            // Engine.stopAllVoices delegates to Mixer.stopAll, which stops
            // music groups too. This is real bounded lifecycle work, not a
            // benchmark sample or a replacement comparison render.
            f.engine.stopAllVoices(1);
            f.engine.render(f.scratch()[0..512], 256);
            for (f.engine.mixer.groups) |group| try check(group.state == .free or group.state == .finished);
            try f.verifyGuards();
            result.cleanup_render_calls += 1;
        } else {
            const n = @as(usize, c.frames) * c.input_channels;
            for (f.adapter.pending, 0..) |sample, i| try check(bits(sample) == if (i < n) bits(specialSample(i, c.input_channels)) else guard);
        }
    }
    try check(result.cleanup_render_calls == 2);
    result.sha256 = hash(wire[0..result.bytes]); try writeFile(a, io, out, result.file, wire[0..result.bytes]); return result;
}
fn now(clock: std.os.linux.clockid_t) !u64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(clock, &ts) != 0 or ts.sec < 0 or ts.nsec < 0 or ts.nsec >= std.time.ns_per_s) return error.ClockFailure;
    const value: u128 = @as(u128, @intCast(ts.sec)) * std.time.ns_per_s + @as(u128, @intCast(ts.nsec)); if (value > std.math.maxInt(u64)) return error.ClockFailure; return @intCast(value);
}
fn timing(a: std.mem.Allocator, io: std.Io, out: []const u8) !Result {
    const f = try Fixture.create(a); defer f.destroy();
    const c: Case = .{ .id = 0, .frames = 256, .input_channels = 2, .output_channels = 2, .alias = .separate, .supply = .pending, .quantum_frames = 256 };
    try f.reset(c);
    try check(f.engine.config.quantum_frames == 256);
    const wire = try a.alloc(u8, 4096 * 16); defer a.free(wire); @memset(wire, 0);
    var input: [512]f32 = undefined; for (&input, 0..) |*sample, i| sample.* = finiteSample(i);
    // Include exact +0 only; nonzero dyadic normal values survive the existing
    // identity Matrix arithmetic bit-for-bit. This is not assumed for NaNs.
    var output_digest = Sha.init(.{});
    for (0..128 + 4096) |i| {
        @memcpy(f.adapter.pending[0..512], &input); f.adapter.pending_start = 0; f.adapter.pending_len = 512;
        fill(f.output, guard); fill(f.scratch_arena, scratch_fill);
        const wall_start = try now(.MONOTONIC); const cpu_start = try now(.THREAD_CPUTIME_ID);
        try f.negotiated.render(f.adapter, f.scratch(), f.destination(c), 256);
        const cpu_end = try now(.THREAD_CPUTIME_ID); const wall_end = try now(.MONOTONIC);
        if (wall_end < wall_start or cpu_end < cpu_start) return error.ClockReversed;
        try f.verifyGuards();
        const counters = f.engine.telemetrySnapshot();
        try check(counters.callback_count == i + 1 and counters.rendered_frames == 0 and f.adapter.pending_start == 0 and f.adapter.pending_len == 0);
        for (f.destination(c), input) |actual, expected| try check(bits(actual) == bits(expected));
        output_digest.update(std.mem.sliceAsBytes(f.destination(c)));
        if (i >= 128) { put(u64, wire, (i - 128) * 16, wall_end - wall_start); put(u64, wire, (i - 128) * 16 + 8, cpu_end - cpu_start); }
    }
    var digest_bytes: [32]u8 = undefined; output_digest.final(&digest_bytes);
    const result: Result = .{ .mode = "timing", .file = "timing.bin", .bytes = wire.len, .sha256 = hash(wire), .warmup = 128, .measured = 4096, .callback_count = 4224, .rendered_frames = f.engine.telemetrySnapshot().rendered_frames, .pending_len = f.adapter.pending_len, .input_sha256 = hash(std.mem.sliceAsBytes(&input)), .output_sha256 = std.fmt.bytesToHex(digest_bytes, .lower) };
    try writeFile(a, io, out, result.file, wire); return result;
}
pub fn main(init: std.process.Init) !void {
    if (@import("builtin").os.tag != .linux or @import("builtin").cpu.arch.endian() != .little) return error.UnsupportedPlatform;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa); defer args.deinit(); _ = args.skip();
    var mode: ?Mode = null; var out: ?[]const u8 = null;
    while (args.next()) |key| { const value = args.next() orelse return error.MissingArgument; if (std.mem.eql(u8, key, "--mode")) { if (mode != null) return error.DuplicateArgument; mode = std.meta.stringToEnum(Mode, value) orelse return error.InvalidMode; } else if (std.mem.eql(u8, key, "--out")) { if (out != null) return error.DuplicateArgument; out = value; } else return error.UnknownArgument; }
    const selected = mode orelse return error.MissingArgument; const directory = out orelse return error.MissingArgument; if (!std.fs.path.isAbsolute(directory)) return error.InvalidArgument;
    try std.Io.Dir.cwd().createDir(init.io, directory, .default_dir);
    var tracked: Tracked = .{ .child = init.gpa, .limit = budget }; const a = tracked.allocator();
    var result = switch (selected) { .equivalence => try equivalence(a, init.io, directory), .timing => try timing(a, init.io, directory) };
    if (tracked.live != 0 or tracked.budget_exhausted) return error.HarnessAllocatorLeak;
    result.peak_bytes = tracked.peak;
    var storage: [32768]u8 = undefined; var writer = std.Io.Writer.fixed(&storage);
    try std.json.Stringify.value(.{ .schema_version = @as(u32, 1), .status = "complete", .mode = result.mode, .case_count = result.case_count, .cases = result.cases[0..result.case_count], .pattern_bits = patterns, .cartesian_pairs = @as(u32, 324), .record_bytes = record_bytes, .equivalence_header_bytes = @as(u32, 64), .warmup_iterations = result.warmup, .measured_iterations = result.measured, .callback_count = result.callback_count, .rendered_frames = result.rendered_frames, .pending_len = result.pending_len, .input_sha256 = if (selected == .timing) result.input_sha256[0..] else null, .output_sha256 = if (selected == .timing) result.output_sha256[0..] else null, .cleanup_render_calls = result.cleanup_render_calls, .pending_start = @as(usize, 0), .allocator_budget_bytes = @as(usize, budget), .peak_allocator_bytes = result.peak_bytes, .cleanup_live_bytes = tracked.live, .workers = @as(u32, 0), .quantum_frames = @as(u32, if (selected == .timing) 256 else 1024), .clock_resolution = "not_measured", .clock_wall = if (selected == .timing) "linux_CLOCK_MONOTONIC" else null, .clock_cpu = if (selected == .timing) "linux_CLOCK_THREAD_CPUTIME_ID" else null, .units = if (selected == .timing) "ns" else "u32_bits", .observation_order = if (selected == .timing) "wall_start CPU_start call CPU_end wall_end" else null, .timing_wire = "4096 interleaved u64LE wall_ns,cpu_ns; no calibration subtraction", .files = .{.{ .path = result.file, .bytes = result.bytes, .sha256 = result.sha256[0..] }} }, .{}, &writer);
    try writer.writeByte('\n'); try writeFile(a, init.io, directory, "report.json", writer.buffered());
    if (tracked.live != 0 or tracked.budget_exhausted) return error.HarnessAllocatorLeak;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{}); try stdout.interface.writeAll("permutation-equivalence-v1 ok\n"); try stdout.interface.flush();
}
