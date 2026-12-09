//! Read-only debugger UI controller. Owns offline copies; accepts only owned
//! live views. Navigation cannot obtain or mutate a runtime/project pointer.
const std = @import("std");
const model = @import("sme-debug-model");
const panels = @import("sme-debug-panels");
const ui = @import("sme-ui");
const recompute = @import("sme-debug-recompute");
const semantic = @import("sme-debug-semantic-process");
pub const limits: model.protocol.Limits = .{ .max_encoded_bytes = 64 * 1024 * 1024, .max_retained_bytes = 64 * 1024 * 1024, .max_inputs = 65536, .max_schedule_entries = 65536 };
pub const page_size = 32;
/// Limit failed OS-cleanup retries without slowing normal process polling.
pub const CleanupRetry = struct {
    last_ms: ?u64 = null,
    pub fn claim(self: *CleanupRetry, current_ms: u64) bool {
        if (self.last_ms) |last| if (current_ms -| last < 1000) return false;
        self.last_ms = current_ms;
        return true;
    }
};
pub const Arguments = union(enum) { recording: struct { inputs: []const u8, schedule: []const u8 }, live: []const u8, semantic_replay: struct { bank: []const u8, state: u64, tape: []const u8 }, recompute: struct { bank: []const u8, frames: u32, inputs: []const u8, schedule: []const u8 } };
pub fn parseArguments(args: []const []const u8) !Arguments {
    if (args.len == 6 and std.mem.eql(u8, args[0], "--semantic-replay")) {
        if (args[1].len == 0 or args[3].len == 0 or !std.mem.eql(u8, args[4], "joint_service_reads") or !std.mem.eql(u8, args[5], "notified_v1")) return error.UnsupportedSemanticReplayProfile;
        const state = std.fmt.parseInt(u64, args[2], 10) catch return error.InvalidSemanticState;
        if (state == 0) return error.InvalidSemanticState;
        return .{ .semantic_replay = .{ .bank = args[1], .state = state, .tape = args[3] } };
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "--recording") and args[1].len != 0 and args[2].len != 0)
        return .{ .recording = .{ .inputs = args[1], .schedule = args[2] } };
    if (args.len == 2 and std.mem.eql(u8, args[0], "--connect") and args[1].len > 1 and args[1][0] == '@') return .{ .live = args[1] };
    if (args.len == 5 and std.mem.eql(u8, args[0], "--recompute") and args[1].len != 0 and args[3].len != 0 and args[4].len != 0) {
        const frames = std.fmt.parseInt(u32, args[2], 10) catch return error.InvalidRecomputeFrameCount;
        if (frames == 0 or frames > recompute.max_frames or frames % recompute.quantum_frames != 0) return error.InvalidRecomputeFrameCount;
        return .{ .recompute = .{ .bank = args[1], .frames = frames, .inputs = args[3], .schedule = args[4] } };
    }
    return error.ExpectedRecordingPairOrExplicitLocalAddress;
}
pub const Controller = struct {
    allocator: std.mem.Allocator,
    recording: model.RecordingModel = .{},
    recompute_outcome: ?recompute.Outcome = null,
    semantic_mode: bool = false,
    semantic_outcome: ?semantic.Outcome = null,
    semantic_issue: ?anyerror = null,
    panels: *panels.Panels,
    first_input: usize = 0,
    first_schedule: usize = 0,
    first_detail: usize = 0,
    detail_count: usize = 0,
    show_details: bool = false,
    show_status: bool = false,
    frozen_live: bool = false,
    selected_fact: ?panels.Fact = null,
    first_fact: usize = 0,
    fact_count: usize = 0,
    last_live_context: u64 = 0,
    last_live_storage: u64 = 0,
    last_live_incarnation: u64 = 0,
    last_live_sequence: u64 = 0,
    last_live_mode: u8 = 0,
    last_live_page: usize = 0,
    focused: bool = true,
    quit: bool = false,
    offline: bool = true,
    pub fn init(allocator: std.mem.Allocator) !Controller {
        return .{ .allocator = allocator, .panels = try panels.Panels.create(allocator, @sizeOf(panels.Panels)) };
    }
    pub fn deinit(self: *Controller) void {
        self.recording.deinit();
        self.panels.destroy();
        self.* = undefined;
    }
    pub fn open(self: *Controller, inputs: []const u8, schedule: []const u8) !void {
        self.offline = true;
        self.semantic_mode = false;
        self.semantic_outcome = null;
        self.semantic_issue = null;
        self.recompute_outcome = null;
        self.selected_fact = null;
        self.first_input = 0;
        self.first_schedule = 0;
        self.recording.open(self.allocator, inputs, schedule, limits) catch |err| {
            try self.panels.fromFailure(err);
            return err;
        };
        try self.rebuild();
    }
    pub fn failed(self: *Controller, err: anyerror) !void {
        if (self.semantic_mode) { self.semantic_issue = err; self.semantic_outcome = null; }
        self.frozen_live = false;
        self.selected_fact = null;
        try self.panels.fromFailure(err);
    }
    pub fn live(self: *Controller, value: ?*const model.LiveModel, state: panels.Connection, transport_drops: u64) !void {
        self.offline = false;
        self.semantic_mode = false;
        self.semantic_outcome = null;
        self.semantic_issue = null;
        const context = if (value) |v| v.subscription.context else 0;
        const storage = if (value) |v| v.subscription.storage_id else 0;
        const incarnation = if (value) |v| v.subscription.incarnation else 0;
        const same_identity = context == self.last_live_context and storage == self.last_live_storage and incarnation == self.last_live_incarnation;
        const selection = self.panels.selected;
        const selected_source = if (selection) |i| self.panels.rows[i].source_ordinal else null;
        const selected_sequence = if (selection) |i| self.panels.rows[i].debug_sequence else null;
        if (!same_identity or state != .connected) {
            self.frozen_live = false;
            self.selected_fact = null;
            self.first_detail = 0;
            self.last_live_context = context;
            self.last_live_storage = storage;
            self.last_live_incarnation = incarnation;
        }
        if (self.frozen_live) return; // Panels and selected Fact are already owned copies; transport keeps polling.
        const mode: u8 = if (self.selected_fact != null) 2 else if (self.show_status) 3 else if (self.show_details) 1 else 0;
        const page_index = if (mode == 2) self.first_fact else if (mode == 1 or mode == 3) self.first_detail else 0;
        const sequence: u64 = if (value) |v| if (v.latest) |h| h.sequence else 0 else 0;
        if (self.selected_fact) |*fact| {
            self.fact_count = try self.panels.fromFact(fact, state, self.first_fact);
        } else if (self.show_status) {
            self.detail_count = try self.panels.fromStatus(value, state, self.first_detail);
            if (self.first_detail >= self.detail_count and self.first_detail != 0) {
                self.first_detail = if (self.detail_count == 0) 0 else ((self.detail_count - 1) / panels.details_page_size) * panels.details_page_size;
                self.detail_count = try self.panels.fromStatus(value, state, self.first_detail);
            }
        } else if (self.show_details) {
            self.detail_count = try self.panels.fromDetails(if (value) |v| v.details else null, if (value) |v| v.details_publication else null, state, self.first_detail);
            if (self.first_detail >= self.detail_count and self.first_detail != 0) {
                self.first_detail = if (self.detail_count == 0) 0 else ((self.detail_count - 1) / panels.details_page_size) * panels.details_page_size;
                self.detail_count = try self.panels.fromDetails(if (value) |v| v.details else null, if (value) |v| v.details_publication else null, state, self.first_detail);
            }
        } else try self.panels.fromLive(value, state, transport_drops);
        if (same_identity and mode == self.last_live_mode and page_index == self.last_live_page) {
            if (selected_source != null and selected_sequence != null) {
                for (0..self.panels.count) |i| {
                    const row = &self.panels.rows[i];
                    if (row.source_ordinal == selected_source and row.debug_sequence == selected_sequence) {
                        try self.panels.select(i);
                        break;
                    }
                }
            } else if (sequence == self.last_live_sequence) {
                if (selection) |i| if (i < self.panels.count) { try self.panels.select(i); };
            }
        }
        self.last_live_sequence = sequence;
        self.last_live_mode = mode;
        self.last_live_page = page_index;
    }
    pub fn beginSemantic(self: *Controller) !void {
        self.recording.deinit();
        self.offline = true;
        self.semantic_mode = true;
        self.semantic_outcome = null;
        self.semantic_issue = null;
        self.recompute_outcome = null;
        self.selected_fact = null;
        self.frozen_live = false;
        try self.rebuild();
    }
    pub fn semanticFinished(self: *Controller, outcome: semantic.Outcome) !void {
        if (!self.semantic_mode) return error.InvalidSemanticMode;
        self.semantic_outcome = outcome;
        self.semantic_issue = null;
        try self.rebuild();
    }
    pub fn recomputed(self: *Controller, outcome: recompute.Outcome) !void {
        self.recompute_outcome = outcome;
        try self.rebuild();
    }
    fn rebuild(self: *Controller) !void {
        if (self.semantic_mode) {
            if (self.semantic_issue) |err| return self.panels.fromFailure(err);
            return self.panels.fromSemantic(self.semantic_outcome);
        }
        if (self.selected_fact) |*fact| {
            self.fact_count = try self.panels.fromFact(fact, .offline, self.first_fact);
            return;
        }
        try self.panels.fromRecording(&self.recording, self.first_input, self.first_schedule);
        if (self.recompute_outcome) |outcome| try self.panels.recomputeReport(outcome);
    }
    pub fn page(self: *Controller, forward: bool) !void {
        if (self.selected_fact != null) {
            self.first_fact = if (forward) @min(self.first_fact +| panels.details_page_size, if (self.fact_count == 0) 0 else ((self.fact_count - 1) / panels.details_page_size) * panels.details_page_size) else self.first_fact -| panels.details_page_size;
            if (self.offline) try self.rebuild() else {
                self.fact_count = try self.panels.fromFact(&self.selected_fact.?, self.panels.connection, self.first_fact);
                if (self.frozen_live) try self.panels.freezeLive(self.last_live_context, self.last_live_storage, self.last_live_incarnation, self.last_live_sequence);
            }
            return;
        }
        if (!self.offline) {
            self.frozen_live = false; // A different details page is a newly labeled publication, not the frozen sample.
            if (self.show_details or self.show_status) self.first_detail = if (forward) @min(self.first_detail +| panels.details_page_size, if (self.detail_count == 0) 0 else ((self.detail_count - 1) / panels.details_page_size) * panels.details_page_size) else self.first_detail -| panels.details_page_size;
            return;
        }
        const ni = self.recording.inputCount();
        const ns = self.recording.scheduleCount();
        self.first_input = if (forward) @min(self.first_input +| page_size, if (ni == 0) 0 else ((ni - 1) / page_size) * page_size) else self.first_input -| page_size;
        self.first_schedule = if (forward) @min(self.first_schedule +| page_size, if (ns == 0) 0 else ((ns - 1) / page_size) * page_size) else self.first_schedule -| page_size;
        try self.rebuild();
    }
    fn freezeForNavigation(self: *Controller) !void {
        if (!self.offline and self.panels.connection == .connected and !self.frozen_live) {
            self.frozen_live = true;
            try self.panels.freezeLive(self.last_live_context, self.last_live_storage, self.last_live_incarnation, self.last_live_sequence);
        }
    }
    pub fn handle(self: *Controller, event: *const ui.input.Event) !void {
        try event.validate();
        switch (event.payload) {
            .close => self.quit = true,
            .focus => |focused| self.focused = focused,
            .key => |key| {
                if (!self.focused or !key.down or key.repeat or key.modifiers.ctrl or key.modifiers.alt or key.modifiers.gui) return;
                switch (key.scan) {
                    41 => self.quit = true, // Escape
                    43 => { // Tab exits exact-fact view or toggles live diagnostics.
                        self.frozen_live = false;
                        self.show_status = false;
                        self.first_detail = 0;
                        if (self.selected_fact != null) {
                            self.selected_fact = null;
                            if (self.offline) try self.rebuild();
                        } else if (!self.offline) self.show_details = !self.show_details;
                    },
                    22 => if (!self.offline) { // S: full owned status, including stream-fault provenance.
                        self.frozen_live = false;
                        self.selected_fact = null;
                        self.show_status = !self.show_status;
                        self.show_details = false;
                        self.first_detail = 0;
                    },
                    44 => if (!self.offline) { // Space resumes the current owned stream.
                        self.frozen_live = false;
                        self.selected_fact = null;
                        try self.panels.select(null);
                    },
                    40 => if (self.panels.selected) |index| { // Enter freezes an owned trace fact, never a runtime pointer.
                        if (self.panels.rowAt(index).?.fact) |fact| {
                            self.selected_fact = fact;
                            self.first_fact = 0;
                            if (self.offline) try self.rebuild() else {
                                self.fact_count = try self.panels.fromFact(&self.selected_fact.?, self.panels.connection, 0);
                                if (self.frozen_live) try self.panels.freezeLive(self.last_live_context, self.last_live_storage, self.last_live_incarnation, self.last_live_sequence);
                            }
                        }
                    },
                    75 => try self.page(false), // Page Up
                    78 => try self.page(true), // Page Down
                    81 => if (self.panels.count != 0) {
                        try self.freezeForNavigation();
                        try self.panels.select(@min((self.panels.selected orelse 0) + 1, self.panels.count - 1));
                    },
                    82 => if (self.panels.count != 0) {
                        try self.freezeForNavigation();
                        try self.panels.select((self.panels.selected orelse 0) -| 1);
                    },
                    else => {},
                }
            },
            else => {}, // No text, clipboard, authoring or runtime control channel.
        }
    }
};
