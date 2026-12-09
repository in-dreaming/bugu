//! Non-I/O client state machine for real provider bytes. Caller owns a local
//! transport and clock. This module never opens a connection or controls audio.
const std = @import("std");
const music = @import("music");
const wire = music.RuntimeDebugWireV2;
const observer = music.RuntimeObserverV1;
const LiveModel = @import("live_model.zig").LiveModel;
pub const State = enum { disconnected, awaiting_welcome, connected, runtime_closed, failed };
pub const Receiver = struct {
    allocator: std.mem.Allocator,
    view: ?*LiveModel,
    scratch: observer.Frame,
    scratch_details: ?*wire.details.Details,
    details_enabled: bool,
    state: State,
    nonce: wire.Nonce,
    request_sequence: u64,
    pending: ?wire.Kind,
    rejection: ?wire.Reject,
    transport_dropped_frames: u64,

    pub fn requiredBytes() !usize {
        return std.math.add(usize, @sizeOf(Receiver), @sizeOf(LiveModel));
    }
    pub fn requiredBytesWithDetails() !usize {
        return std.math.add(usize, @sizeOf(Receiver) + @sizeOf(wire.details.Details), try LiveModel.requiredBytesWithDetails());
    }
    pub fn create(allocator: std.mem.Allocator, budget: usize) !*Receiver {
        return createMode(allocator, budget, false);
    }
    pub fn createWithDetails(allocator: std.mem.Allocator, budget: usize) !*Receiver {
        return createMode(allocator, budget, true);
    }
    fn createMode(allocator: std.mem.Allocator, budget: usize, enabled: bool) !*Receiver {
        if (budget < (if (enabled) try requiredBytesWithDetails() else try requiredBytes())) return error.ObserverBudgetExceeded;
        const self = try allocator.create(Receiver);
        errdefer allocator.destroy(self);
        @memset(std.mem.asBytes(self), 0);
        self.allocator = allocator;
        self.details_enabled = enabled;
        self.scratch_details = if (enabled) try allocator.create(wire.details.Details) else null;
        self.view = null;
        self.state = .disconnected;
        self.pending = null;
        self.rejection = null;
        for (&self.scratch.records) |*row| row.* = null;
        return self;
    }
    pub fn destroy(self: *Receiver) void {
        if (self.view) |view| view.destroy();
        if (self.scratch_details) |value| self.allocator.destroy(value);
        self.allocator.destroy(self);
    }
    /// Explicit connection reset drops the previous visible session, preventing
    /// a new connection from displaying a previous runtime as its current data.
    pub fn reset(self: *Receiver) void {
        if (self.view) |view| view.destroy();
        self.view = null;
        self.state = .disconnected;
        self.pending = null;
        self.nonce = wire.zero_nonce;
        self.request_sequence = 0;
        self.rejection = null;
        self.transport_dropped_frames = 0;
    }
    pub fn request(self: *Receiver, output: []u8, kind: wire.Kind) ![]const u8 {
        if (self.pending != null) return error.ResponsePending;
        switch (kind) {
            .hello => if (self.state != .disconnected or self.view != null) return error.InvalidState,
            .poll, .bye => if (self.state != .connected) return error.InvalidState,
            else => return error.UnsupportedRequest,
        }
        if (self.request_sequence == std.math.maxInt(u64)) return error.SequenceExhausted;
        const sequence = self.request_sequence + 1;
        const message = try wire.encodeRequest(output, kind, sequence, if (kind == .hello) wire.zero_nonce else self.nonce, if (kind == .hello) (if (self.details_enabled) wire.Hello{ .required_sections = wire.all_supported_sections, .max_response_bytes = wire.details_max_response_bytes } else wire.Hello{}) else null);
        self.request_sequence = sequence;
        self.pending = kind;
        if (kind == .hello) self.state = .awaiting_welcome;
        return message;
    }
    pub fn disconnected(self: *Receiver) void {
        self.pending = null;
        self.state = .disconnected;
        if (self.view) |view| view.clearDetails();
        // Last values remain visibly disconnected until explicit reset. This is
        // not an immutable runtime close footer and cannot invent RuntimeClosed.
    }
    pub fn accept(self: *Receiver, message: []const u8) !void {
        errdefer {
            self.pending = null;
            self.state = .failed;
        }
        const pending = self.pending orelse return error.UnsolicitedResponse;
        const max_response = if (self.details_enabled) wire.details_max_response_bytes else wire.max_response_bytes;
        if (message.len < wire.prefix_bytes or message.len > max_response) return error.MessageTooLarge;
        const envelope = try wire.decodeEnvelope(message[0..wire.prefix_bytes], max_response);
        if (message.len != wire.prefix_bytes + envelope.payload_bytes) return error.InvalidLength;
        if (envelope.request_sequence != self.request_sequence) return error.InvalidOrder;
        const payload = message[wire.prefix_bytes..];
        if (pending != .hello and !std.mem.eql(u8, &envelope.nonce, &self.nonce)) return error.StaleSession;
        if (envelope.kind == .rejected) {
            var decoder: music.trace.codec.Decoder = .{ .bytes = payload };
            const rejection = try decoder.get(wire.Reject);
            try decoder.finish();
            self.rejection = rejection;
            self.pending = null;
            self.state = .failed;
            return;
        }
        if (pending == .hello) {
            if (envelope.kind != .welcome or std.mem.eql(u8, &envelope.nonce, &wire.zero_nonce)) return error.ProtocolVersionMismatch;
            const welcome = try wire.decodeWelcomeWithDetails(payload, self.details_enabled);
            const view = if (self.details_enabled) try LiveModel.createWithDetails(self.allocator, welcome.subscription, try LiveModel.requiredBytesWithDetails()) else try LiveModel.create(self.allocator, welcome.subscription, @sizeOf(LiveModel));
            self.view = view;
            self.nonce = envelope.nonce;
            self.transport_dropped_frames = welcome.transport_dropped_frames;
            self.state = .connected;
        } else {
            if (pending == .bye) {
                if (envelope.kind != .bye_ack or payload.len != 0) return error.UnsupportedResponse;
                self.state = .disconnected;
                if (self.view) |view| view.clearDetails();
            } else switch (envelope.kind) {
                .empty => if (payload.len != 0) return error.InvalidLength,
                .frame => {
                    if (self.details_enabled) return error.UnsupportedResponse;
                    const decoded = try wire.decodeFrame(payload, &self.scratch);
                    if (decoded.transport_dropped_frames < self.transport_dropped_frames) return error.InvalidOrder;
                    try self.view.?.accept(&self.scratch);
                    self.transport_dropped_frames = decoded.transport_dropped_frames;
                },
                .frame_details => {
                    if (!self.details_enabled) return error.UnsupportedCapability;
                    var publication: wire.details.Publication = undefined;
                    const decoded = try wire.decodeFrameDetails(payload, &self.scratch, &publication, self.scratch_details.?);
                    if (decoded.transport_dropped_frames < self.transport_dropped_frames) return error.InvalidOrder;
                    try self.view.?.acceptWithDetails(&self.scratch, publication, if (publication.sample_state == .sampled) self.scratch_details.? else null);
                    self.transport_dropped_frames = decoded.transport_dropped_frames;
                },
                .closed => {
                    const decoded = try wire.decodeFooter(payload);
                    if (decoded.transport_dropped_frames < self.transport_dropped_frames) return error.InvalidOrder;
                    try self.view.?.close(decoded.footer);
                    self.transport_dropped_frames = decoded.transport_dropped_frames;
                    self.state = .runtime_closed;
                },
                else => return error.UnsupportedResponse,
            }
        }
        self.pending = null;
    }
};
