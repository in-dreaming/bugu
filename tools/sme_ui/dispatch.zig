const input = @import("input.zig");
const text = @import("text.zig");
pub const Effects = struct { stop_text: bool = false, cancel_native_composition: bool = false, release_native_capture: bool = false };
pub const Outcome = enum { ignored, handled, document_changed, shortcut_suppressed };
pub const ClosureProof = enum { initial, verified_native_close };
/// One live window, one keyboard focus and one confirmed capture owner.
/// Epochs describe observed ingress sessions, not unavailable native provenance.
pub const Dispatcher = struct {
    window_id: input.WindowId,
    alive: bool = true,
    window_focused: bool = false,
    focused: ?input.WidgetId = null,
    captured: ?input.WidgetId = null,
    epoch: u64 = 0,
    session_started_ns: u64 = 0,
    last_sequence: u64 = 0,
    text_active: bool = false,
    closure_unverified: bool = false,
    faulted: bool = false,
    composition: text.Composition = .{},
    pending_effects: Effects = .{},
    suppressed_keys: [16]?u64 = @splat(null),
    pub fn init(window_id: input.WindowId) !Dispatcher {
        if (window_id == 0) return error.InvalidWindow;
        return .{ .window_id = window_id };
    }
    pub fn focus(self: *Dispatcher, widget: ?input.WidgetId) Effects {
        if (self.focused == widget) return .{};
        const effects = self.stopSession();
        self.focused = widget;
        self.captured = null;
        return effects;
    }
    pub fn beginSession(self: *Dispatcher, widget: input.WidgetId, now_ns: u64, proof: ClosureProof) !void {
        if (!self.alive or !self.window_focused or self.faulted or self.focused != widget) return error.InvalidFocus;
        if (self.text_active) return error.SessionAlreadyActive;
        if (self.closure_unverified and proof != .verified_native_close) return error.NativeClosureUnverified;
        if (self.epoch == @import("std").math.maxInt(u64)) return error.EpochExhausted;
        self.epoch += 1;
        self.session_started_ns = now_ns;
        self.text_active = true;
        self.closure_unverified = false;
        self.composition.cancel();
    }
    pub fn stopSession(self: *Dispatcher) Effects {
        const effects = Effects{ .stop_text = self.text_active, .cancel_native_composition = self.text_active or self.composition.active, .release_native_capture = self.captured != null };
        self.pending_effects.stop_text = self.pending_effects.stop_text or effects.stop_text;
        self.pending_effects.cancel_native_composition = self.pending_effects.cancel_native_composition or effects.cancel_native_composition;
        self.pending_effects.release_native_capture = self.pending_effects.release_native_capture or effects.release_native_capture;
        if (self.text_active) self.closure_unverified = true;
        self.suppressed_keys = @splat(null);
        self.text_active = false;
        self.composition.cancel();
        self.captured = null;
        return effects;
    }
    pub fn takeEffects(self: *Dispatcher) Effects {
        const e = self.pending_effects;
        self.pending_effects = .{};
        return e;
    }
    pub fn cancelComposition(self: *Dispatcher) Effects {
        // Native cancel can emit a late commit; close the text session, not just its visual preedit.
        return self.stopSession();
    }
    pub fn confirmCapture(self: *Dispatcher, widget: input.WidgetId, native_success: bool) !void {
        if (!native_success) return error.NativeCaptureFailed;
        if (!self.alive or !self.window_focused or self.faulted or self.focused != widget) return error.InvalidFocus;
        self.captured = widget;
    }
    pub fn inputFault(self: *Dispatcher) Effects {
        const effects = self.stopSession();
        self.focused = null;
        self.faulted = true;
        return effects;
    }
    pub fn resetFault(self: *Dispatcher) void {
        self.faulted = false;
    }
    pub fn close(self: *Dispatcher) Effects {
        const effects = self.stopSession();
        self.alive = false;
        self.focused = null;
        self.window_focused = false;
        return effects;
    }
    pub fn shortcutsAllowed(self: *const Dispatcher) bool {
        return !self.composition.active and !self.faulted;
    }
    /// Only commit events insert. Sequence advances after successful application;
    /// retrying a failed capacity edit is explicit and cannot duplicate an applied commit.
    pub fn dispatch(self: *Dispatcher, e: *const input.Event, editor: anytype) !Outcome {
        try e.validate();
        if (!self.alive or e.window_id != self.window_id or self.faulted) return .ignored;
        if (e.sequence <= self.last_sequence) return .ignored;
        switch (e.payload) {
            .focus => |focused| {
                self.window_focused = focused;
                if (!focused) {
                    _ = self.stopSession();
                    self.focused = null;
                }
            },
            .close => {
                _ = self.close();
            },
            .commit => |*payload| {
                if (!self.acceptText(e)) return .ignored;
                try editor.insert(payload.slice());
                self.composition.cancel();
                self.last_sequence = e.sequence;
                return .document_changed;
            },
            .composition => |*payload| {
                if (!self.acceptText(e)) return .ignored;
                try self.composition.update(payload.slice(), payload.start_codepoint, payload.length_codepoint);
            },
            .key => |key| {
                const identity = (@as(u64, key.scan) << 32) | key.code;
                var held: ?usize = null;
                var free: ?usize = null;
                for (self.suppressed_keys, 0..) |slot, i| {
                    if (slot == identity) held = i;
                    if (slot == null and free == null) free = i;
                }
                if (!key.down) {
                    if (held) |i| self.suppressed_keys[i] = null;
                }
                if (self.composition.active or held != null) {
                    if (key.down and held == null) {
                        const index = free orelse {
                            _ = self.inputFault();
                            return error.KeyLatchCapacity;
                        };
                        self.suppressed_keys[index] = identity;
                    }
                    self.last_sequence = e.sequence;
                    return .shortcut_suppressed;
                }
            },
            else => {},
        }
        self.last_sequence = e.sequence;
        return .handled;
    }
    fn acceptText(self: *const Dispatcher, e: *const input.Event) bool {
        return self.text_active and self.window_focused and self.focused != null and e.session_epoch == self.epoch and e.timestamp_ns >= self.session_started_ns;
    }
};
