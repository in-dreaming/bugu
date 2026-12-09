//! Bounded, reusable Control-side script and receipt ledger for the owned
//! four-state scene cycle. No renderer, Worker, filesystem or raw-runtime access.
//! Observations are not authority tokens: production admission must independently
//! recheck the live source and retirement state when accepting each request.
const std = @import("std");
const music = @import("bugu_audio").music;
pub const StateId = music.MusicStateId;
pub const BankRef = music.MusicBankRefV1;
pub const Ticket = music.MusicRequestTicketV1;
pub const Receipt = music.MusicRuntimeReceiptV1;
pub const max_script_bytes: usize = 16 * 1024;
pub const max_actions: usize = 16;
pub const max_frames: u64 = 1_048_576;
pub const quantum_frames: u64 = 256;
pub const fade_frames: u64 = 6000;
pub const schema = "bugu.sme.scene-cycle-script/v1";

pub const Scene = struct { name: []const u8, state: StateId };
pub const Catalog = struct {
    const Name = struct { bytes: [32]u8 = @splat(0), len: u8 = 0 };
    names: [4]Name,
    states: [4]StateId,

    /// The caller resolves these four states from the admitted bank in cycle
    /// order. Script text never supplies arbitrary numeric state IDs.
    pub fn init(scenes: [4]Scene) !Catalog {
        var result: Catalog = undefined;
        for (scenes, 0..) |scene, i| {
            if (scene.name.len == 0 or scene.name.len > 32 or scene.state.value() == 0) return error.InvalidSceneCatalog;
            for (scene.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSceneCatalog;
            for (scenes[0..i]) |prior| {
                if (prior.state == scene.state or std.mem.eql(u8, prior.name, scene.name)) return error.InvalidSceneCatalog;
            }
            result.names[i] = .{};
            @memcpy(result.names[i].bytes[0..scene.name.len], scene.name);
            result.names[i].len = @intCast(scene.name.len);
            result.states[i] = scene.state;
        }
        return result;
    }
    pub fn validate(self: *const Catalog) !void {
        for (0..4) |i| {
            const name = &self.names[i];
            if (name.len == 0 or name.len > name.bytes.len or self.states[i].value() == 0) return error.InvalidSceneCatalog;
            const bytes = name.bytes[0..name.len];
            for (bytes) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSceneCatalog;
            for (0..i) |prior| {
                const previous = &self.names[prior];
                if (self.states[prior] == self.states[i] or std.mem.eql(u8, previous.bytes[0..previous.len], bytes)) return error.InvalidSceneCatalog;
            }
        }
    }
    pub fn index(self: *const Catalog, name: []const u8) !u8 {
        try self.validate();
        for (self.names, 0..) |value, i| {
            if (std.mem.eql(u8, value.bytes[0..value.len], name)) return @intCast(i);
        }
        return error.UnknownScene;
    }
};

pub const Operation = enum { start, state, stop };
pub const Action = struct {
    action_id: u32,
    at_frame: u64,
    deadline_frame: u64,
    operation: Operation,
    scene_index: ?u8,
    state: ?StateId,
};
// Zig's general JSON decoder permits integer strings and numeric enum tags.
// This external contract intentionally does not: JSON Schema field types and
// exact operation/expected names must agree with the executable parser.
fn JsonUnsigned(comptime T: type) type {
    return struct {
        value: T,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
            return .{ .value = try std.json.innerParse(T, allocator, source, options) };
        }
    };
}
fn JsonNamedEnum(comptime T: type) type {
    return struct {
        value: T,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            const name = try std.json.innerParse([]const u8, allocator, source, options);
            return .{ .value = std.meta.stringToEnum(T, name) orelse return error.InvalidEnumTag };
        }
    };
}
const WireAction = struct {
    action_id: JsonUnsigned(u32),
    at_frame: JsonUnsigned(u64),
    deadline_frame: JsonUnsigned(u64),
    operation: JsonNamedEnum(Operation),
    scene: ?[]const u8,
    expected: JsonNamedEnum(enum { executed }),
};
const Wire = struct { schema: []const u8, actions: []const WireAction };
pub const Program = struct {
    actions: [max_actions]Action = undefined,
    count: usize = 0,
    catalog: Catalog,

    /// Also validate value-constructed programs; parsing is not a capability.
    pub fn validate(self: *const Program) !void {
        if (self.count < 6 or self.count > max_actions or (self.count - 2) % 4 != 0) return error.InvalidActionCount;
        try self.catalog.validate();
        var current: u8 = 0;
        var previous_at: u64 = 0;
        for (self.actions[0..self.count], 0..) |action, i| {
            if (action.action_id != i + 1) return error.InvalidActionOrder;
            if (action.at_frame % quantum_frames != 0 or action.deadline_frame % quantum_frames != 0 or
                action.at_frame >= action.deadline_frame or action.deadline_frame > max_frames or
                (i != 0 and action.at_frame < previous_at)) return error.InvalidFrameWindow;
            if (action.operation == .stop) {
                if (action.scene_index != null or action.state != null) return error.UnexpectedStopScene;
            } else {
                const scene_index = action.scene_index orelse return error.MissingScene;
                if (scene_index >= 4 or action.state == null or action.state.? != self.catalog.states[scene_index]) return error.UnknownScene;
            }
            if (i == 0) {
                if (action.operation != .start or action.scene_index.? != 0 or action.at_frame != 0) return error.InvalidActionOrder;
            } else if (i == self.count - 1) {
                if (action.operation != .stop or current != 0) return error.InvalidActionOrder;
            } else {
                if (action.operation != .state) return error.InvalidActionOrder;
                const next_index: u8 = (current + 1) % 4;
                if (action.scene_index.? != next_index) return error.IllegalSceneEdge;
                current = next_index;
            }
            previous_at = action.at_frame;
        }
    }

    /// Parsing is startup-only. The temporary JSON allocation is bounded by the
    /// byte cap and released before returning a value with no borrowed strings.
    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, catalog: Catalog) !Program {
        if (bytes.len == 0 or bytes.len > max_script_bytes) return error.ScriptByteBudgetExceeded;
        try catalog.validate();
        var parsed = try std.json.parseFromSlice(Wire, allocator, bytes, .{ .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error", .allocate = .alloc_always });
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.schema, schema)) return error.UnsupportedScriptVersion;
        const actions = parsed.value.actions;
        // At least one complete cycle, and no partial cycle disguised as a
        // persistent scene. This bounded contract supports one to three cycles.
        if (actions.len < 6 or actions.len > max_actions or (actions.len - 2) % 4 != 0) return error.InvalidActionCount;
        var result: Program = .{ .catalog = catalog };
        var current: u8 = 0;
        var previous_at: u64 = 0;
        for (actions, 0..) |action, i| {
            if (action.action_id.value != i + 1) return error.InvalidActionOrder;
            if (action.at_frame.value % quantum_frames != 0 or action.deadline_frame.value % quantum_frames != 0 or
                action.at_frame.value >= action.deadline_frame.value or action.deadline_frame.value > max_frames or
                (i != 0 and action.at_frame.value < previous_at)) return error.InvalidFrameWindow;
            var scene_index: ?u8 = null;
            var state: ?StateId = null;
            if (action.operation.value != .stop) {
                scene_index = try catalog.index(action.scene orelse return error.MissingScene);
                state = catalog.states[scene_index.?];
            } else if (action.scene != null) return error.UnexpectedStopScene;
            if (i == 0) {
                if (action.operation.value != .start or scene_index.? != 0 or action.at_frame.value != 0) return error.InvalidActionOrder;
            } else if (i == actions.len - 1) {
                if (action.operation.value != .stop or current != 0) return error.InvalidActionOrder;
            } else {
                if (action.operation.value != .state) return error.InvalidActionOrder;
                const next_index: u8 = (current + 1) % 4;
                if (scene_index.? != next_index) return error.IllegalSceneEdge;
                current = next_index;
            }
            result.actions[i] = .{ .action_id = action.action_id.value, .at_frame = action.at_frame.value, .deadline_frame = action.deadline_frame.value, .operation = action.operation.value, .scene_index = scene_index, .state = state };
            previous_at = action.at_frame.value;
        }
        result.count = actions.len;
        try result.validate();
        return result;
    }
};

pub const Fact = struct {
    action_id: u32 = 0,
    ticket: ?Ticket = null,
    submitted_frame: ?u64 = null,
    accepted_control_tick: ?u64 = null,
    accepted_render_frame: ?u64 = null,
    accepted_observed_frame: ?u64 = null,
    terminal_observed_frame: ?u64 = null,
    effective_frame: ?u64 = null,
    settled_frame: ?u64 = null,
    settled_segment: ?u64 = null,
    settled_source_incarnation: ?u64 = null,
};
pub const Runner = struct {
    pub const Phase = enum { ready, receipts, settlement, stop_drain, complete };
    program: Program,
    bank: BankRef,
    facts: [max_actions]Fact = @splat(.{}),
    cursor: usize = 0,
    phase: Phase = .ready,
    last_observed_frame: u64 = 0,

    pub fn init(program: Program, bank: BankRef) !Runner {
        try program.validate();
        if (bank.context == 0 or bank.asset_generation == 0 or bank.handle.generation == 0) return error.InvalidRunnerInput;
        return .{ .program = program, .bank = bank };
    }
    pub fn isComplete(self: *const Runner) bool {
        return self.phase == .complete;
    }
    pub fn currentAction(self: *const Runner) ?Action {
        if (self.cursor >= self.program.count) return null;
        return self.program.actions[self.cursor];
    }
    fn withinDeadline(self: *const Runner, frame: u64) !void {
        if (frame > max_frames) return error.SceneFrameBudgetExceeded;
        if (frame < self.last_observed_frame) return error.StaleObservation;
        if (self.currentAction()) |action| if (frame > action.deadline_frame) return error.ActionDeadlineExceeded;
    }
    /// Caller may submit only the returned action through the typed public API.
    /// A previous execution receipt alone never advances this cursor.
    pub fn next(self: *const Runner, frame: u64) !?Action {
        try self.withinDeadline(frame);
        if (self.phase != .ready) return null;
        const action = self.currentAction() orelse return error.InvalidRunnerState;
        if (frame < action.at_frame) return null;
        return action;
    }
    /// Bind the actual returned ticket, not a predicted sequence number.
    pub fn submitted(self: *Runner, ticket: Ticket, frame: u64) !void {
        const action = (try self.next(frame)) orelse return error.SubmissionNotReady;
        if (ticket.context != self.bank.context or !std.meta.eql(ticket.bank, self.bank) or ticket.request_id == 0) return error.WrongTicket;
        for (self.facts[0..self.cursor]) |fact| if (fact.ticket) |prior| {
            if (prior.request_id == ticket.request_id) return error.DuplicateTicket;
        };
        self.facts[self.cursor] = .{ .action_id = action.action_id, .ticket = ticket, .submitted_frame = frame };
        self.last_observed_frame = frame;
        self.phase = .receipts;
    }
    pub fn observe(self: *Runner, receipt: Receipt, observed_frame: u64) !void {
        try self.withinDeadline(observed_frame);
        if (self.phase != .receipts) return error.UnexpectedReceipt;
        const fact = &self.facts[self.cursor];
        if (receipt.version != 1 or !std.meta.eql(receipt.ticket, fact.ticket.?)) return error.WrongTicket;
        if (observed_frame < fact.submitted_frame.?) return error.StaleObservation;
        switch (receipt.event) {
            .accepted => |accepted| {
                if (fact.accepted_control_tick != null) return error.DuplicateAcceptedReceipt;
                if (accepted.control_tick == 0 or accepted.render_frame < fact.submitted_frame.? or accepted.render_frame > observed_frame) return error.InvalidReceiptOrder;
                fact.accepted_control_tick = accepted.control_tick;
                fact.accepted_render_frame = accepted.render_frame;
                fact.accepted_observed_frame = observed_frame;
                self.last_observed_frame = observed_frame;
            },
            .terminal => |terminal| {
                if (fact.accepted_control_tick == null) return error.TerminalBeforeAccepted;
                if (terminal != .executed) return error.UnexpectedTerminal;
                const executed = terminal.executed;
                try executed.token.validate();
                if (executed.outcome != .executed or executed.token.context.value() != self.bank.context or executed.token.asset_generation.value() != self.bank.asset_generation) return error.WrongPhaseIdentity;
                if (executed.effective_frame < fact.accepted_render_frame.? or executed.effective_frame > observed_frame) return error.InvalidReceiptOrder;
                fact.terminal_observed_frame = observed_frame;
                fact.effective_frame = executed.effective_frame;
                self.last_observed_frame = observed_frame;
                self.phase = if (self.program.actions[self.cursor].operation == .stop) .stop_drain else .settlement;
            },
        }
    }
    /// Pass the actual owner.sceneProgress observation. It is deliberately not
    /// persisted as a reusable permission for a later production submission.
    pub fn settled(self: *Runner, progress: anytype) !bool {
        return self.settledWithTrackCount(progress, 4);
    }
    /// Explicit V2 only. The owner supplies the target count resolved from the
    /// verified bundle; an observation cannot choose its own expected count.
    pub fn settledV2(self: *Runner, progress: anytype, expected_window_count: u32) !bool {
        if (expected_window_count < 1 or expected_window_count > 4) return error.WrongSettledScene;
        return self.settledWithTrackCount(progress, expected_window_count);
    }
    fn settledWithTrackCount(self: *Runner, progress: anytype, expected_window_count: u32) !bool {
        try self.withinDeadline(progress.render_frame);
        if (self.phase != .settlement) return error.SettlementNotExpected;
        const fact = &self.facts[self.cursor];
        if (progress.render_frame < fact.terminal_observed_frame.?) return error.StaleObservation;
        if (!progress.settled) {
            self.last_observed_frame = progress.render_frame;
            return false;
        }
        const action = self.program.actions[self.cursor];
        if (progress.state != action.state.? or progress.segment == 0 or progress.window_count != expected_window_count or progress.source_incarnation == 0) return error.WrongSettledScene;
        if (action.operation == .state and progress.render_frame - fact.effective_frame.? < fade_frames) return error.PrematureSettlement;
        self.last_observed_frame = progress.render_frame;
        fact.settled_frame = progress.render_frame;
        fact.settled_segment = progress.segment;
        fact.settled_source_incarnation = progress.source_incarnation;
        self.cursor += 1;
        self.phase = .ready;
        return true;
    }
    /// The demo supplies the conjunction of its actual shutdown/stop resource
    /// observations. A stop execution receipt does not imply resources drained.
    pub fn drained(self: *Runner, frame: u64, actual_drained: bool) !bool {
        try self.withinDeadline(frame);
        if (self.phase != .stop_drain) return error.StopDrainNotExpected;
        const fact = &self.facts[self.cursor];
        if (frame < fact.terminal_observed_frame.?) return error.StaleObservation;
        if (!actual_drained) {
            self.last_observed_frame = frame;
            return false;
        }
        self.last_observed_frame = frame;
        fact.settled_frame = frame;
        self.cursor += 1;
        if (self.cursor != self.program.count) return error.InvalidRunnerState;
        self.phase = .complete;
        return true;
    }
};
