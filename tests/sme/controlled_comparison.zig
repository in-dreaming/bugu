//! Private, output-only comparison blocks for the controlled-overlap fixture.
//! These bytes never select engine calls, raw clocks, cuts, or return values.
//! The independent compact decoder remains the authority for compact payloads.
//! All storage is caller-owned; hashes check framing, never replace literal
//! comparison of the actual emissions. Header/terminal/file I/O live elsewhere.
const std = @import("std");
const C = @import("controlled_packet.zig");
const CR = @import("controlled_packet_reader.zig");
pub const codec = C.codec;
pub const Role = C.Role;
pub const block_capacity = 1024 * 1024;
pub const max_record = 4096;
pub const record_prefix = 28;
pub const block_prefix = 32;
pub const max_block_records = 32_768;
pub const max_block_appends = 65_536;
pub const max_appends = 64_000_000;
pub const file_limit = 512 * 1024 * 1024;

const shared_codec = codec;
const shared_Role = Role;
const shared_block_capacity = block_capacity;
const shared_max_record = max_record;
const shared_record_prefix = record_prefix;
const shared_block_prefix = block_prefix;
const shared_max_block_records = max_block_records;
const shared_max_block_appends = max_block_appends;
const shared_max_appends = max_appends;
const shared_file_limit = file_limit;

const Scope = enum { post_load, lifecycle };
const PostLoad = ComparisonFor(.post_load);
/// Explicit opt-in framing for the actual private lifecycle dispatcher.
/// This namespace never auto-detects, admits, or executes a compact program.
pub const Lifecycle = ComparisonFor(.lifecycle);
pub const Tag = PostLoad.Tag;
pub const ClockStage = PostLoad.ClockStage;
pub const Clock = PostLoad.Clock;
pub const Summary = PostLoad.Summary;
pub const State = PostLoad.State;
pub const Record = PostLoad.Record;
pub const isCovered = PostLoad.isCovered;
pub const decodeRecord = PostLoad.decodeRecord;
pub const decodePayload = PostLoad.decodePayload;
pub const validateSummary = PostLoad.validateSummary;
pub const Buffer = PostLoad.Buffer;
pub const Covered = PostLoad.Covered;
pub const CoveredCursor = PostLoad.CoveredCursor;
pub const Decoder = PostLoad.Decoder;
pub const summary_bytes = PostLoad.summary_bytes;
pub const trailer_bytes = PostLoad.trailer_bytes;
pub const minimum_block = PostLoad.minimum_block;

const PostLoadTag = enum(u8) {
    raw_clock = 1,
    service_checkpoint = 2,
    runtime_readiness_checkpoint = 3,
    acceptance = 4,
    live_tick_event = 5,
    live_tick_input = 6,
    frontier = 7,
    pcm_f32le_v1_bits = 8,
    two_cut_real_visible_headroom = 9,
    acceptance_hook = 10,
    after_scan = 11,
    nested_render_begin = 12,
    nested_render_end = 13,
    trace_batch = 14,
    actual_input = 15,
    actual_canonical_schedule = 16,
    receipt_poll = 17,
    actual_status_snapshot = 18,
    host_begin = 19,
    start_return = 20,
    stop_return = 21,
    worker_return = 22,
    tick_return = 23,
    host_end = 24,
};

const LifecycleTag = enum(u8) {
    raw_clock = 1,
    service_checkpoint = 2,
    runtime_readiness_checkpoint = 3,
    acceptance = 4,
    live_tick_event = 5,
    live_tick_input = 6,
    frontier = 7,
    pcm_f32le_v1_bits = 8,
    two_cut_real_visible_headroom = 9,
    acceptance_hook = 10,
    after_scan = 11,
    nested_render_begin = 12,
    nested_render_end = 13,
    trace_batch = 14,
    actual_input = 15,
    actual_canonical_schedule = 16,
    receipt_poll = 17,
    actual_status_snapshot = 18,
    host_begin = 19,
    start_return = 20,
    stop_return = 21,
    worker_return = 22,
    tick_return = 23,
    host_end = 24,
    native_role_chunk = 25,
    source_callback = 26,
    lifecycle_receipt = 27,
    actual_native_abort_clock = 28,
};

const CanonicalFrame = struct { present: bool = false, value: u64 = 0 };

/// The one framing implementation is specialized at compile time only. All
/// record/block/merge/bounds logic is shared; compact history remains separate.
fn ComparisonFor(comptime scope: Scope) type {
    const P = if (scope == .post_load) C else C.Lifecycle;
    const GuideForScope = if (scope == .post_load) CR.Guide else CR.LifecycleGuide;
    const summary_size = if (scope == .post_load) 196 else 200;
    const trailer_size = 24 + summary_size + 32;
    const minimum_size = shared_block_prefix + trailer_size;
    return struct {
        pub const LifecyclePhase = if (scope == .lifecycle) P.LifecyclePhase else void;
        pub const Tag = ScopedTag;
        pub const ClockStage = ScopedClockStage;
        pub const Clock = ScopedClock;
        pub const Summary = ScopedSummary;
        pub const State = ScopedState;
        pub const Record = ScopedRecord;
        pub const isCovered = ScopedIsCovered;
        pub const decodeRecord = ScopedDecodeRecord;
        pub const decodePayload = ScopedDecodePayload;
        pub const validateSummary = ScopedValidateSummary;
        pub const Buffer = ScopedBuffer;
        pub const Covered = ScopedCovered;
        pub const CoveredCursor = ScopedCoveredCursor;
        pub const Decoder = ScopedDecoder;
        pub const codec = shared_codec;
        pub const Role = shared_Role;
        pub const block_capacity = shared_block_capacity;
        pub const max_record = shared_max_record;
        pub const record_prefix = shared_record_prefix;
        pub const block_prefix = shared_block_prefix;
        pub const max_block_records = shared_max_block_records;
        pub const max_block_appends = shared_max_block_appends;
        pub const max_appends = shared_max_appends;
        pub const file_limit = shared_file_limit;
        pub const summary_bytes = summary_size;
        pub const trailer_bytes = trailer_size;
        pub const minimum_block = minimum_size;
        pub const Frame = CanonicalFrame;

        /// Explicit comparison codes, unrelated to native enum or error ordinals.
        /// The first three are append-site classifications only, never literal records.
        const ScopedTag = if (scope == .post_load) PostLoadTag else LifecycleTag;

        const ScopedClockStage = enum(u8) { begin = 1, end = 2 };
        const ScopedClock = struct {
            operation: u64 = 0,
            stage: ScopedClockStage = .begin,
            job: u64 = 0,
            value: u64 = 0,
            available: bool = false,
            error_code: u32 = 0,
        };
        /// Stable fields of the actual ControlledReplay.Operation. Its old diagnostic
        /// payload_bytes is intentionally absent: it described a different encoding.
        const ScopedSummary = if (scope == .post_load) struct {
            sequence: u64 = 0,
            kind: P.Kind,
            argument: u64 = 0,
            allow_cut: bool = false,
            cut_limit: u8 = 0,
            cut_count: u8 = 0,
            cuts: [2]u64 = .{ 0, 0 },
            accepted_tick: u64 = 0,
            accepted_frame_count: u16 = 0,
            accepted_first_frame: u64 = 0,
            accepted_last_frame: u64 = 0,
            clock_count: u8 = 0,
            clocks: [2]ScopedClock = @splat(.{}),
            checkpoints: u64 = 0,
            after_scans: u64 = 0,
            frame_before: u64 = 0,
            frame_after: u64 = 0,
            has_ticket: bool = false,
            ticket: P.values.Ticket = std.mem.zeroes(P.values.Ticket),
        } else struct {
            sequence: u64 = 0,
            kind: P.Kind,
            argument: u64 = 0,
            allow_cut: bool = false,
            cut_limit: u8 = 0,
            cut_count: u8 = 0,
            cuts: [2]u64 = .{ 0, 0 },
            accepted_tick: u64 = 0,
            accepted_frame_count: u16 = 0,
            accepted_first_frame: u64 = 0,
            accepted_last_frame: u64 = 0,
            clock_count: u8 = 0,
            clocks: [2]ScopedClock = @splat(.{}),
            checkpoints: u64 = 0,
            after_scans: u64 = 0,
            frame_before: CanonicalFrame = .{},
            frame_after: CanonicalFrame = .{},
            has_ticket: bool = false,
            ticket: P.values.Ticket = std.mem.zeroes(P.values.Ticket),
            phase_before: P.LifecyclePhase = .initial,
            phase_after: P.LifecyclePhase = .initial,
        };
        comptime {
            @setEvalBranchQuota(50_000);
            if (shared_codec.maxSize(ScopedClock) != 30 or shared_codec.maxSize(ScopedSummary) != summary_size)
                @compileError("comparison summary layout changed");
        }

        const ScopedState = struct {
            blocks: u64 = 0,
            append_sequence: u64 = 0,
            covered_sequence: u64 = 0,
            literal_sequence: u64 = 0,
            /// Blocks only. The fixture separately accounts for header and terminal.
            file_bytes: u64 = 0,
            last_main_serial: u64 = 0,
        };
        const ScopedRecord = struct {
            tag: ScopedTag,
            role: shared_Role,
            append_sequence: u64,
            covered_sequence: u64,
            active_call: u64,
            payload: []const u8,
        };
        const Counters = struct { append_sequence: u64, covered_sequence: u64, literal_sequence: u64 };

        fn ScopedIsCovered(tag: ScopedTag) bool {
            return switch (tag) {
                .raw_clock, .service_checkpoint, .runtime_readiness_checkpoint => true,
                else => false,
            };
        }

        fn validState(state: ScopedState) !void {
            if (state.blocks > P.max_calls or state.append_sequence > shared_max_appends or
                state.covered_sequence > state.append_sequence or
                state.literal_sequence != state.append_sequence - state.covered_sequence or
                state.file_bytes > shared_file_limit or state.last_main_serial > P.max_calls)
                return error.ComparisonBudget;
        }

        fn ScopedDecodeRecord(bytes: []const u8) !ScopedRecord {
            if (bytes.len < shared_record_prefix or bytes.len > shared_max_record or
                std.mem.readInt(u16, bytes[0..2], .little) != bytes.len)
                return error.ComparisonRecordLength;
            const tag = std.enums.fromInt(ScopedTag, bytes[2]) orelse return error.ComparisonTag;
            const role = std.enums.fromInt(shared_Role, bytes[3]) orelse return error.ComparisonRole;
            if (ScopedIsCovered(tag)) return error.ComparisonTag;
            return .{
                .tag = tag,
                .role = role,
                .append_sequence = std.mem.readInt(u64, bytes[4..12], .little),
                .covered_sequence = std.mem.readInt(u64, bytes[12..20], .little),
                .active_call = std.mem.readInt(u64, bytes[20..28], .little),
                .payload = bytes[shared_record_prefix..],
            };
        }

        fn ScopedDecodePayload(comptime T: type, record: ScopedRecord) !T {
            var decoder: shared_codec.Decoder = .{ .bytes = record.payload };
            const value = try decoder.get(T);
            try decoder.finish();
            return value;
        }

        fn ScopedValidateSummary(value: ScopedSummary) !void {
            if (value.sequence == 0 or value.cut_limit > 2 or value.cut_count > value.cut_limit or
                value.allow_cut != (value.cut_limit != 0) or value.clock_count > 2)
                return error.ComparisonSummary;
            if (scope == .post_load) {
                // Keep the default v1 admission exactly as before specialization.
                if (value.clock_count == 1 or value.frame_after < value.frame_before)
                    return error.ComparisonSummary;
                switch (value.kind) {
                    .start, .worker, .tick, .render, .stop => {},
                    else => return error.ComparisonSummary,
                }
                if (value.kind != .tick and (value.allow_cut or value.cut_count != 0 or
                    value.accepted_frame_count != 0 or value.after_scans != 0)) return error.ComparisonSummary;
            } else {
                if (value.frame_before.present != value.frame_after.present or
                    (!value.frame_before.present and (value.frame_before.value != 0 or value.frame_after.value != 0)) or
                    (value.frame_before.present and value.frame_after.value < value.frame_before.value))
                    return error.ComparisonSummary;
                if (value.kind != .tick and (value.allow_cut or value.cut_count != 0)) return error.ComparisonSummary;
                if (value.kind != .tick and value.kind != .cleanup_tick and value.accepted_frame_count != 0)
                    return error.ComparisonSummary;
                // The ordinary startup cleanup entry also reports actual Service scans,
                // but never has a chronology acceptance sink, Control chunk, or cuts.
                if (value.kind != .tick and value.kind != .cleanup_tick and value.kind != .initial_cleanup_tick and
                    value.after_scans != 0) return error.ComparisonSummary;
                // A one-clock Worker prefix is checked against the independent Guide's
                // admitted failed main in summaryGuide; it never invents the missing end.
            }
            if (value.kind != .worker and value.clock_count != 0) return error.ComparisonSummary;
            for (value.cuts, 0..) |cut, index| {
                if (index < value.cut_count) {
                    if (cut == 0 or cut > value.after_scans or (index != 0 and cut <= value.cuts[index - 1]))
                        return error.ComparisonSummary;
                } else if (cut != 0) return error.ComparisonSummary;
            }
            if (value.cut_limit == 2 and (value.cut_count != 2 or value.accepted_frame_count < 2))
                return error.ComparisonSummary;
            if (value.accepted_frame_count == 0) {
                if (value.accepted_tick != 0 or value.accepted_first_frame != 0 or value.accepted_last_frame != 0)
                    return error.ComparisonSummary;
            } else if (value.accepted_tick == 0 or value.accepted_last_frame < value.accepted_first_frame or
                (value.accepted_frame_count == 1 and value.accepted_first_frame != value.accepted_last_frame) or
                (value.accepted_frame_count > 1 and value.accepted_first_frame == value.accepted_last_frame))
                return error.ComparisonSummary;
            for (value.clocks, 0..) |clock, index| {
                if (index < value.clock_count) {
                    if (clock.operation != value.sequence or clock.job == 0 or clock.error_code > 1 or
                        clock.stage != (if (index == 0) ScopedClockStage.begin else .end) or
                        (index != 0 and clock.job != value.clocks[0].job)) return error.ComparisonSummary;
                } else if (!std.meta.eql(clock, ScopedClock{})) return error.ComparisonSummary;
            }
            if (value.has_ticket) {
                if (value.kind != .start and value.kind != .stop) return error.ComparisonSummary;
                try value.ticket.validate();
            } else if (!std.meta.eql(value.ticket, std.mem.zeroes(P.values.Ticket))) return error.ComparisonSummary;
        }

        const ScopedBuffer = struct {
            bytes: *[shared_block_capacity]u8,
            state: ScopedState = .{},
            used: usize = 0,
            expected: ?[]const u8 = null,
            operation: u64 = 0,
            main_serial: u64 = 0,
            base: ScopedState = .{},
            records: u32 = 0,
            checkpoints: u64 = 0,
            clock_count: u8 = 0,
            after_scans: u64 = 0,
            active: bool = false,
            /// Sticky; callers must let the current real call unwind and stop.
            failure: ?anyerror = null,

            pub fn init(bytes: *[shared_block_capacity]u8) ScopedBuffer {
                return .{ .bytes = bytes };
            }

            fn check(self: *const ScopedBuffer) !void {
                if (self.failure) |err| return err;
            }

            pub fn begin(self: *ScopedBuffer, operation: u64, main_serial: u64, expected: ?[]const u8) !void {
                try self.check();
                errdefer |err| self.failure = err;
                try validState(self.state);
                if (self.active or self.state.blocks >= P.max_calls or operation != self.state.blocks + 1 or
                    main_serial == 0 or main_serial <= self.state.last_main_serial or main_serial > P.max_calls)
                    return error.ComparisonOrder;
                if (expected) |bytes| if (bytes.len < minimum_size or bytes.len > shared_block_capacity or
                    std.mem.readInt(u32, bytes[0..4], .little) != bytes.len) return error.ComparisonBlockLength;
                self.base = self.state;
                self.operation = operation;
                self.main_serial = main_serial;
                self.used = shared_block_prefix;
                self.records = 0;
                self.checkpoints = 0;
                self.clock_count = 0;
                self.after_scans = 0;
                self.expected = expected;
                self.active = true;
                @memset(self.bytes[0..shared_block_prefix], 0);
                std.mem.writeInt(u64, self.bytes[4..12], self.state.blocks + 1, .little);
                std.mem.writeInt(u64, self.bytes[16..24], operation, .little);
                std.mem.writeInt(u64, self.bytes[24..32], main_serial, .little);
                if (expected) |bytes| if (!std.mem.eql(u8, self.bytes[4..12], bytes[4..12]) or
                    !std.mem.eql(u8, self.bytes[16..32], bytes[16..32])) return error.ComparisonActualMismatch;
            }

            fn canAppend(self: *const ScopedBuffer) !void {
                try self.check();
                if (!self.active) return error.ComparisonOrder;
                if (self.state.append_sequence >= shared_max_appends or
                    self.state.append_sequence - self.base.append_sequence >= shared_max_block_appends)
                    return error.ComparisonBudget;
            }

            /// Called exactly once at each omitted old append, never on compact flush.
            /// active_call is the actual compact lane state, not the enclosing serial.
            pub fn observeCovered(self: *ScopedBuffer, comptime tag: ScopedTag, role: shared_Role, active_call: u64) !void {
                comptime if (!ScopedIsCovered(tag)) @compileError("observeCovered needs a covered-only tag");
                try self.check();
                errdefer |err| self.failure = err;
                try self.canAppend();
                if (active_call == 0 or active_call < self.main_serial or active_call > P.max_calls or
                    (tag == .raw_clock and role != .worker) or
                    (tag == .runtime_readiness_checkpoint and role != .control)) return error.ComparisonAnchor;
                if (tag == .raw_clock) {
                    if (self.clock_count >= 2) return error.ComparisonSummary;
                    self.clock_count += 1;
                } else self.checkpoints += 1;
                self.state.append_sequence += 1;
                self.state.covered_sequence += 1;
            }

            pub fn emit(self: *ScopedBuffer, comptime tag: ScopedTag, role: shared_Role, active_call: u64, payload: anytype) !void {
                comptime if (shared_codec.maxSize(@TypeOf(payload)) > shared_max_record - shared_record_prefix)
                    @compileError("comparison literal exceeds the fixed record budget");
                try self.check();
                errdefer |err| self.failure = err;
                var scratch: [shared_max_record - shared_record_prefix]u8 = undefined;
                var encoder: shared_codec.Encoder = .{ .bytes = &scratch };
                try encoder.put(payload);
                try self.emitBytes(tag, role, active_call, scratch[0..encoder.offset]);
            }

            /// Payload is already canonical output from the explicit append-site map.
            /// Full tag-specific validation is also mandatory during Decoder preflight.
            pub fn emitBytes(self: *ScopedBuffer, comptime tag: ScopedTag, role: shared_Role, active_call: u64, payload: []const u8) !void {
                comptime if (ScopedIsCovered(tag)) @compileError("covered append must use observeCovered");
                try self.check();
                errdefer |err| self.failure = err;
                try self.canAppend();
                if (active_call > P.max_calls or (active_call != 0 and active_call < self.main_serial))
                    return error.ComparisonAnchor;
                if (payload.len > shared_max_record - shared_record_prefix) return error.ComparisonRecordLength;
                if (self.records >= shared_max_block_records) return error.ComparisonBudget;
                const length = shared_record_prefix + payload.len;
                if (self.used > shared_block_capacity - trailer_size or length > shared_block_capacity - trailer_size - self.used)
                    return error.ComparisonBlockBudget;
                const destination = self.bytes[self.used..][0..length];
                std.mem.writeInt(u16, destination[0..2], @intCast(length), .little);
                destination[2] = @intFromEnum(tag);
                destination[3] = @intFromEnum(role);
                std.mem.writeInt(u64, destination[4..12], self.state.append_sequence + 1, .little);
                std.mem.writeInt(u64, destination[12..20], self.state.covered_sequence, .little);
                std.mem.writeInt(u64, destination[20..28], active_call, .little);
                @memcpy(destination[shared_record_prefix..], payload);
                if (self.expected) |expected| {
                    if (self.used > expected.len - trailer_size or length > expected.len - trailer_size - self.used or
                        !std.mem.eql(u8, destination, expected[self.used..][0..length])) return error.ComparisonActualMismatch;
                }
                self.used += length;
                self.records += 1;
                self.state.append_sequence += 1;
                self.state.literal_sequence += 1;
                if (tag == .after_scan) self.after_scans += 1;
            }

            pub fn finish(self: *ScopedBuffer, summary: ScopedSummary) ![]const u8 {
                try self.check();
                errdefer |err| self.failure = err;
                if (!self.active) return error.ComparisonOrder;
                try ScopedValidateSummary(summary);
                if (summary.sequence != self.operation or summary.checkpoints != self.checkpoints or
                    summary.clock_count != self.clock_count or summary.after_scans != self.after_scans)
                    return error.ComparisonSummary;
                if (self.state.append_sequence - self.base.append_sequence !=
                    self.state.covered_sequence - self.base.covered_sequence + self.records)
                    return error.ComparisonOrder;
                const length = self.used + trailer_size;
                if (length > shared_file_limit - self.state.file_bytes) return error.ComparisonBudget;
                std.mem.writeInt(u32, self.bytes[0..4], @intCast(length), .little);
                std.mem.writeInt(u32, self.bytes[12..16], self.records, .little);
                var encoder: shared_codec.Encoder = .{ .bytes = self.bytes[self.used .. length - 32] };
                try encoder.put(Counters{
                    .append_sequence = self.state.append_sequence,
                    .covered_sequence = self.state.covered_sequence,
                    .literal_sequence = self.state.literal_sequence,
                });
                try encoder.put(summary);
                if (encoder.offset != trailer_size - 32) return error.ComparisonSummary;
                @memcpy(self.bytes[length - 32 .. length], &P.hash(self.bytes[0 .. length - 32]));
                if (self.expected) |expected| if (!std.mem.eql(u8, expected, self.bytes[0..length]))
                    return error.ComparisonActualMismatch;
                self.used = length;
                self.state.blocks += 1;
                self.state.last_main_serial = self.main_serial;
                self.state.file_bytes += length;
                self.active = false;
                return self.bytes[0..length];
            }
        };

        /// One independently expanded covered event. A scan yields before0, after0,
        /// before1, after1, etc.; callers may anchor between any two endpoints.
        const ScopedCovered = struct {
            role: shared_Role,
            active_call: u64,
            value: union(enum) { point: P.Point, raw_clock: P.RawClock },
        };

        /// Read-only bounded cursor over a compact block already accepted by
        /// the independent compact decoder. It cross-checks the supplied Guide, but is deliberately
        /// not a second compact admission validator and never constructs a new Guide.
        const ScopedCoveredCursor = struct {
            bytes: []const u8,
            guide: *const GuideForScope,
            body_end: usize,
            offset: usize = P.block_prefix,
            frames: u32 = 0,
            frame_count: u32,
            active: [3]u64 = @splat(0),
            calls: usize = 0,
            covered: u64 = 0,
            checkpoints: u64 = 0,
            clock_count: u8 = 0,
            pending: ?struct { role: shared_Role, call: u64, scan: P.Scan, endpoint: u8 } = null,

            pub fn init(bytes: []const u8, guide: *const GuideForScope) !ScopedCoveredCursor {
                if (bytes.len < P.block_prefix + P.frame_overhead + 32 or bytes.len > P.block_capacity or
                    std.mem.readInt(u32, bytes[0..4], .little) != bytes.len) return error.ComparisonCompact;
                if (guide.terminal != null or guide.main_serial == 0 or guide.call_count == 0 or
                    guide.call_count > P.max_block_calls or (scope == .post_load and guide.main_failure != null)) return error.ComparisonCompact;
                const end = bytes.len - 32;
                if (!std.mem.eql(u8, bytes[end..], &P.hash(bytes[0..end]))) return error.ComparisonHash;
                const count = std.mem.readInt(u32, bytes[12..16], .little);
                if (count == 0 or count > (end - P.block_prefix) / P.frame_overhead) return error.ComparisonCompact;
                return .{ .bytes = bytes, .guide = guide, .body_end = end, .frame_count = count };
            }

            fn peek(self: *const ScopedCoveredCursor) !?P.Frame {
                if (self.offset == self.body_end) return null;
                if (self.offset > self.body_end or self.body_end - self.offset < 2 or self.frames >= self.frame_count)
                    return error.ComparisonCompact;
                const length = std.mem.readInt(u16, self.bytes[self.offset..][0..2], .little);
                if (length < P.frame_overhead or length > P.max_frame or length > self.body_end - self.offset)
                    return error.ComparisonCompact;
                return try P.decodeFrame(self.bytes[self.offset..][0..length]);
            }

            fn consume(self: *ScopedCoveredCursor) void {
                self.offset += std.mem.readInt(u16, self.bytes[self.offset..][0..2], .little);
                self.frames += 1;
            }

            fn requireActive(self: *const ScopedCoveredCursor, frame: P.Frame) !void {
                if (frame.call == 0 or self.active[@intFromEnum(frame.role)] != frame.call)
                    return error.ComparisonAnchor;
            }

            /// Advances one zero-covered compact frame, never a Point/Scan/RawClock.
            fn stepZero(self: *ScopedCoveredCursor) !bool {
                if (self.pending != null) return false;
                const frame = (try self.peek()) orelse return false;
                const lane = @intFromEnum(frame.role);
                switch (frame.tag) {
                    .point, .scan, .raw_clock => return false,
                    .call => {
                        const called = try P.decodePayload(P.Called, frame);
                        if (self.active[lane] != 0 or frame.call == 0 or P.roleFor(called.value) != frame.role or
                            self.calls >= self.guide.call_count or self.guide.calls[self.calls].serial != frame.call or
                            !std.meta.eql(self.guide.calls[self.calls].value, called.value)) return error.ComparisonAnchor;
                        if (self.calls == 0 and (frame.call != self.guide.main_serial or
                            !std.meta.eql(called.value, self.guide.main))) return error.ComparisonCompact;
                        self.calls += 1;
                        self.active[lane] = frame.call;
                    },
                    .result => {
                        try self.requireActive(frame);
                        _ = try P.decodePayload(P.Result, frame);
                        self.active[lane] = 0;
                    },
                    .control_binding, .completed_identity => try self.requireActive(frame),
                    .terminal => return error.ComparisonCompact,
                }
                self.consume();
                return true;
            }

            fn scanEndpoint(self: *ScopedCoveredCursor) !ScopedCovered {
                const pending = &self.pending.?;
                const point = try CR.scanPoint(pending.scan, pending.endpoint / 2, if (pending.endpoint % 2 == 0) .before else .after);
                const result: ScopedCovered = .{ .role = pending.role, .active_call = pending.call, .value = .{ .point = point } };
                pending.endpoint += 1;
                if (pending.endpoint == pending.scan.pairs * 2) self.pending = null;
                self.covered += 1;
                self.checkpoints += 1;
                return result;
            }

            pub fn next(self: *ScopedCoveredCursor) !?ScopedCovered {
                if (self.covered >= shared_max_block_appends) {
                    if (self.pending != null) return error.ComparisonBudget;
                    while (try self.stepZero()) {}
                    if (try self.peek() != null) return error.ComparisonBudget;
                    return null;
                }
                if (self.pending != null) return try self.scanEndpoint();
                while (try self.stepZero()) {}
                const frame = (try self.peek()) orelse return null;
                try self.requireActive(frame);
                switch (frame.tag) {
                    .scan => {
                        const scan = try P.decodePayload(P.Scan, frame);
                        if (scan.pairs == 0 or scan.pairs > 8) return error.ComparisonCompact;
                        self.pending = .{ .role = frame.role, .call = frame.call, .scan = scan, .endpoint = 0 };
                        self.consume();
                        return try self.scanEndpoint();
                    },
                    .point => {
                        const point = try P.decodePayload(P.Point, frame);
                        self.consume();
                        self.covered += 1;
                        self.checkpoints += 1;
                        return .{ .role = frame.role, .active_call = frame.call, .value = .{ .point = point } };
                    },
                    .raw_clock => {
                        if (self.clock_count >= 2) return error.ComparisonSummary;
                        const clock = try P.decodePayload(P.RawClock, frame);
                        if (self.clock_count >= self.guide.clock_count or
                            !std.meta.eql(clock, self.guide.raw_clocks[self.clock_count])) return error.ComparisonCompact;
                        self.consume();
                        self.covered += 1;
                        self.clock_count += 1;
                        return .{ .role = frame.role, .active_call = frame.call, .value = .{ .raw_clock = clock } };
                    },
                    else => unreachable,
                }
            }

            /// Match an actual-current-lane anchor without treating a packed scan as
            /// atomic or carrying a completed call forward through its result frame.
            pub fn anchor(self: *ScopedCoveredCursor, target: u64, role: shared_Role, active_call: u64) !void {
                if (target < self.covered or target > shared_max_block_appends or active_call > P.max_calls)
                    return error.ComparisonAnchor;
                while (self.covered < target) if (try self.next() == null) return error.ComparisonAnchor;
                while (self.active[@intFromEnum(role)] != active_call) {
                    if (!try self.stepZero()) return error.ComparisonAnchor;
                }
            }

            pub fn finish(self: *ScopedCoveredCursor) !void {
                while (try self.next() != null) {}
                if (self.pending != null or self.offset != self.body_end or self.frames != self.frame_count or
                    self.calls != self.guide.call_count or self.clock_count != self.guide.clock_count or
                    !std.mem.allEqual(u64, &self.active, 0)) return error.ComparisonCompact;
            }
        };

        fn summaryGuide(summary: ScopedSummary, guide: *const GuideForScope) !void {
            if (summary.kind != std.meta.activeTag(guide.main) or summary.cut_count != guide.cut_count or
                !std.meta.eql(summary.cuts, guide.cuts) or summary.clock_count != guide.clock_count or
                summary.has_ticket != (guide.ticket != null)) return error.ComparisonSummary;
            const argument: u64 = if (scope == .post_load) switch (guide.main) {
                .start => |value| value.state,
                .worker, .stop => 0,
                .tick => |value| value.drain,
                .render => |value| value.frames,
                else => return error.ComparisonSummary,
            } else switch (guide.main) {
                .start => |value| value.state,
                .tick => |value| value.drain,
                .cleanup_tick => |value| value.drain,
                .initial_cleanup_tick => |value| value.drain,
                .render => |value| value.frames,
                .cleanup_render => |value| value.frames,
                else => 0,
            };
            if (summary.argument != argument) return error.ComparisonSummary;
            if (scope == .lifecycle) {
                if (summary.frame_before.present != guide.frames_required or
                    summary.frame_after.present != guide.frames_required or
                    summary.phase_before != guide.phase_before or summary.phase_after != guide.phase_after or
                    (summary.clock_count == 1 and guide.main_failure == null)) return error.ComparisonSummary;
                if (guide.main == .cleanup_tick and guide.binding == null) return error.ComparisonSummary;
                if (guide.main == .initial_cleanup_tick and guide.binding != null) return error.ComparisonSummary;
            }
            if (guide.main == .tick and (summary.allow_cut != guide.main.tick.allow_cut or
                summary.cut_limit != guide.main.tick.cut_limit)) return error.ComparisonSummary;
            if (guide.ticket) |ticket| if (!std.meta.eql(ticket, summary.ticket)) return error.ComparisonSummary;
            for (summary.clocks[0..summary.clock_count], guide.raw_clocks[0..guide.clock_count]) |actual, compact| {
                if (@intFromEnum(actual.stage) != @intFromEnum(compact.stage) or actual.job != compact.job or
                    actual.value != compact.value or actual.available != compact.available or actual.error_code != compact.error_code)
                    return error.ComparisonSummary;
            }
            if (summary.accepted_frame_count != 0) {
                const binding = guide.binding orelse return error.ComparisonSummary;
                if (summary.accepted_tick != binding.tick) return error.ComparisonSummary;
            }
        }

        const ScopedDecoder = struct {
            state: ScopedState = .{},

            /// compact_bytes and guide MUST come from a successful independent compact
            /// decode. validatePayload must exhaustively validate every literal tag's
            /// exact payload length, booleans, enums, optional fields and canonical tails.
            /// State is committed only when the complete comparison block validates.
            pub fn decodeBlock(self: *ScopedDecoder, bytes: []const u8, compact_bytes: []const u8, guide: *const GuideForScope, comptime validatePayload: fn (ScopedRecord) anyerror!void) !ScopedSummary {
                try validState(self.state);
                if (bytes.len < minimum_size or bytes.len > shared_block_capacity or
                    std.mem.readInt(u32, bytes[0..4], .little) != bytes.len) return error.ComparisonBlockLength;
                if (self.state.blocks >= P.max_calls or std.mem.readInt(u64, bytes[4..12], .little) != self.state.blocks + 1 or
                    std.mem.readInt(u64, bytes[16..24], .little) != self.state.blocks + 1 or
                    std.mem.readInt(u64, bytes[24..32], .little) != guide.main_serial or
                    guide.main_serial <= self.state.last_main_serial or guide.main_serial > P.max_calls)
                    return error.ComparisonOrder;
                if (bytes.len > shared_file_limit - self.state.file_bytes) return error.ComparisonBudget;
                const records = std.mem.readInt(u32, bytes[12..16], .little);
                const records_end = bytes.len - trailer_size;
                if (records > shared_max_block_records or records > (records_end - shared_block_prefix) / shared_record_prefix)
                    return error.ComparisonRecordLength;
                if (!std.mem.eql(u8, bytes[bytes.len - 32 ..], &P.hash(bytes[0 .. bytes.len - 32]))) return error.ComparisonHash;
                var trailer: shared_codec.Decoder = .{ .bytes = bytes[records_end .. bytes.len - 32] };
                const final = try trailer.get(Counters);
                const summary = try trailer.get(ScopedSummary);
                try trailer.finish();
                try ScopedValidateSummary(summary);
                if (summary.sequence != self.state.blocks + 1) return error.ComparisonSummary;
                try summaryGuide(summary, guide);
                if (final.append_sequence < self.state.append_sequence or final.append_sequence > shared_max_appends or
                    final.covered_sequence < self.state.covered_sequence or final.covered_sequence > final.append_sequence or
                    final.literal_sequence < self.state.literal_sequence or final.literal_sequence > final.append_sequence or
                    final.literal_sequence - self.state.literal_sequence != records or
                    final.append_sequence - self.state.append_sequence > shared_max_block_appends or
                    final.append_sequence - self.state.append_sequence != final.covered_sequence - self.state.covered_sequence + records)
                    return error.ComparisonOrder;
                var cursor = try ScopedCoveredCursor.init(compact_bytes, guide);
                var offset: usize = shared_block_prefix;
                var count: u32 = 0;
                var previous_append = self.state.append_sequence;
                var previous_covered = self.state.covered_sequence;
                var after_scans: u64 = 0;
                while (offset < records_end) {
                    if (count >= records or records_end - offset < 2) return error.ComparisonRecordLength;
                    const length = std.mem.readInt(u16, bytes[offset..][0..2], .little);
                    if (length < shared_record_prefix or length > shared_max_record or length > records_end - offset)
                        return error.ComparisonRecordLength;
                    const record = try ScopedDecodeRecord(bytes[offset..][0..length]);
                    if (record.append_sequence <= previous_append or record.append_sequence > final.append_sequence or
                        record.covered_sequence < previous_covered or record.covered_sequence > final.covered_sequence or
                        record.append_sequence - previous_append != record.covered_sequence - previous_covered + 1)
                        return error.ComparisonOrder;
                    try cursor.anchor(record.covered_sequence - self.state.covered_sequence, record.role, record.active_call);
                    try validatePayload(record);
                    if (record.tag == .after_scan) after_scans += 1;
                    previous_append = record.append_sequence;
                    previous_covered = record.covered_sequence;
                    offset += length;
                    count += 1;
                }
                if (offset != records_end or count != records or
                    final.append_sequence - previous_append != final.covered_sequence - previous_covered)
                    return error.ComparisonOrder;
                try cursor.finish();
                if (cursor.covered != final.covered_sequence - self.state.covered_sequence or
                    cursor.checkpoints != summary.checkpoints or cursor.clock_count != summary.clock_count or
                    after_scans != summary.after_scans) return error.ComparisonSummary;
                self.state = .{
                    .blocks = self.state.blocks + 1,
                    .append_sequence = final.append_sequence,
                    .covered_sequence = final.covered_sequence,
                    .literal_sequence = final.literal_sequence,
                    .file_bytes = self.state.file_bytes + bytes.len,
                    .last_main_serial = guide.main_serial,
                };
                return summary;
            }
        };
    };
}

// Small framing-only fixtures: no owner, renderer, worker, Guide-driven engine
// call, allocation, or I/O is created by these tests.
const TestCompact = struct { bytes: []const u8, guide: CR.Guide };
const TestHook = struct { stage: u8, index: u16 };
const TestHost = struct { sequence: u64, operation: C.Kind, argument: u64, frame: u64 };

fn testCompact(storage: []u8) !TestCompact {
    var compact: C.Buffer = .{ .bytes = storage };
    try compact.begin(null);
    _ = try compact.beginCall(.{ .worker = .{} });
    try compact.point(.worker, .service, @intFromEnum(C.ServiceSite.worker_idle), .before, 0, 0, 0);
    try compact.emit(.raw_clock, .worker, C.RawClock{ .stage = .begin, .job = 7, .value = 11, .available = true, .error_code = 0 });
    for (0..2) |slot| {
        try compact.point(.worker, .service, @intFromEnum(C.ServiceSite.worker_scan), .before, slot, 0, 0);
        try compact.point(.worker, .service, @intFromEnum(C.ServiceSite.worker_scan), .after, slot, 0, slot + 1);
    }
    try compact.emit(.raw_clock, .worker, C.RawClock{ .stage = .end, .job = 7, .value = 13, .available = true, .error_code = 0 });
    try compact.point(.worker, .service, @intFromEnum(C.ServiceSite.worker_idle), .after, 0, 0, 0);
    try compact.result(.worker, .{ .returned = .{ .worker = false } });
    const bytes = try compact.finish();
    var header: C.Header = std.mem.zeroes(C.Header);
    header.wire_version = 1;
    header.scope = 1;
    header.max_cuts = 2;
    var decoder: CR.Decoder = .{ .header = header };
    return .{ .bytes = bytes, .guide = try decoder.decodeBlock(bytes) };
}

fn testSummary() Summary {
    return .{
        .sequence = 1,
        .kind = .worker,
        .clock_count = 2,
        .clocks = .{
            .{ .operation = 1, .stage = .begin, .job = 7, .value = 11, .available = true },
            .{ .operation = 1, .stage = .end, .job = 7, .value = 13, .available = true },
        },
        .checkpoints = 6,
    };
}

fn testPayload(record: Record) anyerror!void {
    // This deliberately tiny test schema does not claim native payload coverage.
    // The fixture's real caller supplies its exhaustive 21-literal-tag map.
    switch (record.tag) {
        .host_begin => {
            const host = try decodePayload(TestHost, record);
            if (host.sequence == 0 or host.operation != .worker or host.argument != 0) return error.TestPayload;
        },
        .acceptance_hook => {
            const hook = try decodePayload(TestHook, record);
            if ((hook.stage != 1 and hook.stage != 2) or hook.index >= 48) return error.TestPayload;
        },
        .worker_return => _ = try decodePayload(bool, record),
        .host_end => _ = try decodePayload(u64, record),
        else => return error.TestPayload,
    }
}

fn testPrefix(buffer: *Buffer, expected: ?[]const u8) !void {
    try buffer.begin(1, 1, expected);
    try buffer.emit(.host_begin, .control, 0, TestHost{ .sequence = 1, .operation = .worker, .argument = 0, .frame = 0 });
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
    try buffer.observeCovered(.raw_clock, .worker, 1);
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
}

fn testComparison(buffer: *Buffer, expected: ?[]const u8) ![]const u8 {
    try testPrefix(buffer, expected);
    // These records anchor inside one packed scan, between before0 and after0,
    // and between after0 and before1. Literal append never flushes that scan.
    try buffer.emit(.acceptance_hook, .worker, 1, TestHook{ .stage = 1, .index = 0 });
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
    try buffer.emit(.acceptance_hook, .worker, 1, TestHook{ .stage = 2, .index = 0 });
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
    try buffer.observeCovered(.raw_clock, .worker, 1);
    try buffer.observeCovered(.service_checkpoint, .worker, 1);
    // Real worker_return uses the restored Control role; no prior worker serial
    // is carried into that lane merely because this is a worker operation.
    try buffer.emit(.worker_return, .control, 0, false);
    try buffer.emit(.host_end, .control, 0, @as(u64, 0));
    return buffer.finish(testSummary());
}

fn testReseal(bytes: []u8) void {
    @memcpy(bytes[bytes.len - 32 ..], &C.hash(bytes[0 .. bytes.len - 32]));
}

test "comparison expansion preserves mixed point scan and raw clock order" {
    const t = std.testing;
    var storage: [8192]u8 = undefined;
    const compact = try testCompact(&storage);
    var cursor = try CoveredCursor.init(compact.bytes, &compact.guide);
    const point_before = (try cursor.next()).?;
    try t.expectEqual(C.Edge.before, point_before.value.point.edge);
    try t.expectEqual(@as(u8, @intFromEnum(C.ServiceSite.worker_idle)), point_before.value.point.site);
    const clock_before = (try cursor.next()).?;
    try t.expect(clock_before.value == .raw_clock);
    try t.expectEqual(@as(u64, 11), clock_before.value.raw_clock.value);
    for (0..2) |slot| {
        const before = (try cursor.next()).?;
        try t.expectEqual(@as(u64, slot), before.value.point.index);
        try t.expectEqual(C.Edge.before, before.value.point.edge);
        try t.expectEqual(@as(u64, 0), before.value.point.value);
        const after = (try cursor.next()).?;
        try t.expectEqual(@as(u64, slot), after.value.point.index);
        try t.expectEqual(C.Edge.after, after.value.point.edge);
        try t.expectEqual(@as(u64, slot + 1), after.value.point.value);
    }
    try t.expectEqual(@as(u64, 13), (try cursor.next()).?.value.raw_clock.value);
    try t.expectEqual(C.Edge.after, (try cursor.next()).?.value.point.edge);
    try cursor.anchor(8, .worker, 0);
    try t.expectEqual(@as(u64, 0), cursor.active[1]);
    try t.expectError(error.ComparisonAnchor, cursor.anchor(8, .worker, 1));
    try cursor.finish();
    try t.expectEqual(@as(u64, 8), cursor.covered);
    try t.expectEqual(@as(u64, 6), cursor.checkpoints);
    try t.expectEqual(@as(u8, 2), cursor.clock_count);
}

test "comparison anchors inside before after scan and zero-active return round trip" {
    const t = std.testing;
    var compact_storage: [8192]u8 = undefined;
    const compact = try testCompact(&compact_storage);
    var storage: [block_capacity]u8 = undefined;
    var buffer = Buffer.init(&storage);
    const bytes = try testComparison(&buffer, null);
    var decoder: Decoder = .{};
    try t.expectEqualDeep(testSummary(), try decoder.decodeBlock(bytes, compact.bytes, &compact.guide, testPayload));
    try t.expectEqualDeep(buffer.state, decoder.state);
    try t.expectEqual(@as(u64, 13), decoder.state.append_sequence);
    try t.expectEqual(@as(u64, 8), decoder.state.covered_sequence);
    try t.expectEqual(@as(u64, 5), decoder.state.literal_sequence);
    var replay_storage: [block_capacity]u8 = undefined;
    var replay = Buffer.init(&replay_storage);
    try t.expectEqualSlices(u8, bytes, try testComparison(&replay, bytes));
    var cursor = try CoveredCursor.init(compact.bytes, &compact.guide);
    try cursor.anchor(3, .worker, 1);
    try t.expectEqual(C.Edge.after, (try cursor.next()).?.value.point.edge);
    try cursor.anchor(4, .worker, 1);
    try t.expectEqual(@as(u64, 1), (try cursor.next()).?.value.point.index);
    try t.expectError(error.ComparisonAnchor, cursor.anchor(4, .worker, 1));
    try t.expectError(error.ComparisonAnchor, cursor.anchor(9, .worker, 1));
}

test "comparison preflight rejects wrong missing extra reordered and overflow anchors" {
    const t = std.testing;
    var compact_storage: [8192]u8 = undefined;
    const compact = try testCompact(&compact_storage);
    var storage: [block_capacity]u8 = undefined;
    var buffer = Buffer.init(&storage);
    const original = try testComparison(&buffer, null);
    var changed_storage: [block_capacity]u8 = undefined;
    const changed = changed_storage[0..original.len];
    const first_hook = block_prefix + record_prefix + codec.maxSize(TestHost);
    const second_hook = first_hook + record_prefix + codec.maxSize(TestHook);
    const end = original.len - trailer_bytes;
    const Case = enum { wrong_role, wrong_call, out_of_range, missing, extra, reordered, overflow, trailing, summary };
    inline for (@typeInfo(Case).@"enum".fields) |field| {
        @memcpy(changed, original);
        switch (@as(Case, @enumFromInt(field.value))) {
            .wrong_role => changed[first_hook + 3] = @intFromEnum(Role.render),
            .wrong_call => std.mem.writeInt(u64, changed[first_hook + 20 ..][0..8], 2, .little),
            .out_of_range => std.mem.writeInt(u64, changed[first_hook + 12 ..][0..8], 9, .little),
            .missing => std.mem.writeInt(u64, changed[first_hook + 4 ..][0..8], 4, .little),
            .extra => std.mem.writeInt(u64, changed[first_hook + 4 ..][0..8], 6, .little),
            .reordered => {
                var temporary: [record_prefix + codec.maxSize(TestHook)]u8 = undefined;
                @memcpy(&temporary, changed[first_hook..][0..temporary.len]);
                @memcpy(changed[first_hook..][0..temporary.len], changed[second_hook..][0..temporary.len]);
                @memcpy(changed[second_hook..][0..temporary.len], &temporary);
            },
            .overflow => std.mem.writeInt(u64, changed[end..][0..8], std.math.maxInt(u64), .little),
            .trailing => {
                std.mem.writeInt(u64, changed[end..][0..8], 14, .little);
                std.mem.writeInt(u64, changed[end + 8 ..][0..8], 9, .little);
            },
            .summary => changed[end + 24] = 2,
        }
        testReseal(changed);
        var decoder: Decoder = .{};
        if (decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload)) |_| {
            return error.ExpectedComparisonRejection;
        } else |_| {}
        try t.expectEqualDeep(State{}, decoder.state);
    }
}

test "comparison validates literal lengths tags booleans and summary padding" {
    const t = std.testing;
    var compact_storage: [8192]u8 = undefined;
    const compact = try testCompact(&compact_storage);
    var storage: [block_capacity]u8 = undefined;
    var buffer = Buffer.init(&storage);
    const original = try testComparison(&buffer, null);
    var changed_storage: [block_capacity]u8 = undefined;
    const changed = changed_storage[0..original.len];
    const first_hook = block_prefix + record_prefix + codec.maxSize(TestHost);
    const worker_return = first_hook + 2 * (record_prefix + codec.maxSize(TestHook));
    @memcpy(changed, original);
    changed[worker_return + record_prefix] = 2;
    testReseal(changed);
    var decoder: Decoder = .{};
    try t.expectError(error.InvalidBoolean, decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload));
    @memcpy(changed, original);
    changed[first_hook + 2] = 255;
    testReseal(changed);
    try t.expectError(error.ComparisonTag, decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload));
    @memcpy(changed, original);
    changed[first_hook + 2] = @intFromEnum(Tag.service_checkpoint);
    testReseal(changed);
    try t.expectError(error.ComparisonTag, decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload));
    @memcpy(changed, original);
    changed[first_hook + 3] = 3;
    testReseal(changed);
    try t.expectError(error.ComparisonRole, decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload));
    @memcpy(changed, original);
    std.mem.writeInt(u16, changed[first_hook..][0..2], max_record + 1, .little);
    testReseal(changed);
    try t.expectError(error.ComparisonRecordLength, decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload));
    var summary: Summary = .{ .sequence = 1, .kind = .worker };
    summary.clocks[1].value = 1;
    try t.expectError(error.ComparisonSummary, validateSummary(summary));
    summary = .{ .sequence = 1, .kind = .worker };
    summary.ticket.request_id = 1;
    try t.expectError(error.ComparisonSummary, validateSummary(summary));
}

test "validly reframed literal mutation passes preflight and fails actual bytes" {
    const t = std.testing;
    var compact_storage: [8192]u8 = undefined;
    const compact = try testCompact(&compact_storage);
    var reference_storage: [block_capacity]u8 = undefined;
    var reference = Buffer.init(&reference_storage);
    const original = try testComparison(&reference, null);
    const changed = reference_storage[0..original.len];
    const first_hook = block_prefix + record_prefix + codec.maxSize(TestHost);
    changed[first_hook + record_prefix + 1] = 1; // Another canonical u16 slot.
    testReseal(changed);
    var decoder: Decoder = .{};
    _ = try decoder.decodeBlock(changed, compact.bytes, &compact.guide, testPayload);
    var actual_storage: [block_capacity]u8 = undefined;
    var actual = Buffer.init(&actual_storage);
    try testPrefix(&actual, changed);
    try t.expectError(error.ComparisonActualMismatch, actual.emitBytes(.acceptance_hook, .worker, 1, &.{ 1, 0, 0 }));
    try t.expectError(error.ComparisonActualMismatch, actual.observeCovered(.service_checkpoint, .worker, 1));
    try t.expectError(error.ComparisonActualMismatch, actual.finish(testSummary()));
}

test "comparison hard bounds fail closed without untrusted allocation" {
    const t = std.testing;
    var storage: [block_capacity]u8 = undefined;
    var buffer = Buffer.init(&storage);
    try buffer.begin(1, 1, null);
    const oversized: [max_record - record_prefix + 1]u8 = @splat(0);
    try t.expectError(error.ComparisonRecordLength, buffer.emitBytes(.actual_input, .control, 0, &oversized));
    buffer = Buffer.init(&storage);
    try buffer.begin(1, 1, null);
    buffer.records = max_block_records;
    try t.expectError(error.ComparisonBudget, buffer.emitBytes(.actual_input, .control, 0, &.{}));
    buffer = Buffer.init(&storage);
    try buffer.begin(1, 1, null);
    buffer.state.append_sequence = max_block_appends;
    buffer.state.covered_sequence = max_block_appends;
    try t.expectError(error.ComparisonBudget, buffer.observeCovered(.service_checkpoint, .worker, 1));
    buffer = Buffer.init(&storage);
    buffer.state.append_sequence = max_appends;
    buffer.state.covered_sequence = max_appends;
    try buffer.begin(1, 1, null);
    try t.expectError(error.ComparisonBudget, buffer.observeCovered(.service_checkpoint, .worker, 1));
    buffer = Buffer.init(&storage);
    try buffer.begin(1, 1, null);
    buffer.used = block_capacity - trailer_bytes;
    try t.expectError(error.ComparisonBlockBudget, buffer.emitBytes(.actual_input, .control, 0, &.{}));
    buffer = Buffer.init(&storage);
    buffer.state.file_bytes = file_limit - minimum_block + 1;
    try buffer.begin(1, 1, null);
    try t.expectError(error.ComparisonBudget, buffer.finish(.{ .sequence = 1, .kind = .worker }));
    buffer = Buffer.init(&storage);
    try buffer.begin(1, 1, null);
    try t.expectError(error.ComparisonAnchor, buffer.observeCovered(.service_checkpoint, .worker, 0));
}

test "comparison global counters and operation identity continue across blocks" {
    const t = std.testing;
    var compact_storage: [8192]u8 = undefined;
    var compact: C.Buffer = .{ .bytes = &compact_storage };
    var header: C.Header = std.mem.zeroes(C.Header);
    header.wire_version = 1;
    header.scope = 1;
    header.max_cuts = 2;
    var compact_decoder: CR.Decoder = .{ .header = header };
    var storage: [block_capacity]u8 = undefined;
    var buffer = Buffer.init(&storage);
    var decoder: Decoder = .{};
    for (1..3) |sequence| {
        try compact.begin(null);
        const serial = try compact.beginCall(.{ .worker = .{} });
        try compact.result(.worker, .{ .returned = .{ .worker = false } });
        const compact_bytes = try compact.finish();
        const guide = try compact_decoder.decodeBlock(compact_bytes);
        try buffer.begin(sequence, serial, null);
        try buffer.emit(.worker_return, .control, 0, false);
        const bytes = try buffer.finish(.{ .sequence = sequence, .kind = .worker });
        _ = try decoder.decodeBlock(bytes, compact_bytes, &guide, testPayload);
        try t.expectEqualDeep(buffer.state, decoder.state);
        try t.expectEqual(@as(u64, sequence), decoder.state.append_sequence);
        try t.expectEqual(@as(u64, sequence), decoder.state.literal_sequence);
        try t.expectEqual(@as(u64, 0), decoder.state.covered_sequence);
    }
    try t.expectEqual(@as(u64, 2), decoder.state.blocks);
    try t.expectError(error.ComparisonOrder, buffer.begin(2, 3, null));
}
