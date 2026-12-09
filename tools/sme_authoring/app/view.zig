//! Real frame construction for the existing glyph/quad GPU renderer. No image or
//! browser replacement. Hit locations come from the same FreeType advances.
const std = @import("std");
const ui = @import("sme-ui");
const render = @import("sme-ui-renderer");
const app = @import("sme-author-app");
const Rect = ui.geometry.Rect;
const bg: render.Color = .{ 0.045, 0.057, 0.072, 1 };
const fg: render.Color = .{ 0.84, 0.89, 0.94, 1 };
const selected: render.Color = .{ 0.12, 0.24, 0.35, 1 };
pub const Coverage = enum { complete, partial, chrome_only };
const chrome_reserve = 1024;
pub fn recoverableFrameError(err: anyerror) bool {
    return err == error.MissingGlyph or err == error.AtlasFull or err == error.FrameCapacity;
}
const Glyph = struct { entry: ?ui.atlas.Entry, width: f32 };
pub const Hit = struct { byte: usize, point: ui.geometry.Point };
pub const Frame = struct {
    atlas: *ui.atlas.Atlas,
    quads: []render.Quad,
    hits: []Hit,
    count: usize = 0,
    hit_count: usize = 0,
    field_hits: [256]Hit = undefined,
    field_hit_count: usize = 0,
    /// Budget omission is different from deliberate viewport clipping. Only a
    /// complete visible field block may retain its interaction registry.
    field_budget_complete: bool = true,
    resident_budget_complete: bool = true,
    field_block_start: usize = 0,
    field_block_end: usize = 0,
    metrics: ui.geometry.Metrics,
    caret: Rect = .{ .x = 0, .y = 0, .w = 1, .h = 26 },
    caret_visible: bool = false,
    /// Count of unsupported codepoints encountered in this frame. Source bytes
    /// remain untouched; geometric boxes and the status warning expose coverage.
    missing_glyphs: usize = 0,
    atlas_limited: usize = 0,
    coverage: Coverage = .complete,
    /// No document hit can be accepted after this omitted source position.
    truncated_at: ?ui.geometry.Point = null,
    recovery_error: ?anyerror = null,
    fn partial(self: *Frame) void {
        if (self.coverage == .complete) self.coverage = .partial;
    }
    fn glyphPixels(self: *const Frame) u16 {
        const scale = self.metrics.pixels.y / self.metrics.logical.y;
        return @intFromFloat(@min(128, @max(1, @ceil(16 * scale))));
    }
    fn measure(self: *Frame, codepoint: u21) !Glyph {
        const pixels = self.glyphPixels();
        var scratch: [ui.font.max_raster_bytes]u8 = undefined;
        const metrics = self.atlas.font.rasterize(if (codepoint == '\t') ' ' else codepoint, pixels, &scratch) catch |err| switch (err) {
            error.MissingGlyph => {
                self.missing_glyphs += 1;
                self.partial();
                return .{ .entry = null, .width = @as(f32, @floatFromInt(pixels)) * self.metrics.logical.x / self.metrics.pixels.x };
            },
            else => return err,
        };
        return .{ .entry = null, .width = metrics.advance * self.metrics.logical.x / self.metrics.pixels.x * (if (codepoint == '\t') @as(f32, 4) else 1) };
    }
    pub fn viewport(self: *const Frame) render.Viewport {
        return .{ .width = @intFromFloat(self.metrics.pixels.x), .height = @intFromFloat(self.metrics.pixels.y) };
    }
    fn physical(self: *const Frame, rect: Rect) !ui.layout.Rect {
        const origin = try self.metrics.toPhysical(.{ .x = rect.x, .y = rect.y });
        const size = try self.metrics.toPhysical(.{ .x = rect.w, .y = rect.h });
        return .{ .x = origin.x, .y = origin.y, .width = size.x, .height = size.y };
    }
    fn push(self: *Frame, quad: render.Quad) !void {
        if (self.count == self.quads.len) return error.FrameCapacity;
        self.quads[self.count] = quad;
        self.count += 1;
    }
    fn solid(self: *Frame, rect: Rect, color: render.Color, clip: Rect) !void {
        try self.push(render.solidQuad(try self.physical(rect), self.viewport(), color, try self.physical(clip)));
    }
    fn glyph(self: *Frame, codepoint: u21) !Glyph {
        const pixels = self.glyphPixels();
        const ratio = self.metrics.logical.x / self.metrics.pixels.x;
        const entry = self.atlas.ensure(if (codepoint == '\t') ' ' else codepoint, pixels) catch |err| switch (err) {
            error.MissingGlyph => {
                self.missing_glyphs += 1;
                self.partial();
                return .{ .entry = null, .width = @as(f32, @floatFromInt(pixels)) * ratio };
            },
            error.AtlasFull => {
                self.atlas_limited += 1;
                self.partial();
                return self.measure(codepoint);
            },
            else => return err,
        };
        return .{ .entry = entry, .width = entry.metrics.advance * ratio * (if (codepoint == '\t') @as(f32, 4) else 1) };
    }
    fn paintGlyph(self: *Frame, glyph_value: Glyph, point: ui.geometry.Point, color: render.Color, background: render.Color, clip: Rect) !void {
        const entry = glyph_value.entry orelse {
            // A coverage marker, not a fabricated font glyph or edited source.
            // It uses bounded solid quads, so missing fallback fonts cannot recurse.
            const width = @max(3, glyph_value.width - 2);
            try self.solid(.{ .x = point.x + 1, .y = point.y + 4, .w = width, .h = 16 }, color, clip);
            try self.solid(.{ .x = point.x + 2, .y = point.y + 5, .w = width - 2, .h = 14 }, background, clip);
            return;
        };
        if (entry.metrics.width == 0 or entry.metrics.height == 0) return;
        const origin = try self.metrics.toPhysical(point);
        const placement: ui.layout.Placement = .{ .entry = entry, .byte_start = 0, .byte_end = 0, .x = origin.x + @as(f32, @floatFromInt(entry.metrics.bearing_x)), .y = origin.y + entry.metrics.ascender - @as(f32, @floatFromInt(entry.metrics.bearing_y)) };
        try self.push(render.glyphQuad(placement, self.viewport(), self.atlas.width, color, background, try self.physical(clip)));
    }
    fn label(self: *Frame, text: []const u8, rect: Rect, color: render.Color, background: render.Color) !void {
        return self.labelBounded(text, rect, color, background, self.quads.len);
    }
    fn labelBounded(self: *Frame, text: []const u8, rect: Rect, color: render.Color, background: render.Color, limit: usize) !void {
        var iterator = (try std.unicode.Utf8View.init(text)).iterator();
        var x = rect.x;
        while (iterator.nextCodepoint()) |codepoint| {
            if (x >= rect.x + rect.w) break;
            if (self.count + 2 > limit) {
                self.partial();
                break;
            }
            if (codepoint < 32) return error.InvalidLabel;
            const entry = try self.glyph(codepoint);
            const width = entry.width;
            if (x + width > rect.x + rect.w) break;
            try self.paintGlyph(entry, .{ .x = x, .y = rect.y }, color, background, rect);
            x += width;
        }
    }
    fn hit(self: *Frame, byte: usize, x: f32, y: f32) !void {
        if (self.hit_count == self.hits.len) return error.FrameCapacity;
        self.hits[self.hit_count] = .{ .byte = byte, .point = .{ .x = x, .y = y } };
        self.hit_count += 1;
    }
    pub fn nearest(self: *const Frame, point: ui.geometry.Point) ?usize {
        if (self.coverage == .chrome_only) return null;
        if (self.truncated_at) |stop| {
            if (point.y >= stop.y + 26 or (point.y >= stop.y and point.x >= stop.x)) return null;
        }
        var best: ?usize = null;
        var distance: f64 = std.math.inf(f64);
        for (self.hits[0..self.hit_count]) |item| {
            const dy = @abs(@as(f64, point.y) - (item.point.y + 13));
            const dx = @abs(@as(f64, point.x) - item.point.x);
            const value = dy * 32768 + dx;
            if (value < distance) {
                best = item.byte;
                distance = value;
            }
        }
        return best;
    }
    pub fn nearestField(self: *const Frame, point: ui.geometry.Point) ?usize {
        if (self.coverage == .chrome_only or !self.field_budget_complete) return null;
        var best: ?usize = null;
        var distance: f32 = std.math.inf(f32);
        for (self.field_hits[0..self.field_hit_count]) |item| {
            const next = @abs(point.x - item.point.x);
            if (next < distance) {
                distance = next;
                best = item.byte;
            }
        }
        return best;
    }
    /// Field-only label consumer: the ordinary label path deliberately tolerates
    /// budget clipping, but editable controls must account for that omission.
    fn fieldLabel(self: *Frame, text: []const u8, rect: Rect, color: render.Color, background: render.Color, limit: usize) !void {
        var iterator = (try std.unicode.Utf8View.init(text)).iterator();
        var x = rect.x;
        while (iterator.nextCodepoint()) |codepoint| {
            if (x >= rect.x + rect.w) return; // Intentional viewport clipping.
            if (codepoint < 32) return error.InvalidLabel;
            const entry = try self.glyph(codepoint);
            if (x + entry.width > rect.x + rect.w) return;
            if (self.count + 2 > limit) {
                self.field_budget_complete = false;
                self.partial();
                return;
            }
            try self.paintGlyph(entry, .{ .x = x, .y = rect.y }, color, background, rect);
            x += entry.width;
        }
    }
    fn drawFields(self: *Frame, controller: *const app.Controller, limit: usize) !void {
        self.field_block_start = self.count;
        const model = controller.inspector orelse return;
        const editor = &controller.field_editor;
        const layout = controller.layout;
        const panel = layout.inspector;
        const pages = app.field_edit.pageCount(model);
        for (layout.fieldPaging(), 0..) |rect, index| {
            var label_buffer: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&label_buffer, "{s}Fields {d}/{d}{s}", .{ if (index == 0) "< " else "", model.field_page + 1, pages, if (index == 0) "" else " >" });
            const focused = pages > 1 and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.field_previous) + index;
            try self.solid(rect, if (focused) selected else bg, panel);
            try self.fieldLabel(text, rect, fg, if (focused) selected else bg, limit);
        }
        for (layout.fieldRows(), 0..) |rect, index| {
            if (editor.active and editor.mode != .field) {
                var state_label: [4352]u8 = undefined;
                const text = editor.stateLabel(model, index, &state_label) catch |err| @errorName(err);
                try self.fieldLabel(text, rect, fg, bg, limit);
                continue;
            }
            const field = app.field_edit.visible(model, index) orelse continue;
            var value_buffer: [4095]u8 = undefined;
            const value = app.field_edit.Model.displayValue(model, field, &value_buffer) catch |err| switch (err) {
                error.WriteFailed, error.NoSpaceLeft => "[value exceeds display capacity]",
                error.InvalidReference => "[unresolved reference]",
                else => return err,
            };
            var label_buffer: [4352]u8 = undefined;
            const label_text = try std.fmt.bufPrint(&label_buffer, "{s}{s} = {s}", .{ field.name, if (field.derived) " [derived]" else "", if (value.len == 0) "[omitted]" else value });
            const focused = !field.derived and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.field_gain) + index;
            const editing = if (editor.field) |current| editor.active and std.mem.eql(u8, current.name, field.name) else false;
            const color = if (focused or editing) selected else bg;
            try self.solid(rect, color, panel);
            try self.fieldLabel(label_text, rect, fg, color, limit);
        }
        const value_rect = layout.fieldValue();
        if (!editor.active) {
            try self.fieldLabel("Select a field to edit", value_rect, fg, bg, limit);
        } else {
            try self.solid(value_rect, selected, panel);
            const text = editor.editor.buffer.bytes();
            const selection = editor.editor.buffer.selection;
            var before = (try std.unicode.Utf8View.init(text[0..selection.caret])).iterator();
            var caret_width: f32 = 0;
            while (before.nextCodepoint()) |cp| caret_width += (try self.measure(cp)).width;
            const scroll = @max(0, caret_width - value_rect.w + 12);
            var x = value_rect.x + 4 - scroll;
            const y = value_rect.y + 2;
            var it = (try std.unicode.Utf8View.init(text)).iterator();
            while (true) {
                if (x >= value_rect.x + value_rect.w) break; // Offscreen suffix.
                if (x >= value_rect.x and self.count + 4 > limit) {
                    self.field_budget_complete = false;
                    self.partial();
                    break;
                }
                const byte = it.i;
                if (editor.mode != .delete_state and x >= value_rect.x and x < value_rect.x + value_rect.w and ui.unicode.isBoundary(text, byte)) {
                    if (self.field_hit_count < self.field_hits.len) {
                        self.field_hits[self.field_hit_count] = .{ .byte = byte, .point = .{ .x = x, .y = y } };
                        self.field_hit_count += 1;
                    }
                    if (byte == selection.caret and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.field_value)) {
                        self.caret = .{ .x = x, .y = y, .w = 1, .h = 26 };
                        self.caret_visible = true;
                    }
                }
                const cp = it.nextCodepoint() orelse break;
                if (x >= value_rect.x + value_rect.w) break;
                const entry = if (x < value_rect.x) try self.measure(cp) else try self.glyph(cp);
                if (x >= value_rect.x) {
                    const chosen = byte >= selection.start() and byte < selection.end();
                    const background = if (chosen) bg else selected;
                    if (chosen) try self.solid(.{ .x = x, .y = y, .w = entry.width, .h = 26 }, bg, value_rect);
                    if (cp >= 32) try self.paintGlyph(entry, .{ .x = x, .y = y }, fg, background, value_rect);
                }
                x += entry.width;
            }
            if (self.caret_visible and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.field_value)) {
                try self.solid(self.caret, fg, value_rect);
                if (controller.dispatcher.composition.active) try self.fieldLabel(controller.dispatcher.composition.bytes(), .{ .x = self.caret.x + 2, .y = y, .w = @max(0, value_rect.x + value_rect.w - self.caret.x - 2), .h = 26 }, .{ 0.4, 0.85, 1, 1 }, selected, limit);
            }
            for (layout.fieldButtons(), [_][]const u8{ "Apply", "Cancel", "Clear ref" }, [_]app.layout.Widget{ .field_apply, .field_cancel, .field_clear }) |rect, label_text, id| {
                if (id == .field_clear and !editor.canClear()) continue;
                const focused = controller.dispatcher.focused == @intFromEnum(id);
                const color = if (focused) selected else bg;
                try self.solid(rect, color, panel);
                const button_text = if (id == .field_apply and editor.mode == .new_state) "Create" else if (id == .field_apply and editor.mode == .delete_state) "Delete" else label_text;
                try self.fieldLabel(button_text, rect, fg, color, limit);
            }
        }
        if (app.field_edit.Model.stateAvailable(model, try controller.document()) and layout.statesFit()) {
            for (layout.stateButtons(), [_][]const u8{ "New state", "Delete state" }, [_]app.layout.Widget{ .state_new, .state_delete }) |rect, text, id| {
                const color = if (controller.dispatcher.focused == @intFromEnum(id)) selected else bg;
                try self.solid(rect, color, panel);
                try self.fieldLabel(text, rect, fg, color, limit);
            }
        }
        if (editor.active and editor.mode != .field) {
            try self.fieldLabel(if (editor.mode == .new_state) "Enter new ID; inherits shown state" else "Confirm deletion; references reject", .{ .x = value_rect.x, .y = layout.fieldButtons()[0].y + 58, .w = value_rect.w, .h = 26 }, fg, bg, limit);
        }
        if (editor.field) |field| {
            var hint: [512]u8 = undefined;
            const text = if (field.reference) |ref|
                try std.fmt.bufPrint(&hint, "Quoted {s} ID{s}", .{ @tagName(ref.table), if (ref.optional) "; Clear ref omits" else "" })
            else if (field.kind == .enumeration)
                try std.fmt.bufPrint(&hint, "Quoted: {s}", .{field.choices})
            else if (field.kind == .range) "Table range: {first=0, count=1}" else if (field.kind == .boolean) "Boolean: true | false" else try std.fmt.bufPrint(&hint, "{s}{s}{s}", .{ field.type_name, if (field.unit == .none) "" else "; ", if (field.unit == .none) "" else @tagName(field.unit) });
            try self.fieldLabel(text, .{ .x = value_rect.x, .y = layout.fieldButtons()[0].y + 58, .w = value_rect.w, .h = 26 }, fg, bg, limit);
        }
        const error_rect: Rect = .{ .x = value_rect.x, .y = layout.fieldButtons()[0].y + 32, .w = value_rect.w, .h = 26 };
        var error_buffer: [256]u8 = undefined;
        if (editor.failure) |err| {
            const text = if (editor.diagnostic.context.line) |line| try std.fmt.bufPrint(&error_buffer, "{s}; candidate line {d}", .{ @errorName(err), line }) else @errorName(err);
            try self.fieldLabel(text, error_rect, fg, bg, limit);
        } else {
            const doc = try controller.document();
            if (doc.validation == .failed) {
                const failure = doc.validation.failed;
                const text = if (failure.pipeline_failure) |pipeline| try std.fmt.bufPrint(&error_buffer, "{s}: {s}", .{ @tagName(pipeline.stage), @errorName(failure.cause) }) else @errorName(failure.cause);
                try self.fieldLabel(text, error_rect, fg, bg, limit);
            }
        }
    }
    pub fn build(self: *Frame, controller: *const app.Controller, native_status: []const u8) ![]const render.Quad {
        return self.buildMode(controller, native_status, !controller.modalActive());
    }
    /// Native host entry: expected bounded frame failures preserve the document
    /// and expose a chrome-only frame. Device/GPU errors never enter this path.
    pub fn buildRecovering(self: *Frame, controller: *app.Controller, native_status: []const u8) ![]const render.Quad {
        const commands = self.build(controller, native_status) catch |err| {
            if (!recoverableFrameError(err)) return err;
            controller.status = .{ .failed = err };
            controller.field_render_suspended = true;
            controller.resident_render_suspended = true;
            try controller.syncInspectorControls();
            const fallback = try self.buildMode(controller, native_status, false);
            self.recovery_error = err;
            return fallback;
        };
        controller.resident_render_suspended = self.coverage == .chrome_only or !self.resident_budget_complete;
        controller.field_render_suspended = self.coverage == .chrome_only or !self.field_budget_complete;
        if (!self.field_budget_complete) {
            self.field_hit_count = 0;
            if (controller.dispatcher.focused == @intFromEnum(app.layout.Widget.field_value)) self.caret_visible = false;
        }
        try controller.syncInspectorControls();
        return commands;
    }
    /// Read-only inspector drawing is shared with the same bounded glyph path.
    /// Rows have no hit regions. Registered inspector, preview and profile
    /// controls are painted even when document geometry is suspended.
    pub fn drawInspector(self: *Frame, controller: *const app.Controller, draw_rows: bool, limit: usize) !void {
        if (limit > self.quads.len) return error.FrameCapacity;
        const model = controller.inspector orelse return;
        const panel = controller.layout.inspector;
        if (panel.w == 0) return;
        try self.solid(panel, bg, controller.layout.window);
        for (controller.layout.inspector_buttons, [_][]const u8{ "Previous", "Next", if (controller.residentPage()) "Resident" else "Report" }, 0..) |rect, text, index| {
            const focused = controller.dispatcher.focused == @intFromEnum(app.layout.Widget.inspect_previous) + index;
            const color = if (focused) selected else bg;
            try self.solid(rect, color, panel);
            try self.label(text, .{ .x = rect.x + 3, .y = rect.y + 3, .w = rect.w - 6, .h = 24 }, fg, color);
        }
        if (controller.residentPage()) {
            if (!draw_rows or !controller.layout.residentFits()) {
                self.resident_budget_complete = false;
                return;
            }
            var label_storage: [app.layout.resident_widgets.len][96]u8 = undefined;
            var labels: [app.layout.resident_widgets.len][]const u8 = undefined;
            for (app.layout.resident_widgets, &labels, 0..) |widget, *caption, i| caption.* = try controller.residentControlLabel(widget, &label_storage[i]);
            const enabled = controller.residentEnabledMask();
            var row_storage: [8][160]u8 = undefined;
            var rows: [8][]const u8 = undefined;
            for (&rows, 0..) |*row, i| row.* = if (i == 5) controller.residentRequestLabel() orelse try controller.residentRow(i, &row_storage[i]) else try controller.residentRow(i, &row_storage[i]);
            var state_text: [272]u8 = undefined;
            const selected_state = try controller.residentStateLabel(&state_text);
            // Prepare every fallible label before drawing and reserve a full
            // block: one solid per button, at most two quads per UTF-8 byte.
            // buildRecovering removes all hit targets if this block is omitted.
            var required_quads: usize = labels.len + 2 * selected_state.len;
            for (labels) |text| required_quads += 2 * text.len;
            for (rows) |text| required_quads += 2 * text.len;
            if (required_quads > limit -| self.count) {
                self.resident_budget_complete = false;
                return;
            }
            const resident_start = self.count;
            for (controller.layout.residentButtons(), labels, app.layout.resident_widgets, enabled) |rect, text, id, active| {
                const focused = controller.dispatcher.focused == @intFromEnum(id);
                const color = if (focused) selected else bg;
                try self.solid(rect, color, panel);
                try self.label(text, .{ .x = rect.x + 3, .y = rect.y + 3, .w = rect.w - 6, .h = 24 }, if (active) fg else .{ 0.40, 0.45, 0.49, 1 }, color);
            }
            for (rows, 0..) |row, i| {
                try self.label(row, .{ .x = panel.x + 4, .y = panel.y + app.layout.resident_rows_y + @as(f32, @floatFromInt(i)) * 26, .w = panel.w - 8, .h = 26 }, fg, bg);
            }
            try self.label(selected_state, .{ .x = panel.x + 4, .y = panel.y + app.layout.resident_state_y, .w = panel.w - 8, .h = 26 }, fg, bg);
            if (self.count > limit) {
                self.count = resident_start;
                self.resident_budget_complete = false;
            }
            return;
        }
        if (controller.preview != null and controller.layout.preview_enabled) {
            for (controller.layout.preview_buttons, [_][]const u8{ "Render", "Cleanup", "Clear" }, 0..) |rect, text, index| {
                const focused = controller.dispatcher.focused == @intFromEnum(app.layout.Widget.preview_render) + index;
                const color = if (focused) selected else bg;
                try self.solid(rect, color, panel);
                try self.label(text, .{ .x = rect.x + 3, .y = rect.y + 3, .w = rect.w - 6, .h = 24 }, if (controller.offlineAudioAllowed()) fg else .{ 0.40, 0.45, 0.49, 1 }, color);
            }
        }
        if (controller.layout.preview_enabled) if (controller.preview) |preview| {
            for (controller.layout.profile_buttons, [_][]const u8{ "Layer", "Parameter", "Bind", "Sampling", "SFX mode", "Default" }, 0..) |rect, text, index| {
                const focused = controller.dispatcher.focused == @intFromEnum(app.layout.Widget.profile_layer) + index;
                const color = if (focused) selected else bg;
                try self.solid(rect, color, panel);
                try self.label(text, .{ .x = rect.x + 3, .y = rect.y + 3, .w = rect.w - 6, .h = 24 }, if (controller.offlineAudioAllowed()) fg else .{ 0.40, 0.45, 0.49, 1 }, color);
            }
            if (draw_rows) for (0..2) |index| {
                var profile_text: [160]u8 = undefined;
                const y = panel.y + 144 + @as(f32, @floatFromInt(index)) * 24;
                if (y + 24 > panel.y + panel.h) break;
                const text = try app.profile.label(preview, &controller.profile_selection, try controller.document(), index, &profile_text);
                try self.labelBounded(text, .{ .x = panel.x + 4, .y = y, .w = panel.w - 8, .h = 24 }, fg, bg, limit);
            };
        };
        if (!draw_rows) return;
        const doc = try controller.document();
        const fields = app.field_edit.Model.available(model, doc) and controller.layout.fieldsFit();
        if (fields) try self.drawFields(controller, limit);
        const rows = if (fields) @as(usize, 1) else app.inspector.row_count;
        for (0..rows) |index| {
            const y = panel.y + @as(f32, if (controller.preview != null) 198 else 38) + @as(f32, @floatFromInt(index)) * 26;
            if (y + 26 > panel.y + panel.h) break;
            var storage: [512]u8 = undefined;
            const text = if (model.page == .preview and controller.preview != null)
                controller.preview.?.row(doc, if (model.product) |*value| value else null, index, &storage) catch |err| @errorName(err)
            else
                model.row(doc, index, &storage) catch |err| @errorName(err);
            const rect: Rect = .{ .x = panel.x + 4, .y = y, .w = panel.w - 8, .h = 26 };
            if (fields) try self.fieldLabel(text, rect, fg, bg, limit) else try self.labelBounded(text, rect, fg, bg, limit);
        }
        if (fields) self.field_block_end = self.count;
    }
    fn buildMode(self: *Frame, controller: *const app.Controller, native_status: []const u8, draw_source: bool) ![]const render.Quad {
        if (draw_source and self.quads.len < chrome_reserve) return error.FrameCapacity;
        // Refresh a saturated atlas on the next frame; no previous-frame quads
        // are reused across generation changes. The current frame remains bounded.
        if (self.atlas_limited != 0) self.atlas.clear();
        self.count = 0;
        self.hit_count = 0;
        self.field_hit_count = 0;
        self.field_budget_complete = true;
        self.resident_budget_complete = true;
        self.field_block_start = 0;
        self.field_block_end = 0;
        self.caret_visible = false;
        self.missing_glyphs = 0;
        self.atlas_limited = 0;
        self.coverage = if (draw_source) .complete else .chrome_only;
        self.truncated_at = null;
        self.recovery_error = null;
        // Reserve real pinned-font ASCII for status and close confirmation.
        // Arbitrary source glyphs cannot evict these chrome glyphs mid-frame.
        for (32..127) |codepoint| _ = try self.glyph(@intCast(codepoint));
        const body_limit = self.quads.len -| chrome_reserve;
        const layout = controller.layout;
        try self.solid(layout.window, bg, layout.window);
        for (layout.toolbar, [_][]const u8{ "Validate", "Save", "Undo", "Redo", "Close" }, 0..) |rect, name, index| {
            const focus = controller.dispatcher.focused == index + @intFromEnum(app.layout.Widget.validate);
            const color: render.Color = if (focus) .{ 0.16, 0.29, 0.40, 1 } else .{ 0.10, 0.14, 0.18, 1 };
            try self.solid(rect, color, layout.window);
            try self.label(name, .{ .x = rect.x + 8, .y = rect.y + 4, .w = rect.w - 16, .h = 24 }, fg, color);
        }
        try self.drawInspector(controller, draw_source, body_limit);
        const text = controller.buffer.bytes();
        const selection = controller.buffer.selection;
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        var x = layout.source.x + 8 - controller.scroll.offset.x;
        var y = layout.source.y + 4 - controller.scroll.offset.y;
        const left = x;
        while (draw_source) {
            if (self.count + 4 > body_limit or self.hit_count == self.hits.len) {
                self.partial();
                self.truncated_at = .{ .x = x, .y = y };
                break;
            }
            const byte = it.i;
            const visible_y = y + 26 >= layout.source.y and y < layout.source.y + layout.source.h;
            if (visible_y and ui.unicode.isBoundary(text, byte)) {
                if (x >= layout.source.x - 64 and x < layout.source.x + layout.source.w) try self.hit(byte, x, y);
                if (byte == selection.caret and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.source)) {
                    self.caret = .{ .x = x, .y = y, .w = 1, .h = 26 };
                    self.caret_visible = x >= layout.source.x and x < layout.source.x + layout.source.w;
                }
            }
            const codepoint = it.nextCodepoint() orelse break;
            if (codepoint == '\n') {
                x = left;
                y += 26;
                continue;
            }
            if (codepoint == '\r') continue;
            // Offscreen lines do not fill the bounded atlas with invisible text.
            if (!visible_y) {
                if (y >= layout.source.y + layout.source.h) break;
                continue;
            }
            // Right-clipped codepoints need no glyph or hit geometry. Newline
            // handling above still resets the exact next-line origin.
            if (x >= layout.source.x + layout.source.w) continue;
            var entry = if (x < layout.source.x) try self.measure(codepoint) else try self.glyph(codepoint);
            const width = entry.width;
            const inside = x + width >= layout.source.x and x < layout.source.x + layout.source.w;
            if (inside and x < layout.source.x) entry = try self.glyph(codepoint);
            if (inside) {
                const chosen = byte >= selection.start() and byte < selection.end();
                const background = if (chosen) selected else bg;
                if (chosen) try self.solid(.{ .x = x, .y = y, .w = width, .h = 26 }, selected, layout.source);
                if (codepoint != '\t') try self.paintGlyph(entry, .{ .x = x, .y = y }, fg, background, layout.source);
            }
            x += width;
        }
        if (self.caret_visible and !controller.modalActive() and controller.dispatcher.focused == @intFromEnum(app.layout.Widget.source)) {
            try self.solid(self.caret, fg, layout.source);
            if (controller.dispatcher.composition.active) {
                const preedit: Rect = .{ .x = self.caret.x + 2, .y = self.caret.y, .w = @max(0, layout.source.x + layout.source.w - self.caret.x - 2), .h = 26 };
                try self.labelBounded(controller.dispatcher.composition.bytes(), preedit, .{ 0.4, 0.85, 1, 1 }, bg, body_limit);
                try self.solid(.{ .x = preedit.x, .y = preedit.y + 24, .w = preedit.w, .h = 1 }, fg, layout.source);
            }
        }
        var storage: [256]u8 = undefined;
        const doc = try controller.document();
        const label_text = if (controller.recovery != null and controller.recovery.?.failure != null)
            try std.fmt.bufPrint(&storage, "Recovery warning: {s}  revision {d}  {s}", .{ @errorName(controller.recovery.?.failure.?), controller.revision, if (doc.dirty()) "unsaved" else "saved" })
        else if (controller.inspection_pending) |err|
            try std.fmt.bufPrint(&storage, "Changed revision {d}; inspection retry needed: {s}", .{ controller.revision, @errorName(err) })
        else switch (controller.status) {
            .ready, .changed, .cancelled => try std.fmt.bufPrint(&storage, "project.toml  revision {d}  {s}  {s}", .{ controller.revision, if (doc.dirty()) "unsaved" else "saved", native_status }),
            .failed => |err| try std.fmt.bufPrint(&storage, "{s}  revision {d}  {s}", .{ @errorName(err), controller.revision, native_status }),
            .validated, .saved => |receipt| try std.fmt.bufPrint(&storage, "{s} revision {d} generation {d}  bank {x}  {s}", .{ @tagName(controller.status), receipt.revision, receipt.generation, receipt.artifact_hash[0..8], native_status }),
            .closed => "Closed",
        };
        var warning_storage: [512]u8 = undefined;
        const status_text = switch (self.coverage) {
            .complete => label_text,
            .partial => try std.fmt.bufPrint(&warning_storage, "PARTIAL VIEW: font gaps {d}, atlas limits {d}, clipped {s}  {s}", .{ self.missing_glyphs, self.atlas_limited, if (self.truncated_at != null) "yes" else "no", label_text }),
            .chrome_only => try std.fmt.bufPrint(&warning_storage, "DOCUMENT VIEW SUSPENDED  {s}", .{label_text}),
        };
        try self.label(status_text, layout.status, fg, bg);
        if (controller.recoveryPending() and !controller.modal_close) {
            const recovery = controller.recovery.?;
            try self.solid(layout.modal, selected, layout.window);
            var message: [180]u8 = undefined;
            const recovery_label = if (recovery.failure) |err| try std.fmt.bufPrint(&message, "Recovery {d}/{d}: {s}", .{ recovery.cursor + 1, recovery.count, @errorName(err) }) else try std.fmt.bufPrint(&message, "Recovery draft {d}/{d}: choose explicitly", .{ recovery.cursor + 1, recovery.count });
            try self.label(recovery_label, .{ .x = layout.modal.x + 12, .y = layout.modal.y + 12, .w = layout.modal.w - 24, .h = 64 }, fg, selected);
            for (layout.recoveryButtons(), [_][]const u8{ "Restore", "Keep", "Discard" }) |rect, name| {
                try self.solid(rect, bg, layout.modal);
                try self.label(name, rect, fg, bg);
            }
        }
        if (controller.modal_close) {
            try self.solid(layout.modal, selected, layout.window);
            try self.label(if (controller.pending_exit != null) "Closing audio; waiting for cleanup" else if (controller.preview != null and controller.preview.?.cleanupPending()) "Cleanup pending; close will retry" else "Discard unsaved changes?", .{ .x = layout.modal.x + 16, .y = layout.modal.y + 16, .w = layout.modal.w - 32, .h = 32 }, fg, selected);
            try self.solid(layout.cancel, bg, layout.modal);
            try self.solid(layout.discard, bg, layout.modal);
            try self.label("Keep editing", layout.cancel, fg, bg);
            try self.label("Discard / close", layout.discard, fg, bg);
        }
        return self.quads[0..self.count];
    }
};
