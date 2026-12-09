//! Typed inspector controls over the shared SourceAST. Descriptors reflect the
//! real record types; parser-owned reference/boolean rules remain authoritative.
//! This is a bounded literal editor, not a graph/timeline or a second schema.
const std = @import("std");
const ui = @import("sme-ui");
const work = @import("sme-author-workspace");
const inspector = @import("inspector.zig");
const edit = @import("sme-author-source-edit");
const compiler = work.document.pipeline.compiler;
const schema = compiler.schema;
pub const page_size = 3;
pub const Editor = ui.textbox.TextBox(4095);
pub const Kind = enum { integer, number, boolean, enumeration, reference, range };
pub const Unit = enum { none, frames, ticks, bars, db, milli_bpm, quarter_note_ppq };
pub const Field = struct {
    name: []const u8,
    kind: Kind,
    type_name: []const u8,
    unit: Unit,
    reference: ?compiler.Reference = null,
    choices: []const u8 = "",
    derived: bool = false,
};
/// UI coverage only. Field names, types, defaults, enum values and references
/// come from schema.Record and compiler metadata, never this table allowlist.
pub const supported_tables = [_]schema.Table{
    .states,      .parameters,  .contexts,         .themes,     .segments,    .selectors,    .candidates,
    .layers,      .transitions, .transition_paths, .tempos,     .tempo_spans, .tempo_meters, .anchors,
    .beat_groups, .cues,        .fills,            .fill_steps, .buses,       .bus_sends,    .sidechains,
    .stingers,    .curves,      .curve_points,
};
fn units(name: []const u8) Unit {
    if (std.mem.endsWith(u8, name, "milli_bpm")) return .milli_bpm;
    if (std.mem.eql(u8, name, "ppq")) return .quarter_note_ppq;
    if (std.mem.endsWith(u8, name, "_db")) return .db;
    if (std.mem.endsWith(u8, name, "_bars")) return .bars;
    if (std.mem.endsWith(u8, name, "_ticks") or std.mem.endsWith(u8, name, "_tick") or std.mem.eql(u8, name, "tick")) return .ticks;
    if (std.mem.endsWith(u8, name, "_frames") or std.mem.endsWith(u8, name, "_frame") or std.mem.eql(u8, name, "frames") or std.mem.eql(u8, name, "frame") or std.mem.eql(u8, name, "loop_start") or std.mem.eql(u8, name, "loop_end") or std.mem.eql(u8, name, "source_start")) return .frames;
    return .none;
}
/// These are outputs of existing compiler passes. They remain visible so a
/// source default is not mistaken for a measured/compiled value.
fn derived(table: schema.Table, name: []const u8) bool {
    return switch (table) {
        .segments => std.mem.eql(u8, name, "decoded_bytes") or std.mem.eql(u8, name, "frames"),
        .cues => std.mem.eql(u8, name, "frame"),
        .tempos => std.mem.eql(u8, name, "beats") or std.mem.eql(u8, name, "bars") or std.mem.eql(u8, name, "queries") or std.mem.eql(u8, name, "total_frames"),
        .tempo_spans => std.mem.eql(u8, name, "start_frame") or std.mem.eql(u8, name, "end_frame"),
        else => false,
    };
}
fn choiceText(comptime T: type) []const u8 {
    comptime var text: []const u8 = "";
    inline for (std.meta.fields(T), 0..) |item, i| text = text ++ (if (i == 0) "" else " | ") ++ item.name;
    return text;
}
fn describe(comptime table: schema.Table, comptime name: []const u8, comptime T: type) Field {
    const ref = compiler.referenceTarget(table, name, null) catch unreachable;
    return .{
        .name = name,
        .type_name = @typeName(T),
        .unit = units(name),
        .reference = ref,
        .derived = derived(table, name),
        .kind = if (ref != null) .reference else if (compiler.booleanField(table, name)) .boolean else if (T == schema.Range) .range else switch (@typeInfo(T)) {
            .int => .integer,
            .float => .number,
            .@"enum" => .enumeration,
            else => @compileError("Inspector field needs an explicit typed consumer"),
        },
        .choices = if (@typeInfo(T) == .@"enum") choiceText(T) else "",
    };
}
fn priority(comptime table: schema.Table, comptime name: []const u8) bool {
    return table == .layers and (std.mem.eql(u8, name, "gain_db") or std.mem.eql(u8, name, "required") or std.mem.eql(u8, name, "drop_rank"));
}
/// Static names and descriptors cannot dangle when an inspector refreshes.
pub fn descriptor(table: schema.Table, index: usize) ?Field {
    inline for (supported_tables) |tag| if (table == tag) {
        const T = schema.Record(tag);
        if (comptime tag == .beat_groups) return if (index == 0) describe(tag, "value", T) else null;
        var ordinal: usize = 0;
        if (comptime tag == .layers) inline for (.{ "gain_db", "required", "drop_rank" }) |name| {
            if (index == ordinal) return describe(tag, name, @FieldType(T, name));
            ordinal += 1;
        };
        inline for (std.meta.fields(T)) |field| {
            if (comptime !std.mem.eql(u8, field.name, "key") and !priority(tag, field.name)) {
                if (index == ordinal) return describe(tag, field.name, field.type);
                ordinal += 1;
            }
        }
        return null;
    };
    return null;
}
pub fn count(table: schema.Table) usize {
    var n: usize = 0;
    while (descriptor(table, n) != null) : (n += 1) {}
    return n;
}
fn author(model: *const inspector.Model) !compiler.AuthorRecord {
    const parsed = if (model.parsed) |*p| p else return error.InvalidDraft;
    const authors = parsed.sourceAST().authors;
    if (model.selected >= authors.len) return error.UnknownRecord;
    return authors[model.selected];
}
pub fn pageCount(model: *const inspector.Model) usize {
    const selected = author(model) catch return 0;
    return (count(selected.table) + page_size - 1) / page_size;
}
pub fn visible(model: *const inspector.Model, row: usize) ?Field {
    if (row >= page_size or model.field_page >= pageCount(model)) return null;
    const selected = author(model) catch return null;
    return descriptor(selected.table, model.field_page * page_size + row);
}
pub fn visibleMask(model: *const inspector.Model) [page_size]bool {
    var result: [page_size]bool = @splat(false);
    for (&result, 0..) |*enabled, row| if (visible(model, row)) |field| {
        enabled.* = !field.derived;
    };
    return result;
}
/// Basic TOML string encoding, for displaying a resolved author reference. No
/// compiler index or sentinel is ever emitted as a source reference literal.
fn quoted(bytes: []const u8, buffer: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try w.writeByte('"');
    for (bytes) |byte| switch (byte) {
        '"', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(byte);
        },
        0...31, 127 => try w.print("\\u{X:0>4}", .{@as(u16, byte)}),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
    return w.buffered();
}
fn formatted(comptime T: type, value: T, field: Field, ast: *const compiler.SourceAST, buffer: []u8) ![]const u8 {
    if (comptime T == u32) if (field.reference) |ref| {
        if (value == schema.none and ref.optional) return "";
        for (ast.authors) |target| if (target.table == ref.table and target.index == value) return quoted(target.id, buffer);
        return error.InvalidReference;
    };
    if (comptime T == u8) if (field.kind == .boolean) return if (value == 1) "true" else "false";
    if (comptime T == schema.Range) return std.fmt.bufPrint(buffer, "{{first={d}, count={d}}}", .{ value.first, value.count });
    return switch (@typeInfo(T)) {
        .int, .float => std.fmt.bufPrint(buffer, "{d}", .{value}),
        .@"enum" => quoted(@tagName(value), buffer),
        else => unreachable,
    };
}
pub const Mode = enum { field, new_state, delete_state };
pub const Model = struct {
    mode: Mode = .field,
    active: bool = false,
    document_id: u64 = 0,
    revision: u64 = 0,
    table: schema.Table = .layers,
    id_bytes: [4095]u8 = undefined,
    id_len: usize = 0,
    field: ?Field = null,
    field_page: usize = 0,
    editor: Editor = .{ .multiline = false },
    failure: ?anyerror = null,
    diagnostic: work.document.project.ProjectDiagnostic = .{},
    pub fn id(self: *const Model) []const u8 {
        return self.id_bytes[0..self.id_len];
    }
    pub fn cancel(self: *Model) void {
        self.active = false;
        self.field = null;
        self.failure = null;
        self.diagnostic = .{};
    }
    pub fn available(model: *const inspector.Model, doc: *const work.Document) bool {
        if (model.page != .fields or model.document_id != doc.id or model.revision != doc.revision) return false;
        const selected = author(model) catch return false;
        return count(selected.table) != 0;
    }
    pub fn current(self: *const Model, model: *const inspector.Model, doc: *const work.Document) bool {
        if (!self.active or (self.mode == .field and self.field == null) or self.document_id != doc.id or self.revision != doc.revision or self.field_page != model.field_page or !available(model, doc)) return false;
        const selected = author(model) catch return false;
        return self.table == selected.table and std.mem.eql(u8, self.id(), selected.id);
    }
    pub fn displayValue(model: *const inspector.Model, field: Field, buffer: []u8) ![]const u8 {
        const selected = try author(model);
        const ast = model.parsed.?.sourceAST();
        inline for (supported_tables) |tag| if (selected.table == tag) {
            const value = @field(ast.tables, @tagName(tag))[selected.index];
            if (comptime tag == .beat_groups) return formatted(schema.Record(tag), value, field, ast, buffer);
            inline for (std.meta.fields(schema.Record(tag))) |item| {
                if (comptime !std.mem.eql(u8, item.name, "key")) if (std.mem.eql(u8, item.name, field.name)) return formatted(item.type, @field(value, item.name), field, ast, buffer);
            }
        };
        return error.UnknownField;
    }
    pub fn begin(self: *Model, model: *const inspector.Model, doc: *const work.Document, row: usize) !void {
        if (!available(model, doc)) return error.SelectRecordForField;
        const field = visible(model, row) orelse return error.UnknownField;
        if (field.derived) return error.DerivedField;
        const parsed = if (model.parsed) |*p| p else return error.InvalidDraft;
        const selected = try author(model);
        if (selected.id.len > self.id_bytes.len) return error.FieldIdentityTooLarge;
        var storage: [128]edit.Field = undefined;
        const fields = try edit.fields(parsed, .{ .table = selected.table, .id = selected.id }, &storage);
        // Preserve the original literal, including source precision and quoting.
        // Omitted values are read from the parsed record, never UI defaults.
        var scratch: [4095]u8 = undefined;
        var literal: ?[]const u8 = null;
        for (fields) |present| if (std.mem.eql(u8, present.name, field.name)) {
            literal = present.literal;
            break;
        };
        var candidate: Editor = .{ .multiline = false };
        try candidate.buffer.set(literal orelse try displayValue(model, field, &scratch));
        candidate.buffer.selectAll();
        @memcpy(self.id_bytes[0..selected.id.len], selected.id);
        self.id_len = selected.id.len;
        self.document_id = doc.id;
        self.revision = doc.revision;
        self.table = selected.table;
        self.field = field;
        self.mode = .field;
        self.field_page = model.field_page;
        self.editor = candidate;
        self.failure = null;
        self.diagnostic = .{};
        self.active = true;
    }
    pub fn stateAvailable(model: *const inspector.Model, doc: *const work.Document) bool {
        if (!available(model, doc)) return false;
        return (author(model) catch return false).table == .states;
    }
    /// The ID draft reuses the existing field textbox and native hit map. Its
    /// template is bound to the same exact document/revision/record/page.
    pub fn beginState(self: *Model, model: *const inspector.Model, doc: *const work.Document, mode: Mode) !void {
        if (mode == .field or !stateAvailable(model, doc)) return error.SelectStateRecord;
        const selected = try author(model);
        if (selected.id.len > self.id_bytes.len) return error.FieldIdentityTooLarge;
        var candidate: Editor = .{ .multiline = false };
        if (mode == .delete_state) try candidate.buffer.set(selected.id);
        @memcpy(self.id_bytes[0..selected.id.len], selected.id);
        self.id_len = selected.id.len;
        self.document_id = doc.id;
        self.revision = doc.revision;
        self.table = .states;
        self.field = null;
        self.field_page = model.field_page;
        self.mode = mode;
        self.editor = candidate;
        self.failure = null;
        self.diagnostic = .{};
        self.active = true;
    }
    pub fn stateLabel(self: *const Model, model: *const inspector.Model, row: usize, buffer: []u8) ![]const u8 {
        if (row == 0) return std.fmt.bufPrint(buffer, "{s}: {s}", .{ if (self.mode == .new_state) "Copy state" else "Delete state", self.id() });
        const ast = model.parsed.?.sourceAST();
        const index = ast.lookup(.states, self.id()) orelse return error.UnknownRecord;
        const state = ast.tables.states[index];
        const table: schema.Table = if (row == 1) .themes else .selectors;
        const target = if (row == 1) state.theme else state.selector;
        for (ast.authors) |item| if (item.table == table and item.index == target) return std.fmt.bufPrint(buffer, "{s}: {s}", .{ if (row == 1) "Theme" else "Selector", item.id });
        return error.InvalidReference;
    }
    /// Visibility only; clear() independently rechecks current source identity
    /// and the shared parser's optional-reference contract before a transaction.
    pub fn canClear(self: *const Model) bool {
        if (!self.active or self.mode != .field) return false;
        const field = self.field orelse return false;
        const reference = field.reference orelse return false;
        return !field.derived and reference.optional;
    }
    pub fn clear(self: *Model, model: *const inspector.Model, doc: *work.Document, source_capacity: usize) !bool {
        if (!self.current(model, doc)) return error.StaleRevision;
        if (!self.canClear()) return error.NotOptionalReference;
        const changed = edit.clearOptionalReferenceDiagnosed(doc.allocator, doc, self.revision, .{
            .table = self.table,
            .id = self.id(),
        }, self.field.?.name, source_capacity, &self.diagnostic) catch |err| {
            self.failure = err;
            return err;
        };
        self.cancel();
        return changed;
    }
    pub fn apply(self: *Model, model: *const inspector.Model, doc: *work.Document, source_capacity: usize) !bool {
        if (!self.current(model, doc)) return error.StaleRevision;
        const result = switch (self.mode) {
            .new_state => edit.createStateDiagnosed(doc.allocator, doc, self.revision, .{ .table = .states, .id = self.id() }, self.editor.buffer.bytes(), source_capacity, &self.diagnostic),
            .delete_state => edit.deleteStateDiagnosed(doc.allocator, doc, self.revision, .{ .table = .states, .id = self.id() }, source_capacity, &self.diagnostic),
            .field => edit.replaceFieldDiagnosed(doc.allocator, doc, self.revision, .{
                .record = .{ .table = self.table, .id = self.id() },
                .field = self.field.?.name,
                .literal = self.editor.buffer.bytes(),
            }, source_capacity, &self.diagnostic),
        };
        const changed = result catch |err| {
            self.failure = err;
            return err;
        };
        self.cancel();
        return changed;
    }
};
