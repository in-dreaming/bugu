//! Logical-coordinate application layout. Rendering and hit testing use the same
//! rectangles; the GPU host alone converts logical coordinates to framebuffer.
const ui = @import("sme-ui");
const std = @import("std");
pub const Rect = ui.geometry.Rect;
pub const Widget = enum(u64) { source = 1, validate, save, undo, redo, close, cancel_close, discard_close, inspect_previous, inspect_next, inspect_page, preview_render, preview_retry_cleanup, preview_clear, profile_layer, profile_parameter, profile_bind, profile_sampling, profile_sfx, profile_reset, recovery_restore, recovery_keep, recovery_discard, field_gain, field_required, field_drop_rank, field_value, field_apply, field_cancel, field_previous, field_next, resident_open, resident_step, resident_capture, resident_cancel, resident_load, resident_restore, resident_save, resident_close, resident_set_state, resident_stop, resident_profile, resident_streamed_fills, field_clear, state_new, state_delete, resident_source_mode, resident_publish, resident_rollback, resident_session_mode };
/// Stable resident order is shared by painting and hit registration. New IDs
/// are appended to Widget so existing field/state identities never shift.
pub const resident_widgets = [_]Widget{ .resident_open, .resident_step, .resident_capture, .resident_cancel, .resident_load, .resident_restore, .resident_save, .resident_close, .resident_set_state, .resident_stop, .resident_profile, .resident_streamed_fills, .resident_source_mode, .resident_publish, .resident_rollback, .resident_session_mode };
pub const resident_rows_y: f32 = 278;
pub const resident_state_y: f32 = resident_rows_y + 8 * 26;
pub const Registry = ui.widgets.Registry(46);
pub const Layout = struct {
    window: Rect,
    source: Rect,
    status: Rect,
    toolbar: [5]Rect,
    inspector: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    inspector_buttons: [3]Rect = undefined,
    preview_enabled: bool = false,
    preview_buttons: [3]Rect = undefined,
    profile_buttons: [6]Rect = undefined,
    modal: Rect,
    cancel: Rect,
    discard: Rect,
    pub fn init(width: f32, height: f32) !Layout {
        if (!std.math.isFinite(width) or !std.math.isFinite(height) or width < 320 or height < 240) return error.WindowTooSmall;
        const gap: f32 = 8;
        const button_width = @min(100, (width - 6 * gap) / 5);
        var buttons: [5]Rect = undefined;
        for (&buttons, 0..) |*rect, i| rect.* = .{ .x = gap + @as(f32, @floatFromInt(i)) * (button_width + gap), .y = gap, .w = button_width, .h = 32 };
        const modal: Rect = .{ .x = (width - 300) / 2, .y = (height - 140) / 2, .w = 300, .h = 140 };
        return .{
            .window = .{ .x = 0, .y = 0, .w = width, .h = height },
            .source = .{ .x = gap, .y = 48, .w = width - 2 * gap, .h = height - 100 },
            .status = .{ .x = gap, .y = height - 44, .w = width - 2 * gap, .h = 36 },
            .toolbar = buttons,
            .modal = modal,
            .cancel = .{ .x = modal.x + 16, .y = modal.y + 88, .w = 124, .h = 36 },
            .discard = .{ .x = modal.x + 160, .y = modal.y + 88, .w = 124, .h = 36 },
        };
    }
    pub fn withInspector(self: Layout, enabled: bool) Layout {
        var result = self;
        result.inspector = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        result.source.w = self.window.w - 16;
        if (!enabled or self.window.w < 720) return result;
        const width = @min(360, self.window.w * 0.38);
        result.source.w = self.window.w - 24 - width;
        result.inspector = .{ .x = self.window.w - width - 8, .y = 48, .w = width, .h = self.window.h - 100 };
        const button_width = (width - 16) / 3;
        for (&result.inspector_buttons, 0..) |*rect, i| rect.* = .{ .x = result.inspector.x + @as(f32, @floatFromInt(i)) * (button_width + 8), .y = 48, .w = button_width, .h = 30 };
        return result.withPreview(result.preview_enabled);
    }
    pub fn withPreview(self: Layout, enabled: bool) Layout {
        var result = self;
        result.preview_enabled = enabled;
        if (self.inspector.w != 0) {
            const width = (self.inspector.w - 16) / 3;
            for (&result.preview_buttons, 0..) |*rect, i| rect.* = .{ .x = self.inspector.x + @as(f32, @floatFromInt(i)) * (width + 8), .y = self.inspector.y + 38, .w = width, .h = 30 };
            for (&result.profile_buttons, 0..) |*rect, i| rect.* = .{ .x = self.inspector.x + @as(f32, @floatFromInt(i % 3)) * (width + 8), .y = self.inspector.y + 76 + @as(f32, @floatFromInt(i / 3)) * 34, .w = width, .h = 30 };
        }
        return result;
    }
    /// Same fixed geometry drives field drawing and hit registration. The panel
    /// must fit the complete editor; clipped controls never remain interactive.
    pub fn fieldPaging(self: Layout) [2]Rect {
        const y = self.inspector.y + @as(f32, if (self.preview_enabled) 198 else 38) + 26;
        const width = (self.inspector.w - 16) / 2;
        return .{ .{ .x = self.inspector.x + 4, .y = y, .w = width, .h = 28 }, .{ .x = self.inspector.x + 12 + width, .y = y, .w = width, .h = 28 } };
    }
    pub fn fieldRows(self: Layout) [3]Rect {
        var rows: [3]Rect = undefined;
        const y = self.fieldPaging()[0].y + 34;
        for (&rows, 0..) |*rect, i| rect.* = .{ .x = self.inspector.x + 4, .y = y + @as(f32, @floatFromInt(i)) * 28, .w = self.inspector.w - 8, .h = 26 };
        return rows;
    }
    pub fn fieldValue(self: Layout) Rect {
        const rows = self.fieldRows();
        return .{ .x = rows[0].x, .y = rows[2].y + 32, .w = rows[0].w, .h = 30 };
    }
    pub fn fieldButtons(self: Layout) [3]Rect {
        const value = self.fieldValue();
        const width = (value.w - 16) / 3;
        var result: [3]Rect = undefined;
        for (&result, 0..) |*rect, index| rect.* = .{ .x = value.x + @as(f32, @floatFromInt(index)) * (width + 8), .y = value.y + 36, .w = width, .h = 28 };
        return result;
    }
    pub fn fieldsFit(self: Layout) bool {
        return self.inspector.w > 0 and self.fieldButtons()[0].y + 88 <= self.inspector.y + self.inspector.h;
    }
    pub fn addFields(self: Layout, out: *Registry, active: bool, enabled: [3]bool, paged: bool, clear_optional: bool, text_editable: bool) !void {
        if (!self.fieldsFit()) return;
        if (paged) for ([_]Widget{ .field_previous, .field_next }, self.fieldPaging()) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
        for ([_]Widget{ .field_gain, .field_required, .field_drop_rank }, self.fieldRows(), enabled) |id, rect, editable| if (editable) {
            try out.add(.{ .id = @intFromEnum(id), .rect = rect });
        };
        if (active) {
            if (text_editable) try out.add(.{ .id = @intFromEnum(Widget.field_value), .rect = self.fieldValue() });
            const buttons = self.fieldButtons();
            for ([_]Widget{ .field_apply, .field_cancel }, buttons[0..2]) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
            if (clear_optional) try out.add(.{ .id = @intFromEnum(Widget.field_clear), .rect = buttons[2] });
        }
    }
    pub fn stateButtons(self: Layout) [2]Rect {
        const value = self.fieldValue();
        const width = (value.w - 8) / 2;
        const y = self.fieldButtons()[0].y + 88;
        return .{ .{ .x = value.x, .y = y, .w = width, .h = 28 }, .{ .x = value.x + width + 8, .y = y, .w = width, .h = 28 } };
    }
    pub fn statesFit(self: Layout) bool {
        return self.fieldsFit() and self.stateButtons()[0].y + 28 <= self.inspector.y + self.inspector.h;
    }
    pub fn addStates(self: Layout, out: *Registry) !void {
        if (!self.statesFit()) return;
        for ([_]Widget{ .state_new, .state_delete }, self.stateButtons()) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
    }
    pub fn residentButtons(self: Layout) [resident_widgets.len]Rect {
        var result: [resident_widgets.len]Rect = undefined;
        const width = (self.inspector.w - 16) / 3;
        for (result[0..12], 0..) |*rect, i| rect.* = .{ .x = self.inspector.x + @as(f32, @floatFromInt(i % 3)) * (width + 8), .y = self.inspector.y + 38 + @as(f32, @floatFromInt(i / 3)) * 34, .w = width, .h = 30 };
        result[12] = .{ .x = self.inspector.x, .y = self.inspector.y + 174, .w = self.inspector.w, .h = 30 };
        const publish_width = (self.inspector.w - 8) / 2;
        for (result[13..15], 0..) |*rect, i| rect.* = .{ .x = self.inspector.x + @as(f32, @floatFromInt(i)) * (publish_width + 8), .y = self.inspector.y + 208, .w = publish_width, .h = 30 };
        result[15] = .{ .x = self.inspector.x, .y = self.inspector.y + 242, .w = self.inspector.w, .h = 30 };
        return result;
    }
    pub fn residentFits(self: Layout) bool {
        return self.inspector.w >= 260 and self.inspector.h >= resident_state_y + 26;
    }
    pub fn addResident(self: Layout, out: *Registry) !void {
        try self.addResidentEnabled(out, @splat(true));
    }
    pub fn addResidentEnabled(self: Layout, out: *Registry, enabled: [resident_widgets.len]bool) !void {
        if (!self.residentFits()) return;
        for (resident_widgets, self.residentButtons(), enabled) |id, rect, active| {
            if (active) try out.add(.{ .id = @intFromEnum(id), .rect = rect });
        }
    }
    pub fn recoveryButtons(self: Layout) [3]Rect {
        var result: [3]Rect = undefined;
        for (&result, 0..) |*rect, i| rect.* = .{ .x = self.modal.x + 8 + @as(f32, @floatFromInt(i)) * 96, .y = self.modal.y + 88, .w = 92, .h = 36 };
        return result;
    }
    pub fn recoveryRegistry(self: Layout, out: *Registry) !void {
        out.clear();
        for ([_]Widget{ .recovery_restore, .recovery_keep, .recovery_discard }, self.recoveryButtons()) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
    }
    pub fn registry(self: Layout, modal: bool, out: *Registry) !void {
        out.clear();
        if (modal) {
            try out.add(.{ .id = @intFromEnum(Widget.cancel_close), .rect = self.cancel });
            try out.add(.{ .id = @intFromEnum(Widget.discard_close), .rect = self.discard });
            return;
        }
        for ([_]Widget{ .validate, .save, .undo, .redo, .close }, self.toolbar) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
        try out.add(.{ .id = @intFromEnum(Widget.source), .rect = self.source });
        if (self.inspector.w != 0) {
            for ([_]Widget{ .inspect_previous, .inspect_next, .inspect_page }, self.inspector_buttons) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
            if (self.preview_enabled) {
                for ([_]Widget{ .preview_render, .preview_retry_cleanup, .preview_clear }, self.preview_buttons) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
                for ([_]Widget{ .profile_layer, .profile_parameter, .profile_bind, .profile_sampling, .profile_sfx, .profile_reset }, self.profile_buttons) |id, rect| try out.add(.{ .id = @intFromEnum(id), .rect = rect });
            }
        }
    }
};
