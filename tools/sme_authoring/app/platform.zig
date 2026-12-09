//! Sole V3 native poller. Legacy untagged text is never relabelled into focus.
const std = @import("std");
const gpu = @import("gpu_adapter");
const c = gpu.c;
const ui = @import("sme-ui");
const v2 = @import("sme-ui-platform");
const app = @import("sme-author-app");
pub const available = @hasDecl(c, "GpuPlatformEventV3") and @hasDecl(c, "gpuWindowBeginTextInputSessionV1");
pub const Native = if (available) c.GpuPlatformEventV3 else struct {};
pub const Platform = struct {
    adapter: v2.Adapter,
    session: app.session.Session,
    attempted: bool = false,
    status: []const u8 = "Text session inactive",
    pub fn init(window: c.GpuWindow) !Platform {
        if (comptime !available) return error.PlatformV3Unavailable;
        const adapter = try v2.Adapter.init(window);
        return .{ .adapter = adapter, .session = try app.session.Session.init(adapter.window_id) };
    }
    pub fn sync(self: *Platform, controller: *app.Controller, now_ns: u64) !void {
        if (comptime available) {
            const dispatcher = &controller.dispatcher;
            if (self.session.accepting and !dispatcher.text_active) {
                self.session.retire();
                self.closeNative(true) catch { self.status = "Native close failed; text disabled"; };
                self.status = if (self.session.close_result == .complete) "Text session closed" else "Native closure unverified; text disabled";
                self.attempted = self.session.close_result != .complete;
                dispatcher.pending_effects.stop_text = false;
                dispatcher.pending_effects.cancel_native_composition = false;
            }
            if (dispatcher.pending_effects.release_native_capture) {
                try gpu.check(c.gpuWindowCaptureMouse(self.adapter.window, false));
                dispatcher.pending_effects.release_native_capture = false;
            }
            if (!dispatcher.text_active and dispatcher.window_focused and !dispatcher.faulted and !controller.modalActive() and
                controller.textWidget() != null and !self.attempted and self.session.mayBegin())
            {
                self.attempted = true;
                var token: c.GpuTextInputSessionId = 0;
                const success = c.gpuWindowBeginTextInputSessionV1(self.adapter.window, &token) == c.GPU_SUCCESS;
                self.session.began(success, token) catch {
                    if (token != 0) self.closeNative(false) catch {};
                    self.status = "Native text sessions unsupported or failed";
                    return;
                };
                dispatcher.beginSession(controller.textWidget().?, now_ns, if (dispatcher.closure_unverified) .verified_native_close else .initial) catch |err| {
                    self.session.retire();
                    self.closeNative(true) catch {};
                    self.status = "Text focus rejected";
                    return err;
                };
                self.status = "Native session active (origin not certified)";
            }
        } else return error.PlatformV3Unavailable;
    }
    fn closeNative(self: *Platform, end: bool) !void {
        if (comptime available) {
            var result = std.mem.zeroes(c.GpuTextInputSessionCloseResultV1);
            const code = if (end)
                c.gpuWindowEndTextInputSessionV1(self.adapter.window, self.session.token, &result, @sizeOf(@TypeOf(result)))
            else
                c.gpuWindowGetTextInputSessionCloseResultV1(self.adapter.window, self.session.token, &result, @sizeOf(@TypeOf(result)));
            const state: app.session.Close = switch (result.state) {
                c.GPU_TEXT_SESSION_CLOSE_COMPLETE => .complete,
                c.GPU_TEXT_SESSION_CLOSE_UNKNOWN => .unknown,
                c.GPU_TEXT_SESSION_CLOSE_UNSUPPORTED => .unsupported,
                c.GPU_TEXT_SESSION_CLOSE_NOT_REQUESTED => .pending,
                else => .failed,
            };
            const known_flags = c.GPU_TEXT_SESSION_CLOSE_NATIVE_ATTEMPTED | c.GPU_TEXT_SESSION_CLOSE_NATIVE_RETURNED | c.GPU_TEXT_SESSION_CLOSE_CONTEXT_DESTROYED;
            const valid = code == c.GPU_SUCCESS and result.structSize >= @sizeOf(@TypeOf(result)) and
                result.version == c.GPU_TEXT_SESSION_CLOSE_VERSION and result.reserved == 0 and result.flags & ~@as(u32, known_flags) == 0;
            try self.session.closed(valid, result.windowId, result.sessionId, state);
        } else return error.PlatformV3Unavailable;
    }
    pub fn translate(self: *Platform, native: *const Native, controller: *const app.Controller) !?ui.input.Event {
        if (comptime available) {
            if (native.structSize < @sizeOf(Native) or native.version != c.GPU_PLATFORM_EVENT_V3_VERSION) return error.InvalidNativeEvent;
            const event = &native.event;
            if (event.type == c.GPU_PLATFORM_EVENT_TEXT_COMMIT or event.type == c.GPU_PLATFORM_EVENT_TEXT_COMPOSITION) return null;
            if (event.type != c.GPU_PLATFORM_EVENT_TEXT_SESSION_COMMIT and event.type != c.GPU_PLATFORM_EVENT_TEXT_SESSION_COMPOSITION)
                return self.adapter.translate(event, 0);
            if (event.structSize < @sizeOf(c.GpuPlatformEventV2) or event.version != 2) return error.InvalidNativeEvent;
            if (!self.session.accepts(event.windowId, native.textSessionId, @intCast(native.textAssociation), event.flags)) return null;
            const raw = event.unnamed_0.text;
            if (raw.byteLength > ui.input.max_text_bytes or raw.originalByteLength != raw.byteLength) return error.RejectedNativeText;
            if (self.adapter.next_sequence == std.math.maxInt(u64)) return error.SequenceExhausted;
            var text = try ui.input.Text.init(@as([*]const u8, @ptrCast(&raw.utf8))[0..raw.byteLength]);
            text.start_codepoint = raw.startCodepoint;
            text.length_codepoint = raw.lengthCodepoints;
            const result: ui.input.Event = .{ .window_id = event.windowId, .timestamp_ns = event.timestampNs,
                .sequence = self.adapter.next_sequence, .session_epoch = controller.dispatcher.epoch,
                .payload = if (event.type == c.GPU_PLATFORM_EVENT_TEXT_SESSION_COMMIT) .{ .commit = text } else .{ .composition = text } };
            try result.validate();
            self.adapter.next_sequence += 1;
            return result;
        } else return error.PlatformV3Unavailable;
    }
    /// Returns whether an event was polled, even if it was rejected or for another
    /// window. The caller therefore never confuses filtering with queue exhaustion.
    pub fn poll(self: *Platform, controller: *app.Controller, out: *?ui.input.Event) !bool {
        if (comptime available) {
            var native = std.mem.zeroes(Native);
            native.structSize = @sizeOf(Native);
            native.version = c.GPU_PLATFORM_EVENT_V3_VERSION;
            var has = false;
            try gpu.check(c.gpuPollEventV3(&native, @sizeOf(Native), &has));
            out.* = if (has) try self.translate(&native, controller) else null;
            return has;
        } else return error.PlatformV3Unavailable;
    }
    pub fn clipboard(self: *Platform, controller: *app.Controller, event: *const ui.input.Event, scratch: []u8) !void {
        _ = self;
        if (event.payload != .key or controller.last_outcome == .shortcut_suppressed or controller.last_outcome == .ignored) return;
        const key = event.payload.key;
        if (!key.down or key.repeat or !(key.modifiers.ctrl or key.modifiers.gui)) return;
        if (controller.modalActive() or !controller.dispatcher.window_focused or controller.textWidget() == null or !controller.dispatcher.shortcutsAllowed()) return;
        if (key.scan == 25) { try controller.paste(try v2.clipboardRead(scratch)); return; }
        if (key.scan == 6 or key.scan == 27) {
            const selection = controller.textSelection();
            const copied = try controller.copyText(scratch);
            try v2.clipboardWrite(copied);
            if (key.scan == 27) try controller.finishCut(selection, copied);
        }
    }
};
