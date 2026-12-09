//! Internal versioned probe adapter. No public profile or engine effect.
//! Default recipes remain SERIAL; macro3/4 explicitly admit paired intervals.
//! Sources may be backed by raw files or a future verified compact decoder.
//! Every reader is forward-only, bounded, fail-sticky and rejects missing/extra
//! rows. No whole-history array, outcome selection, late skipping or readiness.
const std = @import("std");
const trace = @import("bugu_audio").music.trace;
const order = @import("sme-capture-order");
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const codec = trace.codec;
pub const Source = struct { context: *anyopaque, read: *const fn (*anyopaque, []u8) anyerror!usize };
pub const Sink = struct { context: *anyopaque, write: *const fn (*anyopaque, []const u8) anyerror!usize };
pub const max_row_bytes = 512;
pub const recipe_startup_cycles = 128;
pub const recipe_stop_cycles = 128;
pub const recipe_target_frames = 16384;
pub const recipe_long_target_frames = 480000;
pub const recipe_quantum = 64;
pub const paired_quantum = 32;
pub const recipe_transition_source_frames: u64 = 384000;
pub const recipe_transition_target_frames: u64 = 16384;
pub const recipe_transition_total_frames = recipe_transition_source_frames + recipe_transition_target_frames;
pub const transition_recipe_name = "original-cue-transition";
pub const paired_recipe_name = "paired-stable-loop";
pub const paired_transition_recipe_name = "paired-original-cue-transition";
pub const recipe_playback_cycles = recipe_target_frames / recipe_quantum + 2;
// Four requests plus bounded cycles: three ticks, one render, and at most
// job_capacity + 1 Worker attempts. This includes optional start rejections.
fn operationLimit(target_frames: u64) u64 {
    return operationLimitForQuantum(target_frames, recipe_quantum);
}
fn operationLimitForQuantum(target_frames: u64, quantum: u64) u64 {
    return 4 + (recipe_startup_cycles + target_frames / quantum + 2 + recipe_stop_cycles) * (@as(u64, streaming.release_profile.job_capacity) + 5);
}
pub const max_operations: u64 = operationLimit(recipe_target_frames);
/// Stable wire values; runtime error-set ordinals are never serialized.
pub const Failure = enum(u32) { none = 0, invalid_state = 1, invalid_music_graph = 2 };
pub fn failureCode(failure: ?anyerror) !u32 {
    return @intFromEnum(if (failure) |err| switch (err) {
        error.InvalidState => Failure.invalid_state,
        error.InvalidMusicGraph => Failure.invalid_music_graph,
        else => return error.UnsupportedOperationFailure,
    } else Failure.none);
}
/// Exact fixed recipe identity; paired operation support is opt-in through macro3/4.
pub const MacroContract = struct {
    schema_version: u16 = 2,
    macro_version: u16 = 1,
    target_frames: u64 = recipe_target_frames,
    operation_limit: u64 = max_operations,
};
pub const macro_contract: MacroContract = .{};
pub fn contractForTarget(target_frames: u64) !MacroContract {
    if (target_frames != recipe_target_frames and target_frames != recipe_long_target_frames) return error.UnsupportedSerialRecipe;
    return .{ .target_frames = target_frames, .operation_limit = operationLimit(target_frames) };
}
// The base four requests are start, rejected set_state, valid set_state, stop.
// Add only the synchronous rejected start and its separate rejection-drain tick.
// Playback/startup/stop cycles retain the same bounded Worker/tick/render recipe.
pub fn transitionContract() MacroContract {
    return .{ .macro_version = 2, .target_frames = recipe_transition_total_frames, .operation_limit = operationLimit(recipe_transition_total_frames) + 2 };
}
// One paired row represents one Worker call and one Render call. The budget
// derives from the short recipe's 32-frame cycles, with no capacity expansion.
pub fn pairedContract() MacroContract {
    return .{ .macro_version = 3, .operation_limit = operationLimitForQuantum(recipe_target_frames, paired_quantum) };
}
// Original-cue transition with opt-in paired playback. The 32-frame cycles
// cover both the 384000-frame source and 16384-frame target windows. Preserve
// the 128 startup/stop cycles and job_capacity + 5 (53) operations per cycle;
// add the same two synchronous-start rejection/drain allowances as macro2.
pub fn pairedTransitionContract() MacroContract {
    return .{ .macro_version = 4, .target_frames = recipe_transition_total_frames, .operation_limit = operationLimitForQuantum(recipe_transition_total_frames, paired_quantum) + 2 };
}
/// Classify a validated contract without changing any recipe's exact identity.
pub fn isPairedContract(contract: MacroContract) bool {
    return contract.macro_version == 3 or contract.macro_version == 4;
}
pub fn isTransitionContract(contract: MacroContract) bool {
    return contract.macro_version == 2 or contract.macro_version == 4;
}
pub fn validateContract(contract: MacroContract) !void {
    const expected = switch (contract.macro_version) {
        1 => try contractForTarget(contract.target_frames),
        2 => transitionContract(),
        3 => pairedContract(),
        4 => pairedTransitionContract(),
        else => return error.UnsupportedMacroVersion,
    };
    if (!std.meta.eql(expected, contract)) return error.UnsupportedMacroContract;
}
pub const ArgumentsTag = enum(u8) { worker = 1, tick = 2, render = 3, start = 4, stop = 5, set_state = 6, worker_render = 7 };
pub const StopMode = enum(u8) { emergency_ramp = 1 };
pub const Arguments = union(ArgumentsTag) {
    worker: void,
    tick: struct { limit: u32 },
    render: struct { frames: u32, channels: u16 },
    start: struct { state: u64 },
    stop: StopMode,
    set_state: struct { state: u64, priority: u8 },
    worker_render: struct { frames: u32, channels: u8, worker_operation: u64 },
    pub fn role(self: Arguments) order.Role {
        return switch (self) { .worker => .worker, .render, .worker_render => .render, else => .control };
    }
    pub fn validate(self: Arguments) !void {
        switch (self) {
            .worker, .stop => {},
            .tick => |value| if (value.limit == 0 or value.limit > 512) return error.UnsupportedTickBudget,
            .render => |value| if (value.frames == 0 or value.frames > 64 or value.channels != 2) return error.UnsupportedRenderArguments,
            .worker_render => |value| if (value.frames == 0 or value.frames > paired_quantum or value.channels != 2) return error.UnsupportedRenderArguments,
            .start => |value| if (value.state == 0) return error.InvalidStateIdentity,
            .set_state => |value| if (value.state == 0) return error.InvalidStateIdentity,
        }
    }
};
pub const Operation = struct {
    sequence: u64,
    role_operation: u64,
    arguments: Arguments,
    frame_before: u64,
    frame_after: u64,
    returned: ?u64,
    error_code: u32,
};
pub const JournalTerminal = struct { operations: u64, role_operations: [3]u64 };
pub const JournalTag = enum(u8) { operation = 1, terminal = 2, header = 3 };
pub const JournalEntry = union(JournalTag) { operation: Operation, terminal: JournalTerminal, header: MacroContract };
pub const Clock = struct { worker_operation: u64, stage: stream.WorkerClockStage, job: u64, value: u64, available: bool, error_code: u32 };
pub const ClockTag = enum(u8) { sample = 1, terminal = 2 };
pub const ClockEntry = union(ClockTag) { sample: Clock, terminal: u64 };

fn readPart(source: Source, out: []u8) !usize {
    const count = try source.read(source.context, out);
    if (count > out.len) return error.InvalidSourceProgress;
    return count;
}
fn exact(source: Source, out: []u8) !void {
    var cursor: usize = 0;
    while (cursor < out.len) {
        const count = try readPart(source, out[cursor..]);
        if (count == 0) return error.Truncated;
        cursor += count;
    }
}
fn eof(source: Source) !void {
    var byte: [1]u8 = undefined;
    if (try readPart(source, &byte) != 0) return error.ExtraBytes;
}
pub fn readRow(comptime T: type, source: Source, scratch: *[max_row_bytes]u8) !?T {
    var length: [2]u8 = undefined;
    const first = try readPart(source, length[0..1]);
    if (first == 0) return null;
    try exact(source, length[1..]);
    const count = std.mem.readInt(u16, &length, .little);
    if (count == 0 or count > scratch.len) return error.InvalidRowLength;
    try exact(source, scratch[0..count]);
    var decoder: codec.Decoder = .{ .bytes = scratch[0..count] };
    const result = try decoder.get(T);
    try decoder.finish();
    return result;
}
pub fn writeRow(sink: Sink, value: anytype) !void {
    var bytes: [max_row_bytes + 2]u8 = undefined;
    var encoder: codec.Encoder = .{ .bytes = bytes[2..] };
    try encoder.put(value);
    std.mem.writeInt(u16, bytes[0..2], @intCast(encoder.offset), .little);
    var cursor: usize = 0;
    const end = encoder.offset + 2;
    while (cursor < end) {
        const count = try sink.write(sink.context, bytes[cursor..end]);
        if (count == 0 or count > end - cursor) return error.InvalidSinkProgress;
        cursor += count;
    }
}

pub const JournalState = struct {
    operation_limit: u64 = max_operations,
    macro_version: u16 = 1,
    operations: u64 = 0,
    role_operations: [3]u64 = @splat(0),
    frame: u64 = 0,
    fn accept(self: *JournalState, operation: Operation) !void {
        if (self.macro_version < 1 or self.macro_version > 4) return error.UnsupportedMacroVersion;
        try operation.arguments.validate();
        if (operation.arguments == .set_state and self.macro_version != 2 and self.macro_version != 4) return error.UnsupportedRecipeArguments;
        if (operation.arguments == .worker_render and self.macro_version != 3 and self.macro_version != 4) return error.UnsupportedRecipeArguments;
        if (self.operations >= self.operation_limit or operation.sequence != self.operations + 1) return error.OperationSequence;
        const role = @intFromEnum(operation.arguments.role());
        const next_role_operation = std.math.add(u64, self.role_operations[role], 1) catch return error.OperationBoundary;
        if (operation.role_operation != next_role_operation or operation.frame_before != self.frame or operation.frame_after < operation.frame_before) return error.OperationBoundary;
        const worker_role = @intFromEnum(order.Role.worker);
        if (operation.arguments == .worker_render) {
            const next_worker_operation = std.math.add(u64, self.role_operations[worker_role], 1) catch return error.OperationBoundary;
            if (operation.arguments.worker_render.worker_operation != next_worker_operation) return error.OperationBoundary;
        }
        const failure = std.enums.fromInt(Failure, operation.error_code) orelse return error.UnsupportedOperationFailure;
        if (failure != .none) {
            if (operation.arguments != .start) return error.UnsupportedOperationFailure;
            if (operation.returned != null) return error.FailedResultShape;
        } else {
            switch (operation.arguments) {
                .worker, .worker_render => if (operation.returned == null or operation.returned.? > 1) return error.OperationResultShape,
                .tick => |value| if (operation.returned == null or operation.returned.? > value.limit) return error.OperationResultShape,
                .render => if (operation.returned != null) return error.OperationResultShape,
                .start, .stop, .set_state => if (operation.returned == null or operation.returned.? == 0) return error.OperationResultShape,
            }
        }
        const render_frames: ?u32 = switch (operation.arguments) {
            .render => |value| value.frames,
            .worker_render => |value| value.frames,
            else => null,
        };
        if (render_frames) |frames| {
            const expected_frame = std.math.add(u64, operation.frame_before, frames) catch return error.RenderFrameOverflow;
            if (operation.frame_after != expected_frame) return error.RenderFrameAdvance;
        } else if (operation.frame_after != operation.frame_before) return error.NonRenderFrameAdvance;
        self.operations += 1;
        self.role_operations[role] = next_role_operation;
        if (operation.arguments == .worker_render) self.role_operations[worker_role] += 1;
        self.frame = operation.frame_after;
    }
    pub fn terminal(self: JournalState) JournalTerminal { return .{ .operations = self.operations, .role_operations = self.role_operations }; }
};
pub const JournalReader = struct {
    contract: MacroContract = macro_contract,
    source: Source,
    scratch: [max_row_bytes]u8 = undefined,
    state: JournalState = .{},
    header_seen: bool = false,
    ended: bool = false,
    failure: ?anyerror = null,
    pub fn next(self: *JournalReader) !?Operation {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.ended) return null;
        if (!self.header_seen) {
            try validateContract(self.contract);
            const header = try readRow(JournalEntry, self.source, &self.scratch) orelse return error.MissingJournalHeader;
            if (header != .header) return error.MissingJournalHeader;
            if (header.header.schema_version != self.contract.schema_version) return error.UnsupportedJournalSchema;
            if (header.header.macro_version != self.contract.macro_version) return error.UnsupportedMacroVersion;
            if (header.header.target_frames != self.contract.target_frames or header.header.operation_limit != self.contract.operation_limit) return error.UnsupportedMacroContract;
            self.state.operation_limit = self.contract.operation_limit;
            self.state.macro_version = self.contract.macro_version;
            self.header_seen = true;
        }
        const entry = try readRow(JournalEntry, self.source, &self.scratch) orelse return error.MissingOperationTerminal;
        switch (entry) {
            .header => return error.UnexpectedJournalHeader,
            .operation => |operation| { try self.state.accept(operation); return operation; },
            .terminal => |terminal| {
                if (!std.meta.eql(terminal, self.state.terminal())) return error.OperationTerminalMismatch;
                try eof(self.source);
                self.ended = true;
                return null;
            },
        }
    }
};
pub const JournalWriter = struct {
    contract: MacroContract = macro_contract,
    sink: Sink,
    state: JournalState = .{},
    header_written: bool = false,
    ended: bool = false,
    failure: ?anyerror = null,
    fn header(self: *JournalWriter) !void {
        if (self.header_written) return;
        try validateContract(self.contract);
        try writeRow(self.sink, JournalEntry{ .header = self.contract });
        self.header_written = true;
    }
    pub fn append(self: *JournalWriter, operation: Operation) !void {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.ended) return error.AlreadyEnded;
        try validateContract(self.contract);
        var next = self.state;
        next.operation_limit = self.contract.operation_limit;
        next.macro_version = self.contract.macro_version;
        try next.accept(operation);
        try self.header();
        try writeRow(self.sink, JournalEntry{ .operation = operation });
        self.state = next;
    }
    pub fn finish(self: *JournalWriter) !void {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.ended) return error.AlreadyEnded;
        try self.header();
        try writeRow(self.sink, JournalEntry{ .terminal = self.state.terminal() });
        self.ended = true;
    }
};
pub const ClockReader = struct {
    source: Source,
    scratch: [max_row_bytes]u8 = undefined,
    consumed: u64 = 0,
    worker_operation: u64 = 0,
    ended: bool = false,
    failure: ?anyerror = null,
    pub fn take(self: *ClockReader, stage: stream.WorkerClockStage, job: u64) !stream.OfflineClockSample {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.ended or self.worker_operation == 0) return error.UnexpectedClock;
        const entry = try readRow(ClockEntry, self.source, &self.scratch) orelse return error.MissingClock;
        if (entry != .sample) return error.MissingClock;
        const sample = entry.sample;
        if (sample.worker_operation != self.worker_operation or sample.stage != stage or sample.job != job) return error.ClockIdentity;
        self.consumed = std.math.add(u64, self.consumed, 1) catch return error.ClockCountOverflow;
        return .{ .value = sample.value, .available = sample.available, .error_code = sample.error_code };
    }
    pub fn checkpoint(_: *anyopaque, _: stream.OfflineCheckpoint) void {}
    pub fn clock(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64) stream.OfflineClockSample {
        const self: *ClockReader = @ptrCast(@alignCast(raw));
        return self.take(stage, job) catch .{ .value = 0, .available = false, .error_code = @intFromEnum(stream.WorkerExternalError.clock_failure) };
    }
    pub fn hooks(self: *ClockReader) stream.OfflineReplayHooks { return .{ .context = self, .checkpoint = checkpoint, .clock = clock }; }
    pub fn finish(self: *ClockReader) !void {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.ended) return error.AlreadyEnded;
        const entry = try readRow(ClockEntry, self.source, &self.scratch) orelse return error.MissingClockTerminal;
        if (entry != .terminal) return error.ExtraClock;
        if (entry.terminal != self.consumed) return error.ClockCount;
        try eof(self.source);
        self.ended = true;
    }
};
/// Shared boundary guard detects overlap; it does not authenticate threads or
/// authorize effects. A violation is recording failure, never engine rollback.
pub const SerialGuard = struct {
    active: std.atomic.Value(u8) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    pub fn begin(self: *SerialGuard, role: order.Role) void {
        if (self.active.cmpxchgStrong(0, @intFromEnum(role) + 1, .acq_rel, .acquire) != null) self.failed.store(true, .release);
    }
    pub fn end(self: *SerialGuard, role: order.Role) void {
        if (self.active.cmpxchgStrong(@intFromEnum(role) + 1, 0, .acq_rel, .acquire) != null) self.failed.store(true, .release);
    }
};
/// A bounded observation of exactly one Worker and one Render interval. The
/// caller keeps Control outside the entire pair and waits for both real calls
/// to return before finishPair. This guard never waits or schedules either role.
pub const PairGuard = struct {
    const open: u8 = 1;
    const worker_started: u8 = 2;
    const render_started: u8 = 4;
    const worker_ended: u8 = 8;
    const render_ended: u8 = 16;
    const overlapped: u8 = 32;
    const complete: u8 = open | worker_started | render_started | worker_ended | render_ended;

    state: std.atomic.Value(u8) = .init(0),
    pairs_started: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    pub fn beginPair(self: *PairGuard) !void {
        if (self.failed.load(.acquire)) return error.PairGuardFailed;
        errdefer self.failed.store(true, .release);
        if (self.state.cmpxchgStrong(0, open, .acq_rel, .acquire) != null) return error.PairGuardOrder;
        const count = self.pairs_started.load(.acquire);
        const next = std.math.add(u64, count, 1) catch return error.PairGuardCountOverflow;
        if (self.pairs_started.cmpxchgStrong(count, next, .acq_rel, .acquire) != null) return error.PairGuardOrder;
    }
    pub fn active(self: *const PairGuard) u8 {
        const state = self.state.load(.acquire);
        var count: u8 = 0;
        if (state & worker_started != 0 and state & worker_ended == 0) count += 1;
        if (state & render_started != 0 and state & render_ended == 0) count += 1;
        return count;
    }
    pub fn begin(self: *PairGuard, role: order.Role) void {
        if (self.failed.load(.acquire)) return;
        const started: u8 = switch (role) {
            .worker => worker_started,
            .render => render_started,
            .control => { self.failed.store(true, .release); return; },
        };
        const ended: u8 = if (role == .worker) worker_ended else render_ended;
        const other_started: u8 = if (role == .worker) render_started else worker_started;
        const other_ended: u8 = if (role == .worker) render_ended else worker_ended;
        const previous = self.state.fetchOr(started, .acq_rel);
        if (previous & open == 0 or previous & (started | ended) != 0) {
            self.failed.store(true, .release);
            return;
        }
        if (previous & other_started != 0 and previous & other_ended == 0) _ = self.state.fetchOr(overlapped, .acq_rel);
    }
    pub fn end(self: *PairGuard, role: order.Role) void {
        if (self.failed.load(.acquire)) return;
        const ended: u8 = switch (role) {
            .worker => worker_ended,
            .render => render_ended,
            .control => { self.failed.store(true, .release); return; },
        };
        const started: u8 = if (role == .worker) worker_started else render_started;
        const previous = self.state.fetchOr(ended, .acq_rel);
        if (previous & open == 0 or previous & started == 0 or previous & ended != 0) self.failed.store(true, .release);
    }
    pub fn finishPair(self: *PairGuard) !bool {
        if (self.failed.load(.acquire)) return error.PairGuardFailed;
        errdefer self.failed.store(true, .release);
        const state = self.state.load(.acquire);
        if (state != complete and state != (complete | overlapped)) return error.PairGuardOrder;
        if (self.state.cmpxchgStrong(state, 0, .acq_rel, .acquire) != null) return error.PairGuardOrder;
        return state & overlapped != 0;
    }
};
pub const ByteComparator = struct {
    source: Source,
    expected_bytes: u64,
    compared: u64 = 0,
    scratch: [4096]u8 = undefined,
    failure: ?anyerror = null,
    pub fn consume(self: *ByteComparator, actual: []const u8) !void {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (actual.len > self.expected_bytes - self.compared) return error.ExtraActualBytes;
        var cursor: usize = 0;
        while (cursor < actual.len) {
            const count = @min(self.scratch.len, actual.len - cursor);
            try exact(self.source, self.scratch[0..count]);
            if (!std.mem.eql(u8, self.scratch[0..count], actual[cursor..][0..count])) return error.ByteMismatch;
            self.compared += count;
            cursor += count;
        }
    }
    pub fn finish(self: *ByteComparator) !void {
        if (self.failure) |err| return err;
        errdefer |err| self.failure = err;
        if (self.compared != self.expected_bytes) return error.MissingActualBytes;
        try eof(self.source);
    }
};

const Memory = struct {
    bytes: [4096]u8 = undefined,
    length: usize = 0,
    cursor: usize = 0,
    fn write(raw: *anyopaque, bytes: []const u8) !usize {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (bytes.len > self.bytes.len - self.length) return error.TestCapacity;
        @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
        return bytes.len;
    }
    fn read(raw: *anyopaque, out: []u8) !usize {
        const self: *Memory = @ptrCast(@alignCast(raw));
        const count = @min(out.len, self.length - self.cursor);
        @memcpy(out[0..count], self.bytes[self.cursor..][0..count]);
        self.cursor += count;
        return count;
    }
    fn sink(self: *Memory) Sink { return .{ .context = self, .write = write }; }
    fn source(self: *Memory) Source { return .{ .context = self, .read = read }; }
};
test "serial adapter operation arguments and strict terminal roundtrip" {
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink() };
    const operation: Operation = .{ .sequence = 1, .role_operation = 1, .arguments = .{ .render = .{ .frames = 64, .channels = 2 } }, .frame_before = 0, .frame_after = 64, .returned = null, .error_code = 0 };
    try writer.append(operation);
    try writer.finish();
    var reader: JournalReader = .{ .source = memory.source() };
    try std.testing.expect(std.meta.eql(operation, (try reader.next()).?));
    try std.testing.expect(try reader.next() == null);
    try std.testing.expect(reader.ended);
}
test "serial adapter rejects omitted terminal and extra bytes without skipping" {
    var memory: Memory = .{};
    const operation: Operation = .{ .sequence = 1, .role_operation = 1, .arguments = .worker, .frame_before = 0, .frame_after = 0, .returned = 0, .error_code = 0 };
    var writer: JournalWriter = .{ .sink = memory.sink() };
    try writer.append(operation);
    var reader: JournalReader = .{ .source = memory.source() };
    _ = try reader.next();
    try std.testing.expectError(error.MissingOperationTerminal, reader.next());
    try std.testing.expectError(error.MissingOperationTerminal, reader.next());
    try writer.finish();
    _ = try memory.sink().write(&memory, "x");
    memory.cursor = 0;
    reader = .{ .source = memory.source() };
    _ = try reader.next();
    try std.testing.expectError(error.ExtraBytes, reader.next());
}
test "serial adapter raw clock matches operation stage job and rejects missing or extra" {
    var memory: Memory = .{};
    try writeRow(memory.sink(), ClockEntry{ .sample = .{ .worker_operation = 3, .stage = .begin, .job = 7, .value = 123, .available = true, .error_code = 0 } });
    try writeRow(memory.sink(), ClockEntry{ .terminal = 1 });
    var reader: ClockReader = .{ .source = memory.source(), .worker_operation = 3 };
    const sample = try reader.take(.begin, 7);
    try std.testing.expectEqual(@as(u64, 123), sample.value);
    try reader.finish();
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = 2 };
    try std.testing.expectError(error.ClockIdentity, reader.take(.begin, 7));
    try std.testing.expectError(error.ClockIdentity, reader.finish());
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = 3 };
    try std.testing.expectError(error.ExtraClock, reader.finish());
}
test "serial adapter overlap and byte mismatch remain sticky" {
    var guard: SerialGuard = .{};
    guard.begin(.control);
    guard.begin(.worker);
    guard.end(.control);
    try std.testing.expect(guard.failed.load(.acquire));
    var memory: Memory = .{};
    _ = try Memory.write(&memory, "abc");
    var comparator: ByteComparator = .{ .source = memory.source(), .expected_bytes = 3 };
    try comparator.consume("a");
    try std.testing.expectError(error.ByteMismatch, comparator.consume("x"));
    try std.testing.expectError(error.ByteMismatch, comparator.finish());
}

fn testOperation(arguments: Arguments, returned: ?u64) Operation {
    return .{
        .sequence = 1,
        .role_operation = 1,
        .arguments = arguments,
        .frame_before = 0,
        .frame_after = switch (arguments) { .render => |value| value.frames, .worker_render => |value| value.frames, else => 0 },
        .returned = returned,
        .error_code = 0,
    };
}
fn expectRejectedOperation(expected: anyerror, operation: Operation) !void {
    try expectRejectedOperationFor(macro_contract, expected, operation);
}
fn expectRejectedOperationFor(contract: MacroContract, expected: anyerror, operation: Operation) !void {
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink(), .contract = contract };
    try std.testing.expectError(expected, writer.append(operation));
    try std.testing.expectError(expected, writer.finish());
    try std.testing.expectEqual(@as(u64, 0), writer.state.operations);
    try std.testing.expectEqual(@as(usize, 0), memory.length);
    // Construct malformed input without relying on the validating writer.
    try writeRow(memory.sink(), JournalEntry{ .header = contract });
    try writeRow(memory.sink(), JournalEntry{ .operation = operation });
    var reader: JournalReader = .{ .source = memory.source(), .contract = contract };
    try std.testing.expectError(expected, reader.next());
    try std.testing.expectError(expected, reader.next());
    try std.testing.expectEqual(@as(u64, 0), reader.state.operations);
}
fn expectJournalFailure(expected: anyerror, entries: []const JournalEntry) !void {
    var memory: Memory = .{};
    for (entries) |entry| try writeRow(memory.sink(), entry);
    var reader: JournalReader = .{ .source = memory.source() };
    try std.testing.expectError(expected, reader.next());
    try std.testing.expectError(expected, reader.next());
}
test "serial adapter uses stable failures and only permits failed starts" {
    try std.testing.expectEqual(@as(u32, 0), try failureCode(null));
    try std.testing.expectEqual(@as(u32, 1), try failureCode(error.InvalidState));
    try std.testing.expectEqual(@as(u32, 2), try failureCode(error.InvalidMusicGraph));
    try std.testing.expectError(error.UnsupportedOperationFailure, failureCode(error.OtherFailure));
    for ([_]u32{ 1, 2 }) |code| {
        var operation = testOperation(.{ .start = .{ .state = 1 } }, null);
        operation.error_code = code;
        var state: JournalState = .{};
        try state.accept(operation);
        operation.returned = 1;
        try expectRejectedOperation(error.FailedResultShape, operation);
        operation = testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, null);
        operation.error_code = code;
        try expectRejectedOperation(error.UnsupportedOperationFailure, operation);
        operation = testOperation(.worker, null);
        operation.error_code = code;
        try expectRejectedOperation(error.UnsupportedOperationFailure, operation);
        operation = testOperation(.{ .tick = .{ .limit = 4 } }, null);
        operation.error_code = code;
        try expectRejectedOperation(error.UnsupportedOperationFailure, operation);
        operation = testOperation(.{ .stop = .emergency_ramp }, null);
        operation.error_code = code;
        try expectRejectedOperation(error.UnsupportedOperationFailure, operation);
    }
    var unsupported = testOperation(.{ .start = .{ .state = 1 } }, null);
    unsupported.error_code = 3;
    try expectRejectedOperation(error.UnsupportedOperationFailure, unsupported);
}
test "serial adapter validates supported result shapes" {
    const valid = [_]Operation{
        testOperation(.worker, 0),
        testOperation(.worker, 1),
        testOperation(.{ .tick = .{ .limit = 4 } }, 0),
        testOperation(.{ .tick = .{ .limit = 4 } }, 4),
        testOperation(.{ .start = .{ .state = 1 } }, 1),
        testOperation(.{ .stop = .emergency_ramp }, 1),
        testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, null),
    };
    for (valid) |operation| {
        var state: JournalState = .{};
        try state.accept(operation);
    }
    const invalid = [_]Operation{
        testOperation(.worker, null),
        testOperation(.worker, 2),
        testOperation(.{ .tick = .{ .limit = 4 } }, null),
        testOperation(.{ .tick = .{ .limit = 4 } }, 5),
        testOperation(.{ .start = .{ .state = 1 } }, null),
        testOperation(.{ .start = .{ .state = 1 } }, 0),
        testOperation(.{ .stop = .emergency_ramp }, null),
        testOperation(.{ .stop = .emergency_ramp }, 0),
        testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, 64),
    };
    for (invalid) |operation| try expectRejectedOperation(error.OperationResultShape, operation);
}
test "serial adapter rejects sequence boundaries and checked render overflow" {
    var operation = testOperation(.worker, 0);
    operation.sequence = 2;
    try expectRejectedOperation(error.OperationSequence, operation);
    operation = testOperation(.worker, 0);
    operation.role_operation = 2;
    try expectRejectedOperation(error.OperationBoundary, operation);
    operation = testOperation(.worker, 0);
    operation.frame_before = 1;
    operation.frame_after = 1;
    try expectRejectedOperation(error.OperationBoundary, operation);
    operation = testOperation(.worker, 0);
    operation.frame_after = 1;
    try expectRejectedOperation(error.NonRenderFrameAdvance, operation);
    operation = testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, null);
    operation.frame_after = 63;
    try expectRejectedOperation(error.RenderFrameAdvance, operation);
    operation.frame_before = std.math.maxInt(u64) - 63;
    operation.frame_after = std.math.maxInt(u64);
    var state: JournalState = .{ .frame = operation.frame_before };
    try std.testing.expectError(error.RenderFrameOverflow, state.accept(operation));
    try std.testing.expectEqual(@as(u64, 0), state.operations);
    state = .{ .operations = max_operations };
    operation = testOperation(.worker, 0);
    operation.sequence = max_operations + 1;
    try std.testing.expectError(error.OperationSequence, state.accept(operation));
}
test "serial adapter requires one exact versioned journal header" {
    try expectJournalFailure(error.MissingJournalHeader, &.{});
    try expectJournalFailure(error.MissingJournalHeader, &.{.{ .operation = testOperation(.worker, 0) }});
    try expectJournalFailure(error.MissingJournalHeader, &.{.{ .terminal = .{ .operations = 0, .role_operations = @splat(0) } }});
    try expectJournalFailure(error.UnsupportedJournalSchema, &.{.{ .header = .{ .schema_version = 3 } }});
    try expectJournalFailure(error.UnsupportedMacroVersion, &.{.{ .header = .{ .macro_version = 2 } }});
    try expectJournalFailure(error.UnsupportedMacroContract, &.{.{ .header = .{ .operation_limit = max_operations + 1 } }});
    try expectJournalFailure(error.UnexpectedJournalHeader, &.{ .{ .header = macro_contract }, .{ .header = macro_contract } });
    try expectJournalFailure(error.MissingOperationTerminal, &.{.{ .header = macro_contract }});
    try expectJournalFailure(error.OperationTerminalMismatch, &.{ .{ .header = macro_contract }, .{ .terminal = .{ .operations = 1, .role_operations = @splat(0) } } });
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink() };
    try writer.finish();
    var scratch: [max_row_bytes]u8 = undefined;
    const header = (try readRow(JournalEntry, memory.source(), &scratch)).?;
    try std.testing.expect(header == .header);
    try std.testing.expect(std.meta.eql(macro_contract, header.header));
    memory.cursor = 0;
    var reader: JournalReader = .{ .source = memory.source() };
    try std.testing.expect(try reader.next() == null);
    try std.testing.expect(reader.ended);
}
test "serial adapter clock missing count identity overflow and trailing errors are sticky" {
    var memory: Memory = .{};
    var reader: ClockReader = .{ .source = memory.source(), .worker_operation = 3 };
    try std.testing.expectError(error.MissingClock, reader.take(.begin, 7));
    try std.testing.expectError(error.MissingClock, reader.finish());
    reader = .{ .source = memory.source() };
    try std.testing.expectError(error.MissingClockTerminal, reader.finish());
    try std.testing.expectError(error.MissingClockTerminal, reader.take(.begin, 7));
    try writeRow(memory.sink(), ClockEntry{ .terminal = 1 });
    reader = .{ .source = memory.source() };
    try std.testing.expectError(error.ClockCount, reader.finish());
    try std.testing.expectError(error.ClockCount, reader.finish());
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = 3 };
    try std.testing.expectError(error.MissingClock, reader.take(.begin, 7));
    try std.testing.expectError(error.MissingClock, reader.take(.begin, 7));
    memory = .{};
    try writeRow(memory.sink(), ClockEntry{ .sample = .{ .worker_operation = 3, .stage = .begin, .job = 7, .value = 123, .available = true, .error_code = 0 } });
    const requests = [_]struct { worker: u64, stage: stream.WorkerClockStage, job: u64 }{
        .{ .worker = 2, .stage = .begin, .job = 7 },
        .{ .worker = 3, .stage = .end, .job = 7 },
        .{ .worker = 3, .stage = .begin, .job = 8 },
    };
    for (requests) |request| {
        memory.cursor = 0;
        reader = .{ .source = memory.source(), .worker_operation = request.worker };
        try std.testing.expectError(error.ClockIdentity, reader.take(request.stage, request.job));
        try std.testing.expectError(error.ClockIdentity, reader.finish());
    }
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = 3, .consumed = std.math.maxInt(u64) };
    try std.testing.expectError(error.ClockCountOverflow, reader.take(.begin, 7));
    try std.testing.expectError(error.ClockCountOverflow, reader.finish());
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), reader.consumed);
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = 3 };
    _ = try reader.take(.begin, 7);
    try std.testing.expectError(error.MissingClockTerminal, reader.finish());
    try std.testing.expectError(error.MissingClockTerminal, reader.finish());
    memory = .{};
    try writeRow(memory.sink(), ClockEntry{ .terminal = 0 });
    _ = try Memory.write(&memory, "x");
    reader = .{ .source = memory.source() };
    try std.testing.expectError(error.ExtraBytes, reader.finish());
    try std.testing.expectError(error.ExtraBytes, reader.finish());
}
test "serial adapter missing and extra expected or actual bytes remain sticky" {
    var memory: Memory = .{};
    _ = try Memory.write(&memory, "ab");
    var comparator: ByteComparator = .{ .source = memory.source(), .expected_bytes = 3 };
    try std.testing.expectError(error.Truncated, comparator.consume("abc"));
    try std.testing.expectError(error.Truncated, comparator.finish());
    memory = .{};
    _ = try Memory.write(&memory, "abcd");
    comparator = .{ .source = memory.source(), .expected_bytes = 3 };
    try comparator.consume("abc");
    try std.testing.expectError(error.ExtraBytes, comparator.finish());
    try std.testing.expectError(error.ExtraBytes, comparator.consume(""));
    memory.cursor = 0;
    comparator = .{ .source = memory.source(), .expected_bytes = 3 };
    try comparator.consume("ab");
    try std.testing.expectError(error.MissingActualBytes, comparator.finish());
    try std.testing.expectError(error.MissingActualBytes, comparator.consume("c"));
    memory.cursor = 0;
    comparator = .{ .source = memory.source(), .expected_bytes = 3 };
    try std.testing.expectError(error.ExtraActualBytes, comparator.consume("abcd"));
    try std.testing.expectError(error.ExtraActualBytes, comparator.finish());
}

test "serial adapter binds short and original ten second recipe caps" {
    const short = try contractForTarget(recipe_target_frames);
    const long = try contractForTarget(recipe_long_target_frames);
    try std.testing.expectEqual(@as(u64, 27246), short.operation_limit);
    try std.testing.expectEqual(@as(u64, 411178), long.operation_limit);
    try std.testing.expectError(error.UnsupportedSerialRecipe, contractForTarget(480001));
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink(), .contract = long };
    try writer.append(testOperation(.worker, 0));
    try writer.finish();
    var wrong: JournalReader = .{ .source = memory.source() };
    try std.testing.expectError(error.UnsupportedMacroContract, wrong.next());
    memory.cursor = 0;
    var reader: JournalReader = .{ .source = memory.source(), .contract = long };
    _ = try reader.next();
    try std.testing.expectEqual(long.operation_limit, reader.state.operation_limit);
    try std.testing.expect(try reader.next() == null);
}


test "serial adapter transition recipe is explicit and rejects old recipe state arguments" {
    const contract = transitionContract();
    try validateContract(contract);
    try std.testing.expectEqual(@as(u16, 2), contract.macro_version);
    try std.testing.expectEqual(@as(u64, 400384), contract.target_frames);
    try std.testing.expectError(error.UnsupportedSerialRecipe, contractForTarget(contract.target_frames));
    const operation = testOperation(.{ .set_state = .{ .state = 42, .priority = 0 } }, 2);
    try expectRejectedOperation(error.UnsupportedRecipeArguments, operation);
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink(), .contract = contract };
    try writer.append(operation);
    try writer.finish();
    var reader: JournalReader = .{ .source = memory.source(), .contract = contract };
    try std.testing.expect(std.meta.eql(operation, (try reader.next()).?));
    try std.testing.expect(try reader.next() == null);
    memory.cursor = 0;
    var old: JournalReader = .{ .source = memory.source() };
    try std.testing.expectError(error.UnsupportedMacroVersion, old.next());
    var wrong = contract;
    wrong.target_frames -= 64;
    try std.testing.expectError(error.UnsupportedMacroContract, validateContract(wrong));
}

test "paired adapter contract is explicit and old recipes reject paired rows before writing" {
    const contract = pairedContract();
    try validateContract(contract);
    try std.testing.expectEqual(@as(u16, 2), contract.schema_version);
    try std.testing.expectEqual(@as(u16, 3), contract.macro_version);
    try std.testing.expectEqual(@as(u64, recipe_target_frames), contract.target_frames);
    try std.testing.expectEqual(@as(u64, 40814), contract.operation_limit);
    try std.testing.expectEqual(@as(u8, 7), @intFromEnum(ArgumentsTag.worker_render));
    const pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 1 } }, 1);
    try std.testing.expectEqual(order.Role.render, pair.arguments.role());
    try expectRejectedOperationFor(macro_contract, error.UnsupportedRecipeArguments, pair);
    try expectRejectedOperationFor(transitionContract(), error.UnsupportedRecipeArguments, pair);
    try expectRejectedOperationFor(contract, error.UnsupportedRecipeArguments, testOperation(.{ .set_state = .{ .state = 42, .priority = 0 } }, 1));
    var wrong = contract;
    wrong.target_frames = recipe_long_target_frames;
    try std.testing.expectError(error.UnsupportedMacroContract, validateContract(wrong));
    wrong = contract;
    wrong.operation_limit += 1;
    try std.testing.expectError(error.UnsupportedMacroContract, validateContract(wrong));
    for ([_]u16{ 0, 5, std.math.maxInt(u16) }) |version| {
        wrong = macro_contract;
        wrong.macro_version = version;
        try std.testing.expectError(error.UnsupportedMacroVersion, validateContract(wrong));
        var memory: Memory = .{};
        var writer: JournalWriter = .{ .sink = memory.sink(), .contract = wrong };
        try std.testing.expectError(error.UnsupportedMacroVersion, writer.append(testOperation(.worker, 0)));
        try std.testing.expectError(error.UnsupportedMacroVersion, writer.finish());
        try std.testing.expectEqual(@as(usize, 0), memory.length);
        var reader: JournalReader = .{ .source = memory.source(), .contract = wrong };
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
        try std.testing.expectEqual(@as(usize, 0), memory.cursor);
    }
}

test "paired transition contract preserves exact earlier identities and finite operation caps" {
    const short = try contractForTarget(recipe_target_frames);
    const long = try contractForTarget(recipe_long_target_frames);
    const transition = transitionContract();
    const paired = pairedContract();
    const contract = pairedTransitionContract();
    try std.testing.expect(std.meta.eql(macro_contract, short));
    try std.testing.expectEqual(@as(u64, 27246), short.operation_limit);
    try std.testing.expectEqual(@as(u64, 411178), long.operation_limit);
    try std.testing.expectEqual(@as(u64, 345248), transition.operation_limit);
    try std.testing.expectEqual(@as(u64, 40814), paired.operation_limit);
    try std.testing.expectEqual(@as(u64, 676816), contract.operation_limit);
    try std.testing.expectEqual(@as(u16, 2), contract.schema_version);
    try std.testing.expectEqual(@as(u16, 4), contract.macro_version);
    try std.testing.expectEqual(@as(u64, 384000), recipe_transition_source_frames);
    try std.testing.expectEqual(@as(u64, 16384), recipe_transition_target_frames);
    try std.testing.expectEqual(@as(u64, 400384), contract.target_frames);
    try std.testing.expectEqual(@as(u64, 12512), contract.target_frames / paired_quantum);
    try std.testing.expectEqual(@as(u64, 53), @as(u64, streaming.release_profile.job_capacity) + 5);
    try std.testing.expectEqual(@as(u64, 4 + (128 + 12512 + 2 + 128) * 53 + 2), contract.operation_limit);
    try std.testing.expectEqualStrings("paired-original-cue-transition", paired_transition_recipe_name);
    const contracts = [_]MacroContract{ short, long, transition, paired, contract };
    for (contracts, [_]bool{ false, false, false, true, true }, [_]bool{ false, false, true, false, true }) |candidate, paired_expected, transition_expected| {
        try validateContract(candidate);
        try std.testing.expectEqual(paired_expected, isPairedContract(candidate));
        try std.testing.expectEqual(transition_expected, isTransitionContract(candidate));
    }
    try std.testing.expectError(error.UnsupportedSerialRecipe, contractForTarget(contract.target_frames));
}

test "paired transition rejects altered contracts before reading or writing and cross version headers" {
    const contract = pairedTransitionContract();
    var altered = [_]MacroContract{contract} ** 7;
    altered[0].schema_version += 1;
    altered[1].target_frames = recipe_target_frames;
    altered[2].target_frames = recipe_transition_source_frames;
    altered[3].target_frames += paired_quantum;
    altered[4].operation_limit -= 1;
    altered[5].operation_limit += 1;
    altered[6].operation_limit = transitionContract().operation_limit;
    for (altered) |wrong| {
        try std.testing.expectError(error.UnsupportedMacroContract, validateContract(wrong));
        var memory: Memory = .{};
        var writer: JournalWriter = .{ .sink = memory.sink(), .contract = wrong };
        try std.testing.expectError(error.UnsupportedMacroContract, writer.append(testOperation(.worker, 0)));
        try std.testing.expectError(error.UnsupportedMacroContract, writer.finish());
        try std.testing.expectEqual(@as(usize, 0), memory.length);
        var reader: JournalReader = .{ .source = memory.source(), .contract = wrong };
        try std.testing.expectError(error.UnsupportedMacroContract, reader.next());
        try std.testing.expectError(error.UnsupportedMacroContract, reader.next());
        try std.testing.expectEqual(@as(usize, 0), memory.cursor);
        // A valid requested contract must also reject an altered wire header.
        try writeRow(memory.sink(), JournalEntry{ .header = wrong });
        reader = .{ .source = memory.source(), .contract = contract };
        const expected = if (wrong.schema_version != contract.schema_version) error.UnsupportedJournalSchema else error.UnsupportedMacroContract;
        try std.testing.expectError(expected, reader.next());
        try std.testing.expectError(expected, reader.next());
    }
    for ([_]MacroContract{ macro_contract, try contractForTarget(recipe_long_target_frames), transitionContract(), pairedContract() }) |old| {
        var memory: Memory = .{};
        try writeRow(memory.sink(), JournalEntry{ .header = contract });
        var reader: JournalReader = .{ .source = memory.source(), .contract = old };
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
        memory = .{};
        try writeRow(memory.sink(), JournalEntry{ .header = old });
        reader = .{ .source = memory.source(), .contract = contract };
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
        try std.testing.expectError(error.UnsupportedMacroVersion, reader.next());
    }
}

test "paired transition roundtrip admits paired playback with serial lifecycle and state requests" {
    const contract = pairedTransitionContract();
    var operations = [_]Operation{
        testOperation(.{ .start = .{ .state = 99 } }, null),
        testOperation(.{ .tick = .{ .limit = 512 } }, 1),
        testOperation(.{ .start = .{ .state = 1 } }, 1),
        testOperation(.worker, 1),
        testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, null),
        testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 2 } }, 1),
        testOperation(.{ .set_state = .{ .state = 99, .priority = 0 } }, 2),
        testOperation(.{ .tick = .{ .limit = 512 } }, 1),
        testOperation(.{ .set_state = .{ .state = 42, .priority = 0 } }, 3),
        testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 3 } }, 0),
        testOperation(.{ .tick = .{ .limit = 512 } }, 1),
        testOperation(.{ .stop = .emergency_ramp }, 4),
    };
    operations[0].error_code = @intFromEnum(Failure.invalid_state);
    var role_operations: [3]u64 = @splat(0);
    var frame: u64 = 0;
    for (&operations, 0..) |*operation, i| {
        operation.sequence = i + 1;
        const role = @intFromEnum(operation.arguments.role());
        role_operations[role] += 1;
        operation.role_operation = role_operations[role];
        if (operation.arguments == .worker_render) role_operations[@intFromEnum(order.Role.worker)] += 1;
        operation.frame_before = frame;
        frame += operation.frame_after;
        operation.frame_after = frame;
    }
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink(), .contract = contract };
    for (operations) |operation| try writer.append(operation);
    try writer.finish();
    var reader: JournalReader = .{ .source = memory.source(), .contract = contract };
    for (operations) |operation| try std.testing.expect(std.meta.eql(operation, (try reader.next()).?));
    try std.testing.expect(try reader.next() == null);
    const terminal = reader.state.terminal();
    try std.testing.expectEqual(@as(u64, 12), terminal.operations);
    try std.testing.expectEqual(@as(u64, 3), terminal.role_operations[@intFromEnum(order.Role.worker)]);
    try std.testing.expectEqual(@as(u64, 3), terminal.role_operations[@intFromEnum(order.Role.render)]);
    try std.testing.expectEqual(@as(u64, 8), terminal.role_operations[@intFromEnum(order.Role.control)]);
    try std.testing.expectEqual(@as(u64, 128), reader.state.frame);
}

test "paired transition preserves state and pair argument admission negatives" {
    const contract = pairedTransitionContract();
    const state_request = testOperation(.{ .set_state = .{ .state = 42, .priority = 0 } }, 1);
    const pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 1 } }, 1);
    try expectRejectedOperationFor(macro_contract, error.UnsupportedRecipeArguments, state_request);
    try expectRejectedOperationFor(pairedContract(), error.UnsupportedRecipeArguments, state_request);
    try expectRejectedOperationFor(macro_contract, error.UnsupportedRecipeArguments, pair);
    try expectRejectedOperationFor(transitionContract(), error.UnsupportedRecipeArguments, pair);
    var bad = state_request;
    bad.arguments.set_state.state = 0;
    try expectRejectedOperationFor(contract, error.InvalidStateIdentity, bad);
    for ([_]?u64{ null, 0 }) |returned| {
        bad = state_request;
        bad.returned = returned;
        try expectRejectedOperationFor(contract, error.OperationResultShape, bad);
    }
    bad = state_request;
    bad.error_code = @intFromEnum(Failure.invalid_state);
    try expectRejectedOperationFor(contract, error.UnsupportedOperationFailure, bad);
    bad = pair;
    bad.arguments.worker_render.frames = 33;
    try expectRejectedOperationFor(contract, error.UnsupportedRenderArguments, bad);
    bad = pair;
    bad.arguments.worker_render.channels = 1;
    try expectRejectedOperationFor(contract, error.UnsupportedRenderArguments, bad);
    bad = pair;
    bad.arguments.worker_render.worker_operation = 2;
    try expectRejectedOperationFor(contract, error.OperationBoundary, bad);
    bad = pair;
    bad.returned = null;
    try expectRejectedOperationFor(contract, error.OperationResultShape, bad);
    bad = pair;
    bad.error_code = @intFromEnum(Failure.invalid_music_graph);
    try expectRejectedOperationFor(contract, error.UnsupportedOperationFailure, bad);
    bad = pair;
    bad.frame_after = 31;
    try expectRejectedOperationFor(contract, error.RenderFrameAdvance, bad);
}

test "paired transition accepts the exact last operation and rejects the next without mutation" {
    const contract = pairedTransitionContract();
    var state: JournalState = .{ .macro_version = contract.macro_version, .operation_limit = contract.operation_limit, .operations = contract.operation_limit - 1 };
    state.role_operations[@intFromEnum(order.Role.worker)] = contract.operation_limit - 1;
    var operation = testOperation(.worker, 0);
    operation.sequence = contract.operation_limit;
    operation.role_operation = contract.operation_limit;
    try state.accept(operation);
    try std.testing.expectEqual(@as(u64, 676816), state.operations);
    const before = state;
    operation.sequence += 1;
    operation.role_operation += 1;
    try std.testing.expectError(error.OperationSequence, state.accept(operation));
    try std.testing.expect(std.meta.eql(before, state));
}

test "paired adapter roundtrip accounts both roles with existing serial operations" {
    const contract = pairedContract();
    var memory: Memory = .{};
    var writer: JournalWriter = .{ .sink = memory.sink(), .contract = contract };
    const worker = testOperation(.worker, 1);
    var second_worker = worker;
    second_worker.sequence = 2;
    second_worker.role_operation = 2;
    var render = testOperation(.{ .render = .{ .frames = 64, .channels = 2 } }, null);
    render.sequence = 3;
    var first_pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 3 } }, 1);
    first_pair.sequence = 4;
    first_pair.role_operation = 2;
    first_pair.frame_before = 64;
    first_pair.frame_after = 96;
    var second_pair = first_pair;
    second_pair.sequence = 5;
    second_pair.role_operation = 3;
    second_pair.arguments.worker_render.worker_operation = 4;
    second_pair.frame_before = 96;
    second_pair.frame_after = 128;
    second_pair.returned = 0;
    var tick = testOperation(.{ .tick = .{ .limit = 4 } }, 1);
    tick.sequence = 6;
    tick.frame_before = 128;
    tick.frame_after = 128;
    const operations = [_]Operation{ worker, second_worker, render, first_pair, second_pair, tick };
    for (operations) |operation| try writer.append(operation);
    try writer.finish();
    var reader: JournalReader = .{ .source = memory.source(), .contract = contract };
    for (operations) |operation| try std.testing.expect(std.meta.eql(operation, (try reader.next()).?));
    try std.testing.expect(try reader.next() == null);
    const terminal = reader.state.terminal();
    try std.testing.expectEqual(@as(u64, 6), terminal.operations);
    try std.testing.expectEqual(@as(u64, 4), terminal.role_operations[@intFromEnum(order.Role.worker)]);
    try std.testing.expectEqual(@as(u64, 3), terminal.role_operations[@intFromEnum(order.Role.render)]);
    try std.testing.expectEqual(@as(u64, 1), terminal.role_operations[@intFromEnum(order.Role.control)]);
    try std.testing.expectEqual(@as(u64, 128), reader.state.frame);
    memory.cursor = 0;
    var old: JournalReader = .{ .source = memory.source() };
    try std.testing.expectError(error.UnsupportedMacroVersion, old.next());
}

test "paired adapter rejects missing extra repeated ordinals and incorrect terminal role counts" {
    const contract = pairedContract();
    var pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 1 } }, 1);
    for ([_]u64{ 0, 2, std.math.maxInt(u64) }) |ordinal| {
        pair.arguments.worker_render.worker_operation = ordinal;
        try expectRejectedOperationFor(contract, error.OperationBoundary, pair);
    }
    pair.arguments.worker_render.worker_operation = 1;
    var state: JournalState = .{ .macro_version = 3 };
    try state.accept(pair);
    var repeated = pair;
    repeated.sequence = 2;
    repeated.role_operation = 2;
    repeated.frame_before = 32;
    repeated.frame_after = 64;
    const before = state;
    try std.testing.expectError(error.OperationBoundary, state.accept(repeated));
    try std.testing.expect(std.meta.eql(before, state));
    repeated.arguments.worker_render.worker_operation = 3;
    try std.testing.expectError(error.OperationBoundary, state.accept(repeated));
    repeated.arguments.worker_render.worker_operation = 2;
    repeated.role_operation = 1;
    try std.testing.expectError(error.OperationBoundary, state.accept(repeated));
    repeated.role_operation = 3;
    try std.testing.expectError(error.OperationBoundary, state.accept(repeated));
    repeated.role_operation = 2;
    repeated.sequence = 3;
    try std.testing.expectError(error.OperationSequence, state.accept(repeated));
    for ([_]order.Role{ .worker, .render }) |role| {
        var memory: Memory = .{};
        try writeRow(memory.sink(), JournalEntry{ .header = contract });
        try writeRow(memory.sink(), JournalEntry{ .operation = pair });
        var terminal = state.terminal();
        terminal.role_operations[@intFromEnum(role)] = 0;
        try writeRow(memory.sink(), JournalEntry{ .terminal = terminal });
        var reader: JournalReader = .{ .source = memory.source(), .contract = contract };
        _ = try reader.next();
        try std.testing.expectError(error.OperationTerminalMismatch, reader.next());
        try std.testing.expectError(error.OperationTerminalMismatch, reader.next());
    }
}

test "paired adapter keeps render boundaries boolean results and failures strict" {
    const contract = pairedContract();
    const pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 1 } }, 1);
    for ([_]u32{ 0, 33, 64, std.math.maxInt(u32) }) |frames| {
        var bad = pair;
        bad.arguments.worker_render.frames = frames;
        try expectRejectedOperationFor(contract, error.UnsupportedRenderArguments, bad);
    }
    for ([_]u8{ 0, 1, 3, std.math.maxInt(u8) }) |channels| {
        var bad = pair;
        bad.arguments.worker_render.channels = channels;
        try expectRejectedOperationFor(contract, error.UnsupportedRenderArguments, bad);
    }
    for ([_]?u64{ null, 2, std.math.maxInt(u64) }) |returned| {
        var bad = pair;
        bad.returned = returned;
        try expectRejectedOperationFor(contract, error.OperationResultShape, bad);
    }
    for ([_]u32{ 1, 2, 3, std.math.maxInt(u32) }) |code| {
        var bad = pair;
        bad.error_code = code;
        try expectRejectedOperationFor(contract, error.UnsupportedOperationFailure, bad);
    }
    for ([_]u64{ 0, 31, 33 }) |frame_after| {
        var bad = pair;
        bad.frame_after = frame_after;
        try expectRejectedOperationFor(contract, error.RenderFrameAdvance, bad);
    }
    var bad = pair;
    bad.frame_before = 1;
    try expectRejectedOperationFor(contract, error.OperationBoundary, bad);
    bad = pair;
    bad.frame_before = std.math.maxInt(u64) - 31;
    bad.frame_after = std.math.maxInt(u64);
    var state: JournalState = .{ .macro_version = 3, .frame = bad.frame_before };
    try std.testing.expectError(error.RenderFrameOverflow, state.accept(bad));
    try std.testing.expectEqual(@as(u64, 0), state.operations);
    for ([_]order.Role{ .worker, .render }) |role| {
        state = .{ .macro_version = 3 };
        state.role_operations[@intFromEnum(role)] = std.math.maxInt(u64);
        try std.testing.expectError(error.OperationBoundary, state.accept(pair));
        try std.testing.expectEqual(@as(u64, 0), state.operations);
    }
    state = .{ .macro_version = 3, .operation_limit = contract.operation_limit, .operations = contract.operation_limit };
    bad = pair;
    bad.sequence = contract.operation_limit + 1;
    try std.testing.expectError(error.OperationSequence, state.accept(bad));
}

test "pair guard witnesses either interval order and resets only after both ends" {
    var guard: PairGuard = .{};
    for ([_]order.Role{ .worker, .render }) |first| {
        const second: order.Role = if (first == .worker) .render else .worker;
        for ([_]bool{ false, true }) |crossed| {
            try guard.beginPair();
            try std.testing.expectEqual(@as(u8, 0), guard.active());
            guard.begin(first);
            try std.testing.expectEqual(@as(u8, 1), guard.active());
            guard.begin(second);
            try std.testing.expectEqual(@as(u8, 2), guard.active());
            guard.end(if (crossed) first else second);
            try std.testing.expectEqual(@as(u8, 1), guard.active());
            guard.end(if (crossed) second else first);
            try std.testing.expectEqual(@as(u8, 0), guard.active());
            try std.testing.expect(try guard.finishPair());
            try std.testing.expect(!guard.failed.load(.acquire));
        }
    }
    try std.testing.expectEqual(@as(u64, 4), guard.pairs_started.load(.acquire));
}

test "pair guard reports nonoverlap without inventing concurrency" {
    var guard: PairGuard = .{};
    for ([_]order.Role{ .worker, .render }) |first| {
        const second: order.Role = if (first == .worker) .render else .worker;
        try guard.beginPair();
        guard.begin(first);
        guard.end(first);
        guard.begin(second);
        guard.end(second);
        try std.testing.expect(!try guard.finishPair());
        try std.testing.expect(!guard.failed.load(.acquire));
    }
}

fn expectPairGuardFailed(guard: *PairGuard) !void {
    try std.testing.expect(guard.failed.load(.acquire));
    try std.testing.expectError(error.PairGuardFailed, guard.beginPair());
    try std.testing.expectError(error.PairGuardFailed, guard.finishPair());
}

test "pair guard rejects missing pair control and repeated or out of order role boundaries" {
    for ([_]order.Role{ .worker, .render, .control }) |role| {
        var guard: PairGuard = .{};
        guard.begin(role);
        try expectPairGuardFailed(&guard);
        guard = .{};
        guard.end(role);
        try expectPairGuardFailed(&guard);
    }
    for ([_]order.Role{ .worker, .render }) |role| {
        var guard: PairGuard = .{};
        try guard.beginPair();
        guard.end(role);
        try expectPairGuardFailed(&guard);
        guard = .{};
        try guard.beginPair();
        guard.begin(role);
        guard.begin(role);
        try expectPairGuardFailed(&guard);
        guard = .{};
        try guard.beginPair();
        guard.begin(role);
        guard.end(role);
        guard.begin(role);
        try expectPairGuardFailed(&guard);
        guard = .{};
        try guard.beginPair();
        guard.begin(role);
        guard.end(role);
        guard.end(role);
        try expectPairGuardFailed(&guard);
    }
    var guard: PairGuard = .{};
    try guard.beginPair();
    guard.begin(.worker);
    guard.begin(.control);
    try expectPairGuardFailed(&guard);
    guard = .{};
    try guard.beginPair();
    guard.end(.control);
    try expectPairGuardFailed(&guard);
}

test "pair guard requires exactly one completed pair and checked pair counter" {
    var guard: PairGuard = .{};
    try std.testing.expectError(error.PairGuardOrder, guard.finishPair());
    try expectPairGuardFailed(&guard);
    guard = .{};
    try guard.beginPair();
    try std.testing.expectError(error.PairGuardOrder, guard.beginPair());
    try expectPairGuardFailed(&guard);
    guard = .{};
    try guard.beginPair();
    try std.testing.expectError(error.PairGuardOrder, guard.finishPair());
    try expectPairGuardFailed(&guard);
    for ([_]order.Role{ .worker, .render }) |role| {
        guard = .{};
        try guard.beginPair();
        guard.begin(role);
        guard.end(role);
        try std.testing.expectError(error.PairGuardOrder, guard.finishPair());
        try expectPairGuardFailed(&guard);
        guard = .{};
        try guard.beginPair();
        guard.begin(.worker);
        guard.begin(.render);
        guard.end(role);
        try std.testing.expectError(error.PairGuardOrder, guard.finishPair());
        try expectPairGuardFailed(&guard);
    }
    guard = .{};
    guard.pairs_started.store(std.math.maxInt(u64), .release);
    try std.testing.expectError(error.PairGuardCountOverflow, guard.beginPair());
    try expectPairGuardFailed(&guard);
    try std.testing.expectEqual(std.math.maxInt(u64), guard.pairs_started.load(.acquire));
}

test "paired adapter clock still binds real Worker ordinal stage and job" {
    const pair = testOperation(.{ .worker_render = .{ .frames = paired_quantum, .channels = 2, .worker_operation = 3 } }, 1);
    var memory: Memory = .{};
    try writeRow(memory.sink(), ClockEntry{ .sample = .{ .worker_operation = pair.arguments.worker_render.worker_operation, .stage = .begin, .job = 7, .value = 100, .available = true, .error_code = 0 } });
    try writeRow(memory.sink(), ClockEntry{ .sample = .{ .worker_operation = pair.arguments.worker_render.worker_operation, .stage = .end, .job = 7, .value = 200, .available = true, .error_code = 0 } });
    try writeRow(memory.sink(), ClockEntry{ .terminal = 2 });
    var reader: ClockReader = .{ .source = memory.source(), .worker_operation = pair.arguments.worker_render.worker_operation };
    try std.testing.expectEqual(@as(u64, 100), (try reader.take(.begin, 7)).value);
    try std.testing.expectEqual(@as(u64, 200), (try reader.take(.end, 7)).value);
    try reader.finish();
    memory.cursor = 0;
    reader = .{ .source = memory.source(), .worker_operation = pair.role_operation };
    try std.testing.expectError(error.ClockIdentity, reader.take(.begin, 7));
    try std.testing.expectError(error.ClockIdentity, reader.finish());
}
