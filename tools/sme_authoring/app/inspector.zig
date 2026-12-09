//! Read-only widgets consume the actual parser and retained compiler product.
//! The UI owns this object separately from Controller and Workspace lifetimes.
const std = @import("std");
const work = @import("sme-author-workspace");
const compiled = @import("compiled_view.zig");
const edit = @import("sme-author-source-edit");
const project = work.document.project;
const scanner = work.document.pipeline.quality;
pub const row_count = 8;
pub const Page = enum { fields, quality, preview, resident };
pub const Model = struct {
    allocator: std.mem.Allocator,
    parsed: ?project.Project = null,
    product: ?compiled.View = null,
    document_id: u64 = 0,
    revision: u64 = 0,
    parse_error: ?anyerror = null,
    diagnostic: project.ProjectDiagnostic = .{},
    selected: usize = 0,
    page: Page = .fields,
    /// Bounded field-control page; record navigation resets it.
    field_page: usize = 0,
    selection_intent: enum { none, record, first_state } = .none,
    state_inspection_retry: bool = false,
    selection_document_id: u64 = 0,
    selection_revision: u64 = 0,
    selection_table: edit.schema.Table = .states,
    selection_id: [edit.schema.Limits.id_bytes]u8 = undefined,
    selection_id_len: usize = 0,
    pub fn init(allocator: std.mem.Allocator) Model {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Model) void {
        if (self.parsed) |*value| value.deinit();
        if (self.product) |*value| value.deinit();
        self.* = undefined;
    }
    pub fn refresh(self: *Model, doc: *const work.Document) void {
        if (self.selection_document_id != doc.id or self.selection_revision != doc.revision) {
            self.selection_intent = .none;
            self.state_inspection_retry = false;
        }
        if (self.document_id == doc.id and self.revision == doc.revision) {
            if (self.parsed != null) {
                self.state_inspection_retry = false;
                self.resolveSelection();
                return;
            }
            // Only a post-commit state-selection OOM retries the same revision.
            // Malformed-source diagnostics retain their ordinary behavior.
            if (!self.state_inspection_retry) return;
            const previous_error = self.parse_error orelse return;
            if (previous_error != error.OutOfMemory) return;
        }
        if (self.parsed) |*value| value.deinit();
        self.parsed = null;
        self.document_id = doc.id;
        self.revision = doc.revision;
        self.diagnostic = .{};
        self.parse_error = null;
        self.parsed = doc.snapshot(self.allocator, &self.diagnostic) catch |err| {
            self.parse_error = err;
            if (err != error.OutOfMemory) self.state_inspection_retry = false;
            return;
        };
        self.state_inspection_retry = false;
        const count = self.parsed.?.sourceAST().authors.len;
        self.selected = if (count == 0) 0 else @min(self.selected, count - 1);
        self.resolveSelection();
    }
    /// A stale request may finish, but it cannot replace the current inspector.
    pub fn adopt(self: *Model, request: *work.Request, doc: *const work.Document) !void {
        var next = try compiled.View.take(request);
        if (!next.current(doc)) {
            next.deinit();
            return error.StaleRevision;
        }
        if (self.product) |*previous| previous.deinit();
        self.product = next;
        self.refresh(doc);
    }
    pub fn navigate(self: *Model, doc: *const work.Document, forward: bool) void {
        self.refresh(doc);
        self.selection_intent = .none;
        const parsed = if (self.parsed) |*value| value else return;
        const count = parsed.sourceAST().authors.len;
        if (count == 0) return;
        self.field_page = 0;
        self.selected = if (forward) (self.selected + 1) % count else (self.selected + count - 1) % count;
    }
    pub fn inspectionPending(self: *const Model) bool {
        return self.state_inspection_retry or self.selection_intent != .none;
    }
    pub fn selectionPending(self: *const Model) bool {
        return self.selection_intent != .none;
    }
    fn resolveSelection(self: *Model) void {
        if (self.selection_intent == .none) return;
        const parsed = if (self.parsed) |*value| value else return;
        for (parsed.sourceAST().authors, 0..) |item, i| {
            const matches = if (self.selection_intent == .first_state) item.table == .states else item.table == self.selection_table and std.mem.eql(u8, item.id, self.selection_id[0..self.selection_id_len]);
            if (matches) {
                self.selected = i;
                self.field_page = 0;
                self.selection_intent = .none;
                return;
            }
        }
    }
    /// Keep the intended authored identity in bounded owned memory across a
    /// transient inspector-only failure after the source transaction committed.
    pub fn selectRecord(self: *Model, doc: *const work.Document, record: edit.Record) bool {
        if (record.id.len > self.selection_id.len) return false;
        @memcpy(self.selection_id[0..record.id.len], record.id);
        self.selection_id_len = record.id.len;
        self.selection_table = record.table;
        self.selection_document_id = doc.id;
        self.selection_revision = doc.revision;
        self.selection_intent = .record;
        self.state_inspection_retry = true;
        self.refresh(doc);
        return !self.selectionPending();
    }
    pub fn selectFirstState(self: *Model, doc: *const work.Document) void {
        self.selection_document_id = doc.id;
        self.selection_revision = doc.revision;
        self.selection_intent = .first_state;
        self.state_inspection_retry = true;
        self.refresh(doc);
    }
    fn textPrefix(bytes: []const u8) []const u8 {
        var end = @min(bytes.len, 96);
        while (end != bytes.len and end > 0 and bytes[end] & 0xc0 == 0x80) end -= 1;
        return bytes[0..end];
    }
    /// Bounded labels borrow only until the next refresh or product replacement.
    /// No source path or runtime values are invented from a schema default.
    pub fn row(self: *const Model, doc: *const work.Document, index: usize, buffer: []u8) ![]const u8 {
        if (self.page == .resident) return if (index == 0) "Resident consumer unavailable" else "";
        if (self.page == .preview) return if (index == 0) "Preview consumer unavailable" else "";
        if (self.document_id != doc.id or self.revision != doc.revision) return "Inspector awaits current revision";
        if (self.parse_error) |err| {
            if (index != 0) return "";
            if (self.diagnostic.context.line) |line| return std.fmt.bufPrint(buffer, "{s} at line {d}", .{ @errorName(err), line });
            return std.fmt.bufPrint(buffer, "{s}", .{@errorName(err)});
        }
        const parsed = if (self.parsed) |*value| value else return "No parsed source";
        const authors = parsed.sourceAST().authors;
        if (authors.len == 0) return if (index == 0) "No source records" else "";
        const author = authors[self.selected];
        if (index == 0) return std.fmt.bufPrint(buffer, "{s} / \"{f}\"", .{ @tagName(author.table), std.zig.fmtString(textPrefix(author.id)) });
        if (self.page == .fields) {
            if (index == 1) return "Escaped literals; edit in source pane";
            var fields: [128]edit.Field = undefined;
            const present = try edit.fields(parsed, .{ .table = author.table, .id = author.id }, &fields);
            const field_index = index - 2;
            if (field_index >= present.len) return "";
            const field = present[field_index];
            return std.fmt.bufPrint(buffer, "{s} = {f}{s}", .{ textPrefix(field.name), std.zig.fmtString(textPrefix(field.literal)), if (field.literal.len > 96) "..." else "" });
        }
        const product = if (self.product) |*value| value else return if (index == 1) "Validate current source for real reports" else "";
        if (!product.current(doc)) return if (index == 1) "Compiled report is stale; validate again" else "";
        const report = try product.report(doc);
        if (index == 1) return std.fmt.bufPrint(buffer, "generation {d}, bank {d} bytes", .{ report.metadata.generation, report.bank_bytes.? });
        if (author.table != .sounds) return if (index == 2) "Select a sound for its measured quality" else "";
        const id = parsed.sourceAST().tables.sounds[author.index].key.id;
        for (report.tables.sounds) |sound| {
            if (sound.key.id != id) continue;
            const quality = report.tables.quality_reports[sound.quality_report];
            return switch (index) {
                2 => std.fmt.bufPrint(buffer, "{s}, {d} frames, {d} channels", .{ @tagName(sound.storage), sound.frames, sound.channels }),
                3 => std.fmt.bufPrint(buffer, "measurements 0x{x}, {s}", .{ quality.completed_measurements, @tagName(quality.stage) }),
                4 => if (quality.completed_measurements & (scanner.measurementBit(.sample_peak) | scanner.measurementBit(.true_peak)) == (scanner.measurementBit(.sample_peak) | scanner.measurementBit(.true_peak))) std.fmt.bufPrint(buffer, "peak {d:.4}, true peak {d:.4}", .{ quality.sample_peak, quality.true_peak }) else "Peak measurements unavailable",
                5 => if (quality.completed_measurements & scanner.measurementBit(.rms) != 0) std.fmt.bufPrint(buffer, "RMS {d:.4}, loudness {s}", .{ quality.rms, @tagName(quality.loudness_state) }) else "RMS measurement unavailable",
                6 => if (quality.completed_measurements & scanner.measurementBit(.lufs) != 0 and quality.loudness_state == .measured) std.fmt.bufPrint(buffer, "integrated {d:.2} LUFS", .{quality.integrated_lufs}) else "LUFS unavailable for this measurement",
                7 => std.fmt.bufPrint(buffer, "chunks {d}, seek entries {d}", .{ sound.chunks.count, sound.seeks.count }),
                else => "",
            };
        }
        return if (index == 2) "Selected source sound absent from compiled product" else "";
    }
};
