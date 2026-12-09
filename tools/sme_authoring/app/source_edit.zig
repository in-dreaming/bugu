//! Application-level source edits over a shared parsed document. This is a line
//! splice of the compiler's bounded, single-line source grammar, not a second
//! music schema/parser. Both input and result are parsed by shared core.
const std = @import("std");
const work = @import("sme-author-workspace");
const project = work.document.project;
const compiler = work.document.pipeline.compiler;
const voice_profile = @import("bugu_audio").runtime.virtual_voice;
pub const schema = compiler.schema;
pub const Record = struct { table: schema.Table, id: []const u8 };
pub const Edit = struct { record: Record, field: []const u8, literal: []const u8 };
pub const Span = struct { start: usize, end: usize };
pub const Field = struct { name: []const u8, literal: []const u8, value: Span, line: Span };

fn trim(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r");
}
fn visible(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var escaped = false;
    for (line, 0..) |byte, index| {
        if (quote != 0) {
            if (escaped) escaped = false else if (byte == '\\' and quote == '"') escaped = true else if (byte == quote) quote = 0;
        } else if (byte == '"' or byte == '\'') quote = byte else if (byte == '#') return line[0..index];
    }
    return line;
}
fn header(line: []const u8) ?schema.Table {
    const value = trim(visible(line));
    if (value.len < 5 or !std.mem.startsWith(u8, value, "[[") or !std.mem.endsWith(u8, value, "]]")) return null;
    return std.meta.stringToEnum(schema.Table, trim(value[2 .. value.len - 2]));
}
/// All ranges refer to the exact original source at the caller's revision.
pub fn recordSpan(parsed: *const project.Project, selected: Record) !Span {
    const wanted = parsed.sourceAST().lookup(selected.table, selected.id) orelse return error.UnknownRecord;
    var counts: [schema.table_count]u32 = @splat(0);
    var offset: usize = 0;
    var found: ?usize = null;
    const source = parsed.originalSource();
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (std.mem.startsWith(u8, clean, "[[")) {
            if (found) |start| return .{ .start = start, .end = offset };
            if (header(line)) |table| {
                const i = @intFromEnum(table);
                if (table == selected.table and counts[i] == wanted) found = offset;
                counts[i] += 1;
            }
        }
        offset += line.len + @intFromBool(offset + line.len < source.len);
    }
    return if (found) |start| .{ .start = start, .end = source.len } else error.UnknownRecord;
}
/// Returns only present literals; omitted values retain shared schema defaults.
pub fn fields(parsed: *const project.Project, selected: Record, output: []Field) ![]Field {
    const span = try recordSpan(parsed, selected);
    var count: usize = 0;
    var offset = span.start;
    var lines = std.mem.splitScalar(u8, parsed.originalSource()[span.start..span.end], '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (clean.len != 0 and clean[0] != '[') {
            const eq = std.mem.indexOfScalar(u8, clean, '=') orelse return error.InvalidSource;
            if (count == output.len) return error.FieldCapacity;
            const literal = trim(clean[eq + 1 ..]);
            const start = offset + (@intFromPtr(literal.ptr) - @intFromPtr(line.ptr));
            output[count] = .{ .name = trim(clean[0..eq]), .literal = literal, .value = .{ .start = start, .end = start + literal.len }, .line = .{ .start = offset, .end = offset + line.len } };
            count += 1;
        }
        offset += line.len + @intFromBool(offset + line.len < span.end);
    }
    return output[0..count];
}
/// Field names are admitted by the actual source parser, including special
/// source/id/value fields. Literal line breaks are rejected before splicing so
/// editing one field can never insert a second record or unrelated field.
pub fn replaceField(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, edit: Edit) !bool {
    return replaceFieldDiagnosed(allocator, doc, revision, edit, doc.limits.source_bytes, null);
}
/// Consumer bound is checked before the sole Document transaction. Diagnostics
/// describe candidate source only; rejected edits never change document state.
pub fn replaceFieldDiagnosed(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, edit: Edit, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) !bool {
    if (diagnostic_out) |out| out.* = .{};
    if (doc.revision != revision) return error.StaleRevision;
    if (edit.field.len == 0 or edit.field.len > 128 or edit.literal.len == 0 or edit.literal.len > 4095) return error.InvalidFieldEdit;
    for (edit.field) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidFieldEdit;
    if (std.mem.indexOfAny(u8, edit.literal, "\r\n\x00") != null) return error.InvalidFieldEdit;
    // Reject trailing comments too, to keep the edit value's ownership obvious.
    if (visible(edit.literal).len != edit.literal.len) return error.InvalidFieldEdit;
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    var parsed = try doc.snapshot(allocator, diagnostic);
    defer parsed.deinit();
    const span = try recordSpan(&parsed, edit.record);
    var storage: [128]Field = undefined;
    const present = try fields(&parsed, edit.record, &storage);
    var replacement: Span = .{ .start = span.end, .end = span.end };
    for (present) |field| if (std.mem.eql(u8, field.name, edit.field)) {
        replacement = field.value;
        break;
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    const original = parsed.originalSource();
    try text.appendSlice(allocator, original[0..replacement.start]);
    if (replacement.start == replacement.end and replacement.start != 0 and original[replacement.start - 1] != '\n') try text.append(allocator, '\n');
    if (replacement.start == replacement.end) {
        try text.appendSlice(allocator, edit.field);
        try text.appendSlice(allocator, " = ");
    }
    try text.appendSlice(allocator, edit.literal);
    if (replacement.start == replacement.end) try text.append(allocator, '\n');
    try text.appendSlice(allocator, original[replacement.end..]);
    if (text.items.len > @min(doc.limits.source_bytes, source_capacity)) return error.DocumentTooLarge;
    var checked = try project.parseDiagnosed(allocator, text.items, diagnostic);
    defer checked.deinit();
    return doc.replace(revision, checked.originalSource());
}

/// Explicit removal only for a parser-declared optional reference. An empty
/// replacement literal retains its existing error semantics. This removes the
/// selected assignment line, not a record or any adjacent source bytes.
pub fn clearOptionalReferenceDiagnosed(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, record: Record, field_name: []const u8, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) !bool {
    if (diagnostic_out) |out| out.* = .{};
    if (doc.revision != revision) return error.StaleRevision;
    const reference = (try work.document.pipeline.compiler.referenceTarget(record.table, field_name, null)) orelse return error.NotOptionalReference;
    if (!reference.optional) return error.NotOptionalReference;
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    var parsed = try doc.snapshot(allocator, diagnostic);
    defer parsed.deinit();
    var storage: [128]Field = undefined;
    const present = try fields(&parsed, record, &storage);
    const assignment = for (present) |field| {
        if (std.mem.eql(u8, field.name, field_name)) break field.line;
    } else return false;
    const original = parsed.originalSource();
    const length = original.len - (assignment.end - assignment.start);
    if (length > @min(doc.limits.source_bytes, source_capacity)) return error.DocumentTooLarge;
    const text = try allocator.alloc(u8, length);
    defer allocator.free(text);
    @memcpy(text[0..assignment.start], original[0..assignment.start]);
    @memcpy(text[assignment.start..], original[assignment.end..]);
    var checked = try project.parseDiagnosed(allocator, text, diagnostic);
    defer checked.deinit();
    return doc.replace(revision, checked.originalSource());
}

/// Resolve source identity from the actual parsed table, never a generated name
/// or a numeric reference literal. Omitted required references may have no real
/// target in an incomplete document; creating a state must not invent one.
fn authorId(ast: *const compiler.SourceAST, table: schema.Table, index: u32) ![]const u8 {
    for (ast.authors) |author| if (author.table == table and author.index == index) return author.id;
    return error.InvalidReference;
}
fn appendQuotedId(allocator: std.mem.Allocator, text: *std.ArrayList(u8), id: []const u8) !void {
    try text.append(allocator, '"');
    const hex = "0123456789abcdef";
    for (id) |byte| switch (byte) {
        '"', '\\' => {
            try text.append(allocator, '\\');
            try text.append(allocator, byte);
        },
        0...31, 127 => try text.appendSlice(allocator, &.{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15] }),
        else => try text.append(allocator, byte),
    };
    try text.append(allocator, '"');
}
/// A paired assignment edit, not two independently observable source changes.
/// Expected references bind the operation to both selected authored identities.
pub const LayerSoundSwap = struct {
    layer_a: []const u8,
    layer_b: []const u8,
    expected_sound_a: []const u8,
    expected_sound_b: []const u8,
};

fn checkLayerSoundSwap(ast: *const compiler.SourceAST, swap: LayerSoundSwap) !void {
    const layer_a = ast.lookup(.layers, swap.layer_a) orelse return error.UnknownRecord;
    const layer_b = ast.lookup(.layers, swap.layer_b) orelse return error.UnknownRecord;
    const sound_a = ast.lookup(.sounds, swap.expected_sound_a) orelse return error.UnknownRecord;
    const sound_b = ast.lookup(.sounds, swap.expected_sound_b) orelse return error.UnknownRecord;
    if (layer_a == layer_b or sound_a == sound_b) return error.InvalidLayerSoundSwap;
    if (ast.tables.layers[layer_a].sound != sound_a or ast.tables.layers[layer_b].sound != sound_b) return error.UnexpectedLayerSound;
    var references_a: usize = 0;
    var references_b: usize = 0;
    for (ast.tables.layers) |layer| {
        references_a += @intFromBool(layer.sound == sound_a);
        references_b += @intFromBool(layer.sound == sound_b);
    }
    if (references_a != 1 or references_b != 1) return error.SharedLayerSound;
}

fn layerSoundValue(parsed: *const project.Project, id: []const u8) !Span {
    const record: Record = .{ .table = .layers, .id = id };
    const record_range = try recordSpan(parsed, record);
    var storage: [128]Field = undefined;
    const present = try fields(parsed, record, &storage);
    for (present) |field| {
        if (std.mem.eql(u8, field.name, "sound")) {
            if (field.value.start < record_range.start or field.value.end > record_range.end or field.value.start >= field.value.end) return error.InvalidFieldEdit;
            return field.value;
        }
    }
    // Do not silently materialize an omitted default reference in this helper.
    return error.MissingField;
}

pub fn swapLayerSounds(allocator: std.mem.Allocator, doc: *work.Document, expected_revision: u64, swap: LayerSoundSwap) !bool {
    return swapLayerSoundsDiagnosed(allocator, doc, expected_revision, swap, doc.limits.source_bytes, null);
}

/// The only Document mutation is the final replace. Both replacements come
/// from the same original source/revision, and shared parsing sees only the
/// complete pair. Undo/redo therefore never visits a duplicate-sound half swap.
/// No media, source paths, record identities, gain or profile fields are edited.
pub fn swapLayerSoundsDiagnosed(allocator: std.mem.Allocator, doc: *work.Document, expected_revision: u64, swap: LayerSoundSwap, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) !bool {
    if (diagnostic_out) |out| out.* = .{};
    if (doc.revision != expected_revision) return error.StaleRevision;
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    var parsed = try doc.snapshot(allocator, diagnostic);
    defer parsed.deinit();
    const candidate = try layerSoundSwapCandidate(allocator, &parsed, swap, @min(doc.limits.source_bytes, source_capacity), diagnostic);
    defer allocator.free(candidate);
    return doc.replace(expected_revision, candidate);
}

/// Pure source transformation used both by the actual Document transaction and
/// by bounded plan replay. Caller owns the complete returned source. No Document
/// state/history is installed, and the complete result is shared-parser checked.
pub fn layerSoundSwapCandidate(allocator: std.mem.Allocator, parsed: *const project.Project, swap: LayerSoundSwap, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) ![]u8 {
    if (diagnostic_out) |out| out.* = .{};
    for ([_][]const u8{ swap.layer_a, swap.layer_b, swap.expected_sound_a, swap.expected_sound_b }) |id| {
        if (id.len == 0 or id.len > schema.Limits.id_bytes) return error.InvalidLayerSoundSwap;
    }
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    const ast = parsed.sourceAST();
    try checkLayerSoundSwap(ast, swap);
    const sound_a = ast.lookup(.sounds, swap.expected_sound_a) orelse return error.UnknownRecord;
    const sound_b = ast.lookup(.sounds, swap.expected_sound_b) orelse return error.UnknownRecord;
    var replacement_a: std.ArrayList(u8) = .empty;
    defer replacement_a.deinit(allocator);
    var replacement_b: std.ArrayList(u8) = .empty;
    defer replacement_b.deinit(allocator);
    try appendQuotedId(allocator, &replacement_a, try authorId(ast, .sounds, sound_b));
    try appendQuotedId(allocator, &replacement_b, try authorId(ast, .sounds, sound_a));
    const span_a = try layerSoundValue(parsed, swap.layer_a);
    const span_b = try layerSoundValue(parsed, swap.layer_b);
    const a_first = span_a.start < span_b.start;
    const first = if (a_first) span_a else span_b;
    const second = if (a_first) span_b else span_a;
    if (first.end > second.start) return error.InvalidFieldEdit;
    const first_literal = if (a_first) replacement_a.items else replacement_b.items;
    const second_literal = if (a_first) replacement_b.items else replacement_a.items;
    const original = parsed.originalSource();
    const kept = original.len - (first.end - first.start) - (second.end - second.start);
    const capacity = source_capacity;
    if (kept > capacity or first_literal.len > capacity - kept or second_literal.len > capacity - kept - first_literal.len) return error.DocumentTooLarge;
    const text = try allocator.alloc(u8, kept + first_literal.len + second_literal.len);
    errdefer allocator.free(text);
    var offset: usize = 0;
    for ([_][]const u8{ original[0..first.start], first_literal, original[first.end..second.start], second_literal, original[second.end..] }) |part| {
        @memcpy(text[offset..][0..part.len], part);
        offset += part.len;
    }
    var checked = try project.parseDiagnosed(allocator, text, diagnostic);
    defer checked.deinit();
    // Resolve again by authored IDs: do not assume candidate table indices or
    // source record order remained authoritative merely because parsing passed.
    try checkLayerSoundSwap(checked.sourceAST(), .{
        .layer_a = swap.layer_a,
        .layer_b = swap.layer_b,
        .expected_sound_a = swap.expected_sound_b,
        .expected_sound_b = swap.expected_sound_a,
    });
    return text;
}

/// Clone only a selected authored state, with an explicit user-entered ID. The
/// original source stays byte-for-byte intact; copied literals retain precision
/// and all other fields. The shared parser admits the new ID and whole result.
pub fn createStateDiagnosed(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, template: Record, new_id: []const u8, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) !bool {
    if (diagnostic_out) |out| out.* = .{};
    if (doc.revision != revision) return error.StaleRevision;
    if (template.table != .states) return error.NotStateRecord;
    if (new_id.len == 0 or new_id.len > schema.Limits.id_bytes) return error.InvalidStateId;
    // This consumer is a single-line visible ID control. Grammar and UTF-8
    // admission remain with the parser; control characters are not UI labels.
    for (new_id) |byte| if (byte < 32 or byte == 127) return error.InvalidStateId;
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    var parsed = try doc.snapshot(allocator, diagnostic);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const index = ast.lookup(.states, template.id) orelse return error.UnknownRecord;
    const state = ast.tables.states[index];
    const theme_id = try authorId(ast, .themes, state.theme);
    const selector_id = try authorId(ast, .selectors, state.selector);
    const span = try recordSpan(&parsed, template);
    var storage: [128]Field = undefined;
    const present = try fields(&parsed, template, &storage);
    var id_value: ?Span = null;
    var theme_present = false;
    var selector_present = false;
    for (present) |field| {
        if (std.mem.eql(u8, field.name, "id")) id_value = field.value;
        if (std.mem.eql(u8, field.name, "theme")) theme_present = true;
        if (std.mem.eql(u8, field.name, "selector")) selector_present = true;
    }
    const replacement = id_value orelse return error.MissingField;
    const original = parsed.originalSource();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, original);
    if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(allocator, '\n');
    try text.appendSlice(allocator, original[span.start..replacement.start]);
    try appendQuotedId(allocator, &text, new_id);
    try text.appendSlice(allocator, original[replacement.end..span.end]);
    if (text.items[text.items.len - 1] != '\n') try text.append(allocator, '\n');
    // Materialize only omitted required references, using their resolved IDs.
    if (!theme_present) {
        try text.appendSlice(allocator, "theme = ");
        try appendQuotedId(allocator, &text, theme_id);
        try text.append(allocator, '\n');
    }
    if (!selector_present) {
        try text.appendSlice(allocator, "selector = ");
        try appendQuotedId(allocator, &text, selector_id);
        try text.append(allocator, '\n');
    }
    if (text.items.len > @min(doc.limits.source_bytes, source_capacity)) return error.DocumentTooLarge;
    var checked = try project.parseDiagnosed(allocator, text.items, diagnostic);
    defer checked.deinit();
    return doc.replace(revision, checked.originalSource());
}
/// Check resolved values, including omitted fields whose shared-schema default
/// is a state index. Instruction references use their actual parsed opcode;
/// non-reference opcodes are explicitly classified by compiler metadata.
fn hasStateReference(ast: *const compiler.SourceAST, index: u32) !bool {
    @setEvalBranchQuota(100_000);
    inline for (std.meta.fields(schema.Tables), 0..) |table_field, table_index| {
        const table: schema.Table = @enumFromInt(table_index);
        const T = schema.Record(table);
        if (comptime @typeInfo(T) == .@"struct") {
            inline for (std.meta.fields(T)) |field| {
                if (comptime field.type == u32) {
                    if (comptime table == .instructions and std.mem.eql(u8, field.name, "reference")) {
                        for (@field(ast.tables, table_field.name)) |value| {
                            const reference = compiler.referenceTarget(table, field.name, value.op) catch |err| switch (err) {
                                error.InvalidFieldType => null,
                                else => return err,
                            };
                            if (reference) |ref| if (ref.table == .states and @field(value, field.name) == index) return true;
                        }
                    } else {
                        const reference = try compiler.referenceTarget(table, field.name, null);
                        if (reference) |ref| if (ref.table == .states) {
                            for (@field(ast.tables, table_field.name)) |value| if (@field(value, field.name) == index) return true;
                        };
                    }
                }
            }
        }
    }
    return false;
}
/// No cascading changes: initial or referenced states cannot be removed. The
/// remaining named source references are reparsed, so later states reindex
/// without changing which authored state any surviving reference identifies.
pub fn deleteStateDiagnosed(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, record: Record, source_capacity: usize, diagnostic_out: ?*project.ProjectDiagnostic) !bool {
    if (diagnostic_out) |out| out.* = .{};
    if (doc.revision != revision) return error.StaleRevision;
    if (record.table != .states) return error.NotStateRecord;
    var local_diagnostic: project.ProjectDiagnostic = .{};
    const diagnostic = diagnostic_out orelse &local_diagnostic;
    var parsed = try doc.snapshot(allocator, diagnostic);
    defer parsed.deinit();
    const ast = parsed.sourceAST();
    const index = ast.lookup(.states, record.id) orelse return error.UnknownRecord;
    if (ast.metadata.initial_state == index) return error.InitialState;
    if (try hasStateReference(ast, index)) return error.ReferencedState;
    const span = try recordSpan(&parsed, record);
    const original = parsed.originalSource();
    const length = original.len - (span.end - span.start);
    if (length > @min(doc.limits.source_bytes, source_capacity)) return error.DocumentTooLarge;
    const text = try allocator.alloc(u8, length);
    defer allocator.free(text);
    @memcpy(text[0..span.start], original[0..span.start]);
    @memcpy(text[span.start..], original[span.end..]);
    var checked = try project.parseDiagnosed(allocator, text, diagnostic);
    defer checked.deinit();
    return doc.replace(revision, checked.originalSource());
}

/// Bounded web gain transaction. Identity and old value are optimistic guards;
/// shared parsing owns the field semantics and the sole replace owns history.
pub const LayerGain = struct { layer: []const u8, expected_gain_db: f32, gain_db: i8 };
pub fn layerGainCandidate(allocator: std.mem.Allocator, parsed: *const project.Project, gain: LayerGain, capacity: usize) ![]u8 {
    if (gain.gain_db < -60 or gain.gain_db > 0 or !std.math.isFinite(gain.expected_gain_db)) return error.InvalidLayerGain;
    const index = parsed.sourceAST().lookup(.layers, gain.layer) orelse return error.UnknownRecord;
    if (parsed.sourceAST().tables.layers[index].gain_db != gain.expected_gain_db) return error.UnexpectedLayerGain;
    if (gain.expected_gain_db == @as(f32, @floatFromInt(gain.gain_db))) return error.NoEditApplied;
    const record: Record = .{ .table = .layers, .id = gain.layer };
    const span = try recordSpan(parsed, record);
    var storage: [128]Field = undefined;
    var replacement: Span = .{ .start = span.end, .end = span.end };
    for (try fields(parsed, record, &storage)) |field| if (std.mem.eql(u8, field.name, "gain_db")) {
        replacement = field.value;
        break;
    };
    const original = parsed.originalSource();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, original[0..replacement.start]);
    if (replacement.start == replacement.end) {
        if (replacement.start != 0 and original[replacement.start - 1] != '\n') try text.append(allocator, '\n');
        try text.appendSlice(allocator, "gain_db = ");
    }
    var number: [8]u8 = undefined;
    try text.appendSlice(allocator, try std.fmt.bufPrint(&number, "{d}", .{gain.gain_db}));
    if (replacement.start == replacement.end) try text.append(allocator, '\n');
    try text.appendSlice(allocator, original[replacement.end..]);
    if (text.items.len > capacity) return error.DocumentTooLarge;
    var checked = try project.parse(allocator, text.items);
    defer checked.deinit();
    return allocator.dupe(u8, checked.originalSource());
}
pub fn setLayerGain(allocator: std.mem.Allocator, doc: *work.Document, revision: u64, gain: LayerGain) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var diagnostic: project.ProjectDiagnostic = .{};
    var parsed = try doc.snapshot(allocator, &diagnostic);
    defer parsed.deinit();
    const candidate = try layerGainCandidate(allocator, &parsed, gain, doc.limits.source_bytes);
    defer allocator.free(candidate);
    return doc.replace(revision, candidate);
}

/// Exchange complete authored tracks across two existing segment slots. This
/// retains the bounded topology; it is not a sound replacement or track-count edit.
pub const LayerExchange = struct {
    layer_a: []const u8,
    layer_b: []const u8,
    expected_segment_a: []const u8,
    expected_segment_b: []const u8,
};
fn segmentField(parsed: *const project.Project, id: []const u8) !Span {
    var storage: [128]Field = undefined;
    for (try fields(parsed, .{ .table = .layers, .id = id }, &storage)) |field| {
        if (std.mem.eql(u8, field.name, "segment")) return field.value;
    }
    return error.MissingField;
}
fn exchangedRecord(allocator: std.mem.Allocator, parsed: *const project.Project, id: []const u8, segment: []const u8) ![]u8 {
    const span = try recordSpan(parsed, .{ .table = .layers, .id = id });
    const value = try segmentField(parsed, id);
    if (value.start < span.start or value.end > span.end) return error.InvalidFieldEdit;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    const original = parsed.originalSource();
    try text.appendSlice(allocator, original[span.start..value.start]);
    try appendQuotedId(allocator, &text, segment);
    try text.appendSlice(allocator, original[value.end..span.end]);
    // A final record without a newline cannot be inserted before another record.
    if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(allocator, '\n');
    return text.toOwnedSlice(allocator);
}
pub fn layerExchangeCandidate(allocator: std.mem.Allocator, parsed: *const project.Project, exchange: LayerExchange, source_capacity: usize) ![]u8 {
    for ([_][]const u8{ exchange.layer_a, exchange.layer_b, exchange.expected_segment_a, exchange.expected_segment_b }) |id| {
        if (id.len == 0 or id.len > schema.Limits.id_bytes) return error.InvalidLayerExchange;
    }
    const ast = parsed.sourceAST();
    const ai = ast.lookup(.layers, exchange.layer_a) orelse return error.UnknownRecord;
    const bi = ast.lookup(.layers, exchange.layer_b) orelse return error.UnknownRecord;
    const sa = ast.lookup(.segments, exchange.expected_segment_a) orelse return error.UnknownRecord;
    const sb = ast.lookup(.segments, exchange.expected_segment_b) orelse return error.UnknownRecord;
    if (ai == bi or sa == sb) return error.InvalidLayerExchange;
    if (ast.tables.layers[ai].segment != sa or ast.tables.layers[bi].segment != sb) return error.UnexpectedLayerSegment;
    // Ranges must actually own the selected records, not merely match an ID.
    for ([_]struct { index: u32, segment: u32 }{ .{ .index = ai, .segment = sa }, .{ .index = bi, .segment = sb } }) |item| {
        const range = ast.tables.segments[item.segment].layers;
        if (item.index < range.first or item.index - range.first >= range.count) return error.InvalidLayerExchange;
    }
    const span_a = try recordSpan(parsed, .{ .table = .layers, .id = exchange.layer_a });
    const span_b = try recordSpan(parsed, .{ .table = .layers, .id = exchange.layer_b });
    const record_a = try exchangedRecord(allocator, parsed, exchange.layer_a, exchange.expected_segment_b);
    defer allocator.free(record_a);
    const record_b = try exchangedRecord(allocator, parsed, exchange.layer_b, exchange.expected_segment_a);
    defer allocator.free(record_b);
    const first = if (span_a.start < span_b.start) span_a else span_b;
    const second = if (span_a.start < span_b.start) span_b else span_a;
    const first_text = if (span_a.start < span_b.start) record_b else record_a;
    const second_text = if (span_a.start < span_b.start) record_a else record_b;
    if (first.end > second.start) return error.InvalidFieldEdit;
    const original = parsed.originalSource();
    const kept = original.len - (first.end - first.start) - (second.end - second.start);
    if (kept > source_capacity or first_text.len > source_capacity - kept or second_text.len > source_capacity - kept - first_text.len) return error.DocumentTooLarge;
    const text = try std.mem.concat(allocator, u8, &.{ original[0..first.start], first_text, original[first.end..second.start], second_text, original[second.end..] });
    errdefer allocator.free(text);
    var checked = try project.parse(allocator, text);
    defer checked.deinit();
    const after = checked.sourceAST();
    // Prove identities changed slots and every Layer field except membership
    // stayed with its original identity. String-pool name offsets are reparsed.
    if (after.lookup(.layers, exchange.layer_a) != bi or after.lookup(.layers, exchange.layer_b) != ai) return error.InvalidLayerExchange;
    for ([_]struct { old: u32, new: u32, segment: u32 }{ .{ .old = ai, .new = bi, .segment = sb }, .{ .old = bi, .new = ai, .segment = sa } }) |item| {
        var expected = ast.tables.layers[item.old];
        const actual = after.tables.layers[item.new];
        expected.segment = item.segment;
        expected.key.name = actual.key.name;
        if (!std.meta.eql(expected, actual)) return error.InvalidLayerExchange;
    }
    return text;
}
pub fn exchangeLayers(allocator: std.mem.Allocator, doc: *work.Document, expected_revision: u64, exchange: LayerExchange) !bool {
    if (doc.revision != expected_revision) return error.StaleRevision;
    var diagnostic: project.ProjectDiagnostic = .{};
    var parsed = try doc.snapshot(allocator, &diagnostic);
    defer parsed.deinit();
    const candidate = try layerExchangeCandidate(allocator, &parsed, exchange, doc.limits.source_bytes);
    defer allocator.free(candidate);
    return doc.replace(expected_revision, candidate);
}

fn hasLayerReference(ast: *const compiler.SourceAST, index: u32) !bool {
    @setEvalBranchQuota(100_000);
    inline for (std.meta.fields(schema.Tables), 0..) |table_field, table_index| {
        const table: schema.Table = @enumFromInt(table_index);
        const T = schema.Record(table);
        if (comptime @typeInfo(T) == .@"struct") {
            inline for (std.meta.fields(T)) |field| {
                if (comptime field.type == u32) {
                    if (comptime table == .instructions and std.mem.eql(u8, field.name, "reference")) {
                        for (@field(ast.tables, table_field.name)) |value| {
                            const reference = compiler.referenceTarget(table, field.name, value.op) catch |err| switch (err) {
                                error.InvalidFieldType => null,
                                else => return err,
                            };
                            if (reference) |ref| if (ref.table == .layers and @field(value, field.name) == index) return true;
                        }
                    } else {
                        const reference = try compiler.referenceTarget(table, field.name, null);
                        if (reference) |ref| if (ref.table == .layers) {
                            for (@field(ast.tables, table_field.name)) |value| if (@field(value, field.name) == index) return true;
                        };
                    }
                }
            }
        }
    }
    return false;
}

pub const TrackRemove = struct { layer: []const u8, expected_segment: []const u8, expected_sound: []const u8 };
pub const TrackAdd = struct { segment: []const u8, layer: []const u8, sound: []const u8, expected_layer_count: u32 };
/// Explicit bounded source shape, not permission to run the old fixed profile.
pub fn boundedTrackShape(ast: *const compiler.SourceAST) !void {
    const t = ast.tables;
    if (t.segments.len != 4 or t.sounds.len != 16 or t.layers.len < 4 or t.layers.len > 16) return error.UnsupportedSceneEditProfile;
    var cursor: usize = 0;
    var sounds: [16]bool = @splat(false);
    for (t.segments, 0..) |segment, i| {
        if (segment.layers.first != cursor or segment.layers.count < 1 or segment.layers.count > 4 or segment.layers.count > t.layers.len - cursor) return error.UnsupportedSceneEditProfile;
        for (t.layers[cursor..][0..segment.layers.count]) |layer| {
            if (layer.segment != i or layer.sound >= 16 or sounds[layer.sound]) return error.UnsupportedSceneEditProfile;
            sounds[layer.sound] = true;
        }
        cursor += segment.layers.count;
    }
    if (cursor != t.layers.len) return error.UnsupportedSceneEditProfile;
}
// Platform identity binds the interned name index as well as actual budgets.
// Structural source edits change that index. Rebind only this derived hash,
// after verifying the old binding and every other platform field unchanged.
fn rebindTrackPlatforms(a: std.mem.Allocator, original: *const project.Project, candidate: *const project.Project, capacity: usize) ![]u8 {
    const before = original.sourceAST().tables.platforms;
    const after = candidate.sourceAST().tables.platforms;
    if (before.len == 0 or before.len != after.len) return error.InvalidPlatformProfile;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const source = candidate.originalSource();
    var at: usize = 0;
    for (before, after, 0..) |old, next, i| {
        if (!std.mem.eql(u8, &old.profile_hash, &voice_profile.platformHash(old))) return error.InvalidPlatformProfile;
        var comparable = next;
        comparable.key.name = old.key.name;
        if (!std.meta.eql(old, comparable)) return error.InvalidPlatformProfile;
        var buffer: [128]Field = undefined;
        const id = try authorId(candidate.sourceAST(), .platforms, @intCast(i));
        const present = try fields(candidate, .{ .table = .platforms, .id = id }, &buffer);
        const span = for (present) |field| {
            if (std.mem.eql(u8, field.name, "profile_hash")) break field.value;
        } else return error.InvalidPlatformProfile;
        if (span.start < at or span.end > source.len) return error.InvalidPlatformProfile;
        const hex = std.fmt.bytesToHex(voice_profile.platformHash(next), .lower);
        try out.appendSlice(a, source[at..span.start]);
        try out.append(a, '"');
        try out.appendSlice(a, &hex);
        try out.append(a, '"');
        at = span.end;
        if (out.items.len > capacity) return error.DocumentTooLarge;
    }
    try out.appendSlice(a, source[at..]);
    if (out.items.len > capacity) return error.DocumentTooLarge;
    var rebound = try project.parse(a, out.items);
    defer rebound.deinit();
    const final = rebound.sourceAST().tables.platforms;
    if (final.len != after.len) return error.InvalidPlatformProfile;
    for (after, final) |next, actual| {
        var expected = next;
        expected.profile_hash = voice_profile.platformHash(next);
        if (!std.meta.eql(expected, actual)) return error.InvalidPlatformProfile;
    }
    try boundedTrackShape(rebound.sourceAST());
    return out.toOwnedSlice(a);
}
const TrackSplice = struct { span: Span, text: []const u8 };
fn trackSplices(a: std.mem.Allocator, parsed: *const project.Project, change: TrackSplice, segment_index: u32, adding: bool, capacity: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const own = arena.allocator();
    var splices: [5]TrackSplice = undefined;
    splices[0] = change;
    const ast = parsed.sourceAST();
    var cursor: u32 = 0;
    for (ast.tables.segments, 0..) |segment, i| {
        var fields_buffer: [128]Field = undefined;
        const segment_id = try authorId(ast, .segments, @intCast(i));
        const present = try fields(parsed, .{ .table = .segments, .id = segment_id }, &fields_buffer);
        const value = for (present) |field| {
            if (std.mem.eql(u8, field.name, "layers")) break field.value;
        } else return error.MissingField;
        const count = if (i != segment_index) segment.layers.count else if (adding) segment.layers.count + 1 else segment.layers.count - 1;
        splices[i + 1] = .{ .span = value, .text = try std.fmt.allocPrint(own, "{{first={d},count={d}}}", .{ cursor, count }) };
        cursor += count;
    }
    std.mem.sort(TrackSplice, &splices, {}, struct {
        fn less(_: void, lhs: TrackSplice, rhs: TrackSplice) bool {
            return lhs.span.start < rhs.span.start;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const original = parsed.originalSource();
    var at: usize = 0;
    for (splices) |splice| {
        if (splice.span.start < at or splice.span.end < splice.span.start or splice.span.end > original.len) return error.InvalidFieldEdit;
        try out.appendSlice(a, original[at..splice.span.start]);
        try out.appendSlice(a, splice.text);
        if (out.items.len > capacity) return error.DocumentTooLarge;
        at = splice.span.end;
    }
    try out.appendSlice(a, original[at..]);
    if (out.items.len > capacity) return error.DocumentTooLarge;
    var checked = try project.parse(a, out.items);
    defer checked.deinit();
    try boundedTrackShape(checked.sourceAST());
    return rebindTrackPlatforms(a, parsed, &checked, capacity);
}
pub fn removeTrackCandidate(a: std.mem.Allocator, parsed: *const project.Project, op: TrackRemove, capacity: usize) ![]u8 {
    const ast = parsed.sourceAST();
    try boundedTrackShape(ast);
    const layer = ast.lookup(.layers, op.layer) orelse return error.UnknownRecord;
    const segment = ast.lookup(.segments, op.expected_segment) orelse return error.UnknownRecord;
    const sound = ast.lookup(.sounds, op.expected_sound) orelse return error.UnknownRecord;
    if (ast.tables.layers[layer].segment != segment or ast.tables.layers[layer].sound != sound) return error.UnexpectedTrackMembership;
    if (ast.tables.segments[segment].layers.count <= 1) return error.LastSceneTrack;
    if (try hasLayerReference(ast, layer)) return error.ReferencedLayer;
    return trackSplices(a, parsed, .{ .span = try recordSpan(parsed, .{ .table = .layers, .id = op.layer }), .text = "" }, segment, false, capacity);
}
pub fn addTrackCandidate(a: std.mem.Allocator, parsed: *const project.Project, op: TrackAdd, capacity: usize) ![]u8 {
    const ast = parsed.sourceAST();
    try boundedTrackShape(ast);
    if (op.layer.len == 0 or op.layer.len > schema.Limits.id_bytes or !std.unicode.utf8ValidateSlice(op.layer)) return error.InvalidTrackIdentity;
    for (op.layer) |c| if (c < 32 or c == 127) return error.InvalidTrackIdentity;
    if (ast.lookup(.layers, op.layer) != null) return error.DuplicateRecord;
    const segment = ast.lookup(.segments, op.segment) orelse return error.UnknownRecord;
    const sound = ast.lookup(.sounds, op.sound) orelse return error.UnknownRecord;
    const range = ast.tables.segments[segment].layers;
    if (range.count != op.expected_layer_count) return error.UnexpectedTrackCount;
    if (range.count >= 4) return error.SceneTrackLimit;
    for (ast.tables.layers) |layer| if (layer.sound == sound) return error.SoundAlreadyAssigned;
    const last_id = try authorId(ast, .layers, range.first + range.count - 1);
    const insertion = (try recordSpan(parsed, .{ .table = .layers, .id = last_id })).end;
    const bus = try authorId(ast, .buses, ast.tables.layers[range.first].bus);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "\n[[layers]]\nid=");
    try appendQuotedId(a, &text, op.layer);
    try text.appendSlice(a, "\nsegment=");
    try appendQuotedId(a, &text, op.segment);
    try text.appendSlice(a, "\nsound=");
    try appendQuotedId(a, &text, op.sound);
    try text.appendSlice(a, "\nbus=");
    try appendQuotedId(a, &text, bus);
    try text.appendSlice(a, "\ngain_db=0\nrequired=true\n\n");
    return trackSplices(a, parsed, .{ .span = .{ .start = insertion, .end = insertion }, .text = text.items }, segment, true, capacity);
}
pub fn removeTrack(a: std.mem.Allocator, doc: *work.Document, revision: u64, op: TrackRemove) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var diagnostic: project.ProjectDiagnostic = .{};
    var parsed = try doc.snapshot(a, &diagnostic);
    defer parsed.deinit();
    const candidate = try removeTrackCandidate(a, &parsed, op, doc.limits.source_bytes);
    defer a.free(candidate);
    return doc.replace(revision, candidate);
}
pub fn addTrack(a: std.mem.Allocator, doc: *work.Document, revision: u64, op: TrackAdd) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var diagnostic: project.ProjectDiagnostic = .{};
    var parsed = try doc.snapshot(a, &diagnostic);
    defer parsed.deinit();
    const candidate = try addTrackCandidate(a, &parsed, op, doc.limits.source_bytes);
    defer a.free(candidate);
    return doc.replace(revision, candidate);
}

/// Locate a compiler metadata literal before the first record header. Uses the
/// same bounded lexical span rules as record fields; values belong to the parser.
pub fn metadataFieldSpan(parsed: *const project.Project, name: []const u8) !Span {
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, parsed.originalSource(), '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (clean.len != 0 and clean[0] == '[') break;
        if (std.mem.indexOfScalar(u8, clean, '=')) |eq| {
            if (std.mem.eql(u8, trim(clean[0..eq]), name)) {
                const literal = trim(clean[eq + 1 ..]);
                const start = offset + (@intFromPtr(literal.ptr) - @intFromPtr(line.ptr));
                return .{ .start = start, .end = start + literal.len };
            }
        }
        offset += line.len + @intFromBool(offset + line.len < parsed.originalSource().len);
    }
    return error.MissingMetadataField;
}
