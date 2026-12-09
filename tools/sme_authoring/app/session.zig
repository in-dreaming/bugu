//! The application accepts only identities captured by the optional native V3
//! session API. A callback/lookup association is not native-key provenance.
const std = @import("std");
pub const Association = enum(u32) { none = 0, callback_context = 1, lookup_context = 2 };
pub const Close = enum { complete, pending, unknown, unsupported, failed };
pub const Session = struct {
    window: u32,
    token: u64 = 0,
    accepting: bool = false,
    ever_begun: bool = false,
    close_result: Close = .complete,
    pub fn init(window: u32) !Session {
        if (window == 0) return error.InvalidWindow;
        return .{ .window = window };
    }
    pub fn mayBegin(self: *const Session) bool {
        return !self.accepting and (!self.ever_begun or self.close_result == .complete);
    }
    /// A failed Begin can still allocate a quarantined native token. Preserve it.
    pub fn began(self: *Session, success: bool, token: u64) !void {
        if (!self.mayBegin()) return error.NativeClosureUnverified;
        self.token = token;
        if (token != 0) self.ever_begun = true;
        self.accepting = success and token != 0;
        self.close_result = if (self.accepting) .pending else .failed;
        if (!success) return error.NativeBeginFailed;
        if (token == 0) return error.InvalidNativeIdentity;
    }
    pub fn retire(self: *Session) void {
        self.accepting = false;
        if (self.ever_begun) self.close_result = .pending;
    }
    pub fn closed(self: *Session, success: bool, window: u32, token: u64, result: Close) !void {
        self.accepting = false;
        if (!success or window != self.window or token == 0 or token != self.token) {
            self.close_result = .failed;
            return error.InvalidNativeClose;
        }
        self.close_result = result;
    }
    pub fn accepts(self: *const Session, window: u32, token: u64, association: u32, flags: u32) bool {
        return self.accepting and flags == 0 and token != 0 and window == self.window and token == self.token and
            (association == @intFromEnum(Association.callback_context) or association == @intFromEnum(Association.lookup_context));
    }
};
