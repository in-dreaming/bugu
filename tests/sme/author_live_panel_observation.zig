//! Strict test observation policy: a final non-execution cannot become execution
//! by waiting longer. This never changes runtime receipts or product behavior.
const std = @import("std");

pub fn requireExecuted(terminal: anytype) !void {
    switch (terminal) {
        .executed => {},
        .unchanged => return error.LivePanelTerminalUnchanged,
        .rejected => return error.LivePanelTerminalRejected,
        .cancelled_before_entry => return error.LivePanelTerminalCancelled,
        .control_applied => return error.LivePanelTerminalControlApplied,
    }
}

test "panel observation never treats a final non-execution as pending or successful" {
    const Terminal = union(enum) { executed: u64, unchanged, rejected: u32, cancelled_before_entry: u64, control_applied: u64 };
    try requireExecuted(Terminal{ .executed = 7 });
    try std.testing.expectError(error.LivePanelTerminalUnchanged, requireExecuted(@as(Terminal, .unchanged)));
    try std.testing.expectError(error.LivePanelTerminalRejected, requireExecuted(Terminal{ .rejected = 3 }));
    try std.testing.expectError(error.LivePanelTerminalCancelled, requireExecuted(Terminal{ .cancelled_before_entry = 7 }));
    try std.testing.expectError(error.LivePanelTerminalControlApplied, requireExecuted(Terminal{ .control_applied = 7 }));
}
