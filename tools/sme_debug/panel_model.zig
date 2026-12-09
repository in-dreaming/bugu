//! Bounded read-only GPU-panel input shared by live and offline inspection.
//! Every timeline row retains the exact typed fact; absent producer sections are
//! visibly unavailable. Formatting never calls an audio/runtime API.
const std = @import("std");
const music = @import("music");
const model = @import("sme-debug-model");
const trace = music.trace;
const semantic = @import("sme-debug-semantic-process");
pub const max_rows = 80;
pub const details_page_size = 64;
pub const details_version = music.RuntimeObserverDetailsV3.version;
pub const Details = music.RuntimeObserverDetailsV3.Details;
pub const DetailsPublication = music.RuntimeObserverDetailsV3.Publication;
pub const text_bytes = 224;
pub const Tone = enum { normal, warning, unavailable, heading };
pub const Connection = enum { disconnected, connecting, connected, runtime_closed, failed, offline };
pub const Fact = union(enum) { input: trace.Input, schedule: trace.ScheduleEntry };
pub const Row = struct {
    tone: Tone,
    text: [text_bytes]u8,
    length: u16,
    source_ordinal: ?u64,
    debug_sequence: ?u64,
    fact: ?Fact,
    pub fn label(self: *const Row) []const u8 { return self.text[0..self.length]; }
};
comptime { @setEvalBranchQuota(30_000); music.RuntimeObserverV1.requireOwnedValue(Row); }
pub const Panels = struct {
    allocator: std.mem.Allocator,
    rows: [max_rows]Row,
    count: usize,
    truncated: bool,
    connection: Connection,
    selected: ?usize,

    pub fn create(allocator: std.mem.Allocator, budget: usize) !*Panels {
        if (budget < @sizeOf(Panels)) return error.ObserverBudgetExceeded;
        const self = try allocator.create(Panels);
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.connection = .disconnected;
        self.selected = null;
        for (&self.rows) |*row| { row.source_ordinal = null; row.debug_sequence = null; row.fact = null; }
        return self;
    }
    pub fn destroy(self: *Panels) void { self.allocator.destroy(self); }
    fn clear(self: *Panels, connection: Connection) void {
        self.count = 0;
        self.truncated = false;
        self.connection = connection;
        self.selected = null;
    }
    fn line(self: *Panels, tone: Tone, comptime format: []const u8, values: anytype) !?*Row {
        if (self.count == max_rows) { self.truncated = true; return null; }
        const row = &self.rows[self.count];
        const text = try std.fmt.bufPrint(&row.text, format, values);
        row.tone = tone;
        row.length = @intCast(text.len);
        row.source_ordinal = null;
        row.debug_sequence = null;
        row.fact = null;
        self.count += 1;
        return row;
    }
    fn input(self: *Panels, ordinal: u64, sequence: ?u64, fact: trace.Input) !void {
        const row = (try self.line(.normal, "Input #{d} {s}: accepted={d}, tick={d}, order={d}", .{ ordinal, @tagName(fact.payload), fact.position.accepted_control_frame, fact.position.control_tick, fact.position.input_order })) orelse return;
        row.source_ordinal = ordinal;
        row.debug_sequence = sequence;
        row.fact = .{ .input = fact };
    }
    fn schedule(self: *Panels, ordinal: u64, sequence: ?u64, fact: trace.ScheduleEntry) !void {
        const row = (switch (fact) {
            .event => |event| try self.line(.normal, "Schedule #{d} {s}: accepted={d}, planned={d}, executed={d}, effective={d}", .{ ordinal, @tagName(event.kind), event.accepted_control_frame, event.planned_frame, event.executed_frame, event.effective_frame }),
            .layer_automation => |event| try self.line(.normal, "Layer #{d}: planned={d}, actual={d}, cursor={d}, release={d}", .{ ordinal, event.planned_frame, event.actual_frame, event.source_start_cursor, event.release_frontier }),
            else => try self.line(.normal, "Schedule #{d}: {s} (exact typed fact retained)", .{ ordinal, @tagName(fact) }),
        }) orelse return;
        row.source_ordinal = ordinal;
        row.debug_sequence = sequence;
        row.fact = .{ .schedule = fact };
    }
    fn unavailable(self: *Panels) !void {
        _ = try self.line(.unavailable, "Unavailable: tempo/meter/cue and full selector history", .{});
        _ = try self.line(.unavailable, "Unavailable: group/layer meter, filter/send and stream watermarks", .{});
        _ = try self.line(.unavailable, "Unavailable: bus detector/meter and generation/rollback panels", .{});
        _ = try self.line(.unavailable, "Unavailable: fenced snapshot and replay equivalence verdict", .{});
    }
    pub fn freezeLive(self: *Panels, context: u64, storage: u64, incarnation: u64, sequence: u64) !void {
        if (self.count == 0) return;
        const row = &self.rows[0];
        const text = try std.fmt.bufPrint(&row.text, "FROZEN owned view context {d} storage {d}/{d} sequence {d}; Space/Tab resume", .{ context, storage, incarnation, sequence });
        row.length = @intCast(text.len);
        row.tone = .warning;
    }
    pub fn fromFailure(self: *Panels, err: anyerror) !void {
        self.clear(.failed);
        _ = try self.line(.heading, "SME debugger: failed", .{});
        _ = try self.line(.warning, "{s}; no replay equivalence claimed", .{@errorName(err)});
    }
    pub fn fromLive(self: *Panels, live: ?*const model.LiveModel, connection: Connection, transport_drops: u64) !void {
        self.clear(connection);
        _ = try self.line(.heading, "SME runtime observer: {s}", .{@tagName(connection)});
        if (live) |view| {
            // The immutable footer is newer than every retained frame. A
            // reconnect may receive that footer without receiving any frame.
            const final_status: ?music.MusicRuntimeStatusV1 = if (view.footer) |footer| footer.last_status else if (view.latest) |header| header.status else null;
            if (final_status) |status| {
                if (view.footer) |footer| {
                    _ = try self.line(.normal, "Final debug attempts {d}; status observation {d}; context {d}", .{ footer.attempted_publications, status.observation_sequence, status.context });
                } else if (view.latest) |header| {
                    _ = try self.line(.normal, "Debug sequence {d}; status observation {d}; context {d}", .{ header.sequence, status.observation_sequence, status.context });
                }
                _ = try self.line(.normal, "State {s}; committed state {d}; segment {d}; pending={any}", .{ @tagName(status.state), @intFromEnum(status.committed_state), @intFromEnum(status.committed_segment), status.pending });
                _ = try self.line(.normal, "Observed Render frame {d}; transport epoch {d}; sample leases {d}", .{ status.render_frame, status.transport_epoch, status.outstanding_sample_leases });
                _ = try self.line(if (status.stream_fault != null) .warning else .normal, "Stream faults {d}; detail loss {d}; retiring={any}; S: full owned status", .{ status.stream_fault_count, status.stream_fault_details_dropped, status.stream_fault_group_retirement_pending });
                if (status.bank) |bank| {
                    _ = try self.line(.normal, "Bank slot {d}/{d}; existing asset generation {d}", .{ bank.handle.index, bank.handle.generation, bank.asset_generation });
                } else _ = try self.line(.normal, "No bank in this status observation", .{});
            } else {
                _ = try self.line(.unavailable, "Waiting for the first owned status/trace publication", .{});
            }
            const source_loss: ?music.RuntimeObserverV1.Loss = if (view.footer) |footer| footer.loss else if (view.latest) |header| header.loss else null;
            if (source_loss) |loss| {
                _ = try self.line(if (view.saw_debug_loss or transport_drops != 0) .warning else .normal, "Debug loss: publications={d}, records={d}, unsent transport frames={d}, skipped={d}", .{ loss.dropped_publications, loss.dropped_records, transport_drops, view.skipped_publications });
            } else {
                _ = try self.line(.unavailable, "Debug loss: source unavailable; unsent transport frames={d}, skipped={d}", .{ transport_drops, view.skipped_publications });
            }
            if (final_status != null) {
                _ = try self.line(.warning, "Canonical history incomplete={any}; no complete recording/recompute claim", .{view.canonical_history_incomplete});
            } else {
                _ = try self.line(.unavailable, "Canonical history incomplete=unavailable; no complete recording/recompute claim", .{});
            }
            if (view.details_publication != null) {
                _ = try self.line(.normal, "Tab: owned transport/selector/layer/bus/current DSP/stream/generation", .{});
                _ = try self.line(.unavailable, "Not a fenced snapshot or replay equivalence verdict", .{});
            } else try self.unavailable();
            if (view.latest) |header| {
                if (view.footer != null and header.record_count != 0) _ = try self.line(.normal, "Retained timeline from debug sequence {d}", .{header.sequence});
                for (0..header.record_count) |index| {
                    const record = view.recordAt(index).?;
                    switch (record.fact) { .input => |fact| try self.input(record.source_ordinal, record.sequence, fact), .schedule => |fact| try self.schedule(record.source_ordinal, record.sequence, fact) }
                }
            }
            if (view.footer) |footer| _ = try self.line(.warning, "Closed: {s}; final frame {d}", .{ @tagName(footer.reason), footer.last_status.render_frame });
        } else {
            _ = try self.line(.unavailable, "No accepted live session", .{});
            try self.unavailable();
        }
    }
    pub fn fromStatus(self: *Panels, live: ?*const model.LiveModel, connection: Connection, first: usize) !usize {
        self.clear(connection);
        _ = try self.line(.heading, "Owned runtime status: {s}; S/Tab timeline; PgUp/PgDn fields", .{@tagName(connection)});
        const view = live orelse {
            _ = try self.line(.unavailable, "No accepted status publication", .{});
            return 0;
        };
        const status: *const music.MusicRuntimeStatusV1 = if (view.footer) |*footer| &footer.last_status else if (view.latest) |*header| &header.status else {
            _ = try self.line(.unavailable, "No accepted status publication", .{});
            return 0;
        };
        _ = try self.line(.warning, "{s}; owned status observation {d}; not current mutable runtime state", .{ if (view.footer != null) "Final footer" else "Diagnostic publication", status.observation_sequence });
        var writer: DetailWriter = .{ .panels = self, .first = first };
        try writer.walk("status", status);
        self.truncated = first +| details_page_size < writer.ordinal;
        _ = try self.line(.normal, "Status fields {d}..{d} of {d}", .{ @min(first, writer.ordinal), @min(first +| details_page_size, writer.ordinal), writer.ordinal });
        return writer.ordinal;
    }
    /// Every owned field is inspectable, including IEEE float bit patterns.
    /// Pagination bounds retained rows; no runtime lookup or late sampling.
    pub fn fromDetails(self: *Panels, snapshot: ?*const Details, publication: ?DetailsPublication, connection: Connection, first: usize) !usize {
        self.clear(connection);
        _ = try self.line(.heading, "Owned diagnostics: {s}; Tab timeline; PgUp/PgDn fields", .{@tagName(connection)});
        _ = try self.line(.warning, "Control-owned sample, NOT globally fenced; float fields show value and exact IEEE bits", .{});
        const stamp = publication orelse {
            _ = try self.line(.unavailable, "Details unavailable: not negotiated or no paired publication", .{});
            return 0;
        };
        _ = try self.line(.normal, "Debug sequence {d}; sample {s}; fields from {d}", .{ stamp.sequence, @tagName(stamp.sample_state), first });
        if (stamp.sample_state != .sampled or snapshot == null) {
            _ = try self.line(.unavailable, "No values for this publication; previous samples are not substituted", .{});
            return 0;
        }
        _ = try self.line(.normal, "DSP: raw_current = Hz for lowpass, linear gain for send; route_gain and wet are separate scalars", .{});
        _ = try self.line(.normal, "Layer routes: prepared M3 ingress ownership, not executed routing; empty means no matching configured M3 lanes", .{});
        _ = try self.line(.warning, "DSP frame and group frame are independent observations; not audible output, command targets, or a global fence", .{});
        var writer: DetailWriter = .{ .panels = self, .first = first };
        try writer.walk("details", snapshot.?);
        self.truncated = first +| details_page_size < writer.ordinal;
        _ = try self.line(.normal, "Owned fields {d}..{d} of {d}", .{ @min(first, writer.ordinal), @min(first +| details_page_size, writer.ordinal), writer.ordinal });
        return writer.ordinal;
    }
    pub fn fromFact(self: *Panels, fact: *const Fact, connection: Connection, first: usize) !usize {
        self.clear(connection);
        _ = try self.line(.heading, "Exact typed trace fields; Tab back; PgUp/PgDn fields", .{});
        _ = try self.line(.warning, "Recorded fact, not recomputed success or current runtime state", .{});
        var writer: DetailWriter = .{ .panels = self, .first = first };
        try writer.walk("fact", fact);
        self.truncated = first +| details_page_size < writer.ordinal;
        _ = try self.line(.normal, "Fields {d}..{d} of {d}", .{ @min(first, writer.ordinal), @min(first +| details_page_size, writer.ordinal), writer.ordinal });
        return writer.ordinal;
    }
    const DetailWriter = struct {
        panels: *Panels,
        first: usize,
        ordinal: usize = 0,
        fn emit(self: *DetailWriter, path: []const u8, comptime format: []const u8, values: anytype) !void {
            defer self.ordinal += 1;
            if (self.ordinal < self.first or self.ordinal - self.first >= details_page_size) return;
            var value_buffer: [64]u8 = undefined;
            const value = try std.fmt.bufPrint(&value_buffer, format, values);
            _ = try self.panels.line(.normal, "{s}: {s}", .{ path, value });
        }
        fn walk(self: *DetailWriter, path: []const u8, value: anytype) anyerror!void {
            const T = @typeInfo(@TypeOf(value)).pointer.child;
            switch (@typeInfo(T)) {
                .@"struct" => |info| inline for (info.fields) |field| {
                    var name: [160]u8 = undefined;
                    const child = try std.fmt.bufPrint(&name, "{s}.{s}", .{ path, field.name });
                    try self.walk(child, &@field(value.*, field.name));
                },
                .array => |info| {
                    if (info.child == u8 and info.len == 32) {
                        try self.emit(path, "{x}", .{value.*});
                    } else for (value, 0..) |*element, index| {
                        if (@typeInfo(info.child) == .optional and element.* == null) continue;
                        var name: [160]u8 = undefined;
                        const child = try std.fmt.bufPrint(&name, "{s}[{d}]", .{ path, index });
                        try self.walk(child, element);
                    }
                },
                .optional => if (value.*) |*present| try self.walk(path, present) else try self.emit(path, "unavailable", .{}),
                .@"enum" => |info| {
                    if (info.is_exhaustive) try self.emit(path, "{s}", .{@tagName(value.*)}) else try self.emit(path, "{d}", .{@intFromEnum(value.*)});
                },
                .@"union" => switch (value.*) {
                    inline else => |*payload, tag| {
                        var name: [160]u8 = undefined;
                        const child = try std.fmt.bufPrint(&name, "{s}.{s}", .{ path, @tagName(tag) });
                        try self.walk(child, payload);
                    },
                },
                .void => try self.emit(path, "present", .{}),
                .float => try self.emit(path, "{d}", .{value.*}),
                .bool => try self.emit(path, "{any}", .{value.*}),
                .int => |info| {
                    if ((info.bits == 32 or info.bits == 64) and std.mem.startsWith(u8, path, "details.") and std.mem.endsWith(u8, path, "_bits")) {
                        const Float = if (info.bits == 32) f32 else f64;
                        try self.emit(path, "{e} [0x{x}]", .{ @as(Float, @bitCast(value.*)), value.* });
                    } else try self.emit(path, "{d}", .{value.*});
                },
                else => @compileError("Unsupported owned diagnostics field " ++ @typeName(T)),
            }
        }
    };
    pub fn fromRecording(self: *Panels, recording: *const model.RecordingModel, first_input: usize, first_schedule: usize) !void {
        self.clear(.offline);
        _ = try self.line(.heading, "SME recording inspector: {s}", .{@tagName(recording.state)});
        _ = try self.line(.warning, "Inspection-only state: {s}; no replay verdict from the reader", .{@tagName(recording.recomputeState())});
        try self.unavailable();
        const input_count = @min(@as(usize, 32), recording.inputCount() -| first_input);
        const schedule_count = @min(@as(usize, 32), recording.scheduleCount() -| first_schedule);
        for (0..input_count) |i| { const row = recording.inputAt(first_input + i).?; try self.input(row.ordinal, null, row.fact); }
        for (0..schedule_count) |i| { const row = recording.scheduleAt(first_schedule + i).?; try self.schedule(row.ordinal, null, row.fact); }
        self.truncated = self.truncated or recording.inputCount() -| first_input > input_count or recording.scheduleCount() -| first_schedule > schedule_count;
    }
    pub fn fromSemantic(self: *Panels, outcome: ?semantic.Outcome) !void {
        self.clear(.offline);
        _ = try self.line(.heading, "Semantic replay: fresh same-executable process", .{});
        _ = try self.line(.normal, "Explicit profile: wire6 joint_service_reads / notified_v1; null48000 stereo256", .{});
        _ = try self.line(.warning, "This is a replay result view, not a live snapshot or compatibility trace timeline", .{});
        const result = outcome orelse {
            _ = try self.line(.normal, "Running; no success inferred. Escape cancels and waits for actual process cleanup.", .{});
            return;
        };
        _ = try self.line(if (result.state == .complete) .normal else .warning, "Process outcome: {s}; reaped={any}", .{ @tagName(result.state), result.process_reaped });
        if (result.failure) |err| _ = try self.line(.warning, "Process/report error: {s}; no replay success", .{@errorName(err)});
        if (result.report) |report| {
            _ = try self.line(if (report.verdict == .replayed) .normal else .warning, "Accepted child report: {s}; native cleanup: {s}", .{ @tagName(report.verdict), @tagName(report.cleanup) });
            _ = try self.line(.normal, "Executable SHA256: {x}", .{report.executable_sha256});
            _ = try self.line(.normal, "Report schema {d}; wire {d}; mode {s}; failure {s}", .{ report.schema_version, report.wire_version, @tagName(report.mode), @tagName(report.failure) });
        } else _ = try self.line(.unavailable, "No accepted semantic report; no replay verdict", .{});
        _ = try self.line(.warning, "OS reaping/cancellation alone does not prove native graceful join or replay equivalence", .{});
    }
    pub fn recomputeReport(self: *Panels, outcome: anytype) !void {
        // The caller supplies an actual Runner result, never inspection state.
        switch (outcome) {
            .verified_inputs_and_schedule => |result| {
                _ = try self.line(.heading, "Fresh compatibility owner: inputs {d} and schedule {d} EXACTLY MATCH", .{ result.input_count, result.schedule_count });
                _ = try self.line(.warning, "PCM not compared; not a general live replay verdict", .{});
            },
            .unavailable => |reason| { _ = try self.line(.unavailable, "Fresh comparison unavailable: {s}", .{@tagName(reason)}); },
        }
    }
    pub fn rowAt(self: *const Panels, index: usize) ?*const Row { return if (index < self.count) &self.rows[index] else null; }
    pub fn select(self: *Panels, index: ?usize) !void {
        if (index) |value| if (value >= self.count) return error.InvalidRow;
        self.selected = index;
    }
};
