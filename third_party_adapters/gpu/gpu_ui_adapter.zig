//! Sole main-thread platform consumer. ABI-v2 absence is an explicit build/runtime
//! capability failure, never a second SDL poller or fabricated IME capability.
const std = @import("std");
const gpu = @import("gpu_adapter");
const c = gpu.c;
const ui = @import("sme-ui");
pub const native_v2_available = @hasDecl(c, "GpuPlatformEventV2") and @hasDecl(c, "gpuPollEventV2");
pub const NativeEvent = if (native_v2_available) c.GpuPlatformEventV2 else struct {};
pub const Error = error{ PlatformV2Unavailable, PlatformFailure, RejectedNativeText, InvalidNativeEvent, SequenceExhausted, NativeClosureUnverified, ClipboardTooLarge, ClipboardChanged, InvalidWindow };
pub fn requireV2() Error!void {
    if (!native_v2_available) return error.PlatformV2Unavailable;
}
pub const Adapter = struct {
    window: c.GpuWindow,
    window_id: u32,
    next_sequence: u64 = 1,
    pub fn init(window: c.GpuWindow) Error!Adapter {
        if (comptime native_v2_available) {
            if (window == null) return error.InvalidWindow;
            const id = c.gpuWindowGetId(window);
            if (id == 0) return error.InvalidWindow;
            return .{ .window = window, .window_id = id };
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    pub fn translate(self: *Adapter, native: *const NativeEvent, session_epoch: u64) !?ui.input.Event {
        if (comptime native_v2_available) {
            if (native.version != 2 or native.structSize < @sizeOf(NativeEvent)) return error.InvalidNativeEvent;
            // Global quit applies to this sole UI window; other window events remain for
            // the app's central router, so use translate for each registered destination.
            if (native.windowId == 0 and native.type != c.GPU_PLATFORM_EVENT_QUIT) return error.InvalidNativeEvent;
            if (native.windowId != self.window_id and native.windowId != 0) return null;
            if (native.flags != 0) return error.RejectedNativeText;
            if (self.next_sequence == std.math.maxInt(u64)) return error.SequenceExhausted;
            const p = native.unnamed_0;
            const payload: @FieldType(ui.input.Event, "payload") = switch (native.type) {
                c.GPU_PLATFORM_EVENT_QUIT, c.GPU_PLATFORM_EVENT_WINDOW_CLOSE => .{ .close = {} },
                c.GPU_PLATFORM_EVENT_FOCUS_GAINED => .{ .focus = true },
                c.GPU_PLATFORM_EVENT_FOCUS_LOST => .{ .focus = false },
                c.GPU_PLATFORM_EVENT_RESIZE => .{ .resize = .{ .x = @floatFromInt(p.resize.width), .y = @floatFromInt(p.resize.height) } },
                c.GPU_PLATFORM_EVENT_PIXEL_SIZE => .{ .pixel_resize = .{ .x = @floatFromInt(p.resize.width), .y = @floatFromInt(p.resize.height) } },
                c.GPU_PLATFORM_EVENT_DISPLAY_SCALE => .{ .display_scale = p.displayScale.scale },
                c.GPU_PLATFORM_EVENT_MOUSE_MOVE => .{ .pointer_move = .{ .point = .{ .x = p.mouse.x, .y = p.mouse.y }, .delta = .{ .x = p.mouse.dx, .y = p.mouse.dy }, .buttons = p.mouse.buttons } },
                c.GPU_PLATFORM_EVENT_MOUSE_BUTTON_DOWN => blk: {
                    if (p.mouse.button > 255 or p.mouse.clicks > 255) return error.InvalidNativeEvent;
                    break :blk .{ .pointer_down = .{ .point = .{ .x = p.mouse.x, .y = p.mouse.y }, .button = @intCast(p.mouse.button), .clicks = @intCast(p.mouse.clicks) } };
                },
                c.GPU_PLATFORM_EVENT_MOUSE_BUTTON_UP => blk: {
                    if (p.mouse.button > 255) return error.InvalidNativeEvent;
                    break :blk .{ .pointer_up = .{ .point = .{ .x = p.mouse.x, .y = p.mouse.y }, .button = @intCast(p.mouse.button) } };
                },
                c.GPU_PLATFORM_EVENT_MOUSE_WHEEL => .{ .wheel = .{ .delta = .{ .x = p.wheel.x, .y = p.wheel.y }, .mouse = .{ .x = p.wheel.mouseX, .y = p.wheel.mouseY } } },
                c.GPU_PLATFORM_EVENT_KEY_DOWN, c.GPU_PLATFORM_EVENT_KEY_UP => .{ .key = .{ .code = p.key.keycode, .scan = p.key.scancode, .raw_modifiers = p.key.modifiers, .modifiers = .{ .shift = p.key.modifiers & c.GPU_KEYMOD_SHIFT != 0, .ctrl = p.key.modifiers & c.GPU_KEYMOD_CTRL != 0, .alt = p.key.modifiers & c.GPU_KEYMOD_ALT != 0, .gui = p.key.modifiers & c.GPU_KEYMOD_GUI != 0 }, .down = native.type == c.GPU_PLATFORM_EVENT_KEY_DOWN, .repeat = p.key.repeat != 0 } },
                c.GPU_PLATFORM_EVENT_TEXT_COMMIT, c.GPU_PLATFORM_EVENT_TEXT_COMPOSITION => blk: {
                    if (p.text.byteLength > ui.input.max_text_bytes or p.text.originalByteLength != p.text.byteLength) return error.InvalidNativeEvent;
                    const raw: []const u8 = @ptrCast(p.text.utf8[0..p.text.byteLength]);
                    var t = try ui.input.Text.init(raw);
                    t.start_codepoint = p.text.startCodepoint;
                    t.length_codepoint = p.text.lengthCodepoints;
                    break :blk if (native.type == c.GPU_PLATFORM_EVENT_TEXT_COMMIT) .{ .commit = t } else .{ .composition = t };
                },
                else => return error.InvalidNativeEvent,
            };
            const e = ui.input.Event{ .window_id = self.window_id, .timestamp_ns = native.timestampNs, .sequence = self.next_sequence, .session_epoch = session_epoch, .payload = payload };
            try e.validate();
            self.next_sequence += 1;
            return e;
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    /// Single-window convenience. Multi-window hosts must own the one native poller
    /// and route NativeEvent through translate; never call one poller per window.
    pub fn poll(self: *Adapter, session_epoch: u64) !?ui.input.Event {
        if (comptime native_v2_available) {
            var native = std.mem.zeroes(NativeEvent);
            native.structSize = @sizeOf(NativeEvent);
            native.version = 2;
            var has = false;
            try check(c.gpuPollEventV2(&native, @sizeOf(NativeEvent), &has));
            if (!has) return null;
            return self.translate(&native, session_epoch);
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    pub const PumpResult = struct { enqueued: usize = 0, batch_boundary: bool = false, budget_exhausted: bool = false };
    /// Single-window bounded ingress. Overflow/rejected input invalidates the
    /// dispatcher; pending native teardown effects remain explicit for the host.
    pub fn pump(self: *Adapter, queue: anytype, d: *ui.dispatch.Dispatcher, budget: usize) !PumpResult {
        if (budget == 0 or budget > ui.profile.poll_budget) return error.InvalidPollBudget;
        if (d.window_id != self.window_id) return error.InvalidWindow;
        var result: PumpResult = .{};
        while (result.enqueued < budget) {
            const e = self.poll(d.epoch) catch |err| {
                _ = d.inputFault();
                return err;
            };
            if (e == null) {
                result.batch_boundary = true;
                return result;
            }
            queue.push(e.?) catch |err| {
                _ = d.inputFault();
                return err;
            };
            result.enqueued += 1;
        }
        result.budget_exhausted = true;
        return result;
    }
    pub fn startText(self: *Adapter, dispatcher: *ui.dispatch.Dispatcher, widget: u64, now_ns: u64) !void {
        if (comptime native_v2_available) {
            if (dispatcher.window_id != self.window_id) return error.InvalidWindow;
            if (dispatcher.closure_unverified) return error.NativeClosureUnverified;
            try dispatcher.beginSession(widget, now_ns, .initial);
            check(c.gpuWindowStartTextInput(self.window)) catch |err| {
                _ = dispatcher.stopSession();
                return err;
            };
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    /// No public ABI-v2 operation proves native closure. Bounded draining only
    /// quarantines observed events and MUST NOT authorize reopening a session.
    pub fn proveNativeClosure(_: *Adapter) Error!void {
        return error.NativeClosureUnverified;
    }
    pub fn applyEffects(self: *Adapter, d: *ui.dispatch.Dispatcher) !void {
        if (comptime native_v2_available) {
            if (d.window_id != self.window_id) return error.InvalidWindow;
            if (d.pending_effects.cancel_native_composition) {
                try check(c.gpuWindowCancelComposition(self.window));
                d.pending_effects.cancel_native_composition = false;
            }
            if (d.pending_effects.stop_text) {
                try check(c.gpuWindowStopTextInput(self.window));
                d.pending_effects.stop_text = false;
            }
            if (d.pending_effects.release_native_capture) {
                try check(c.gpuWindowCaptureMouse(self.window, false));
                d.pending_effects.release_native_capture = false;
            }
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    pub fn capture(self: *Adapter, d: *ui.dispatch.Dispatcher, widget: u64) !void {
        if (comptime native_v2_available) {
            if (d.window_id != self.window_id) return error.InvalidWindow;
            if (!d.window_focused or d.focused != widget or d.faulted) return error.InvalidFocus;
            try check(c.gpuWindowCaptureMouse(self.window, true));
            try d.confirmCapture(widget, true);
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    pub fn setCaret(self: *Adapter, rect: ui.geometry.Rect, cursor: f32) !void {
        if (comptime native_v2_available) {
            if (!rect.valid() or !std.math.isFinite(cursor)) return error.InvalidCoordinates;
            for ([_]f32{ rect.x, rect.y, rect.w, rect.h, cursor }) |v| if (v < -2147483520 or v > 2147483520) return error.InvalidCoordinates;
            const area = c.GpuTextInputArea{ .x = @intFromFloat(@floor(rect.x)), .y = @intFromFloat(@floor(rect.y)), .width = @intFromFloat(@ceil(rect.w)), .height = @intFromFloat(@ceil(rect.h)), .cursorX = @intFromFloat(cursor) };
            try check(c.gpuWindowSetTextInputArea(self.window, &area));
        } else {
            return error.PlatformV2Unavailable;
        }
    }
    pub fn metrics(self: *Adapter) !ui.geometry.Metrics {
        if (comptime native_v2_available) {
            var m: c.GpuWindowMetrics = undefined;
            try check(c.gpuWindowGetMetrics(self.window, &m));
            return ui.geometry.Metrics.init(.{ .x = @floatFromInt(m.width), .y = @floatFromInt(m.height) }, .{ .x = @floatFromInt(m.pixelWidth), .y = @floatFromInt(m.pixelHeight) }, m.displayScale);
        } else {
            return error.PlatformV2Unavailable;
        }
    }
};
fn check(result: c.GpuResult) Error!void {
    if (result != c.GPU_SUCCESS) return error.PlatformFailure;
}
pub fn clipboardRead(out: []u8) ![]const u8 {
    if (comptime native_v2_available) {
        var tries: usize = 0;
        while (tries < 3) : (tries += 1) {
            var required: usize = 0;
            const result = c.gpuPlatformGetClipboardText(@ptrCast(out.ptr), out.len, &required);
            if (result == c.GPU_SUCCESS) {
                if (required == 0 or required > out.len or out[required - 1] != 0) return error.InvalidNativeEvent;
                const value = out[0 .. required - 1];
                try ui.unicode.validate(value);
                return value;
            }
            if (result != c.GPU_ERROR_BUFFER_TOO_SMALL) return error.PlatformFailure;
            if (required > out.len) return error.ClipboardTooLarge;
        }
        return error.ClipboardChanged;
    } else {
        return error.PlatformV2Unavailable;
    }
}
pub fn clipboardWrite(value: []const u8) !void {
    if (comptime native_v2_available) {
        try ui.unicode.validate(value);
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.EmbeddedNul;
        try check(c.gpuPlatformSetClipboardText(@ptrCast(value.ptr), value.len));
    } else {
        return error.PlatformV2Unavailable;
    }
}
