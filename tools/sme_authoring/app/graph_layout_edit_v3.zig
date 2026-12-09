//! V3 canvas positions are optional author metadata in the real source file.
//! Every change is one authenticated Document replacement. Runtime source,
//! unknown metadata, comments and unrelated original bytes remain untouched.
const std = @import("std");
const project = @import("sme-author-project");
const work = @import("sme-author-workspace");
const edit = @import("sme-author-source-edit");
const edge = @import("sme-author-graph-edge-edit-v3");
const graph = @import("sme-author-graph-source-v3");
const wire = @import("sme-scene-graph-artifact-v3");

pub const metadata_id = "bugu.canvas-layout.v1";
pub const schema = "bugu.sme.canvas-layout/v1";
pub const max_positions = 64;
pub const max_coordinate = 4096;
pub const max_layout_bytes = 16 * 1024;
pub const Position = struct { state: []const u8, x: u16, y: u16 };
pub const Layout = struct { schema: []const u8, positions: []const Position };
pub const Action = Position;
pub const Request = edge.Request;
pub const Diagnostic = edge.Diagnostic;

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn validState(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |c| if (c < 32 or c == 127) return false;
    return true;
}
pub fn validateAction(action: Action) !void {
    if (!validState(action.state)) return error.InvalidAuthorId;
    if (action.x > max_coordinate or action.y > max_coordinate) return error.InvalidCanvasCoordinate;
}
fn fields(value: std.json.Value, expected: []const []const u8) !void {
    if (value != .object) return error.ObjectRequired;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        var found = false;
        for (expected) |key| if (same(key, entry.key_ptr.*)) {
            found = true;
        };
        if (!found) return error.UnknownField;
    }
    for (expected) |key| if (!value.object.contains(key)) return error.MissingField;
}
fn coordinate(value: std.json.Value) !u16 {
    if (value != .number_string or value.number_string.len == 0) return error.InvalidCanvasCoordinate;
    for (value.number_string) |c| if (c < '0' or c > '9') return error.InvalidCanvasCoordinate;
    const n = std.fmt.parseInt(u16, value.number_string, 10) catch return error.InvalidCanvasCoordinate;
    if (n > max_coordinate) return error.InvalidCanvasCoordinate;
    return n;
}
/// Strict known-vendor metadata; other vendor records stay opaque. Historical
/// state IDs remain bounded and are retained so merge/undo cannot erase layout.
pub fn parse(a: std.mem.Allocator, parsed: *const project.Project) !std.json.Parsed(Layout) {
    const bytes = for (parsed.metadata()) |entry| {
        if (same(entry.id, metadata_id)) break entry.value;
    } else "{\"schema\":\"bugu.sme.canvas-layout/v1\",\"positions\":[]}";
    if (bytes.len == 0 or bytes.len > max_layout_bytes) return error.ResourceLimitExceeded;
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .parse_numbers = false });
    defer tree.deinit();
    try fields(tree.value, &.{ "schema", "positions" });
    const version = tree.value.object.get("schema").?;
    if (version != .string or !same(version.string, schema)) return error.UnsupportedCanvasLayout;
    const positions = tree.value.object.get("positions").?;
    if (positions != .array or positions.array.items.len > max_positions) return error.ResourceLimitExceeded;
    for (positions.array.items, 0..) |value, i| {
        try fields(value, &.{ "state", "x", "y" });
        const state = value.object.get("state").?;
        if (state != .string or !validState(state.string)) return error.InvalidAuthorId;
        _ = try coordinate(value.object.get("x").?);
        _ = try coordinate(value.object.get("y").?);
        for (positions.array.items[0..i]) |prior| if (same(prior.object.get("state").?.string, state.string)) return error.DuplicateCanvasPosition;
    }
    return std.json.parseFromSlice(Layout, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .ignore_unknown_fields = false });
}
/// UI projection only. Missing entries mean unpositioned, not an authored zero.
pub fn current(parsed: *const project.Project, layout: Layout, storage: *[8]Position) ![]const Position {
    var count: usize = 0;
    for (layout.positions) |position| if (parsed.sourceAST().lookup(.states, position.state) != null) {
        if (count == storage.len) return error.ResourceLimitExceeded;
        storage[count] = position;
        count += 1;
    };
    return storage[0..count];
}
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
fn isMetadataHeader(line: []const u8) bool {
    const value = trim(visible(line));
    return value.len >= 4 and std.mem.startsWith(u8, value, "[[") and std.mem.endsWith(u8, value, "]]") and same(trim(value[2 .. value.len - 2]), "author_metadata");
}
fn metadataMatches(a: std.mem.Allocator, seed: []const u8, record: []const u8) !bool {
    // Let the sole project parser decode arbitrary supported ID quoting and
    // escapes. The span scanner never implements a second TOML value parser.
    const bytes = try std.mem.concat(a, u8, &.{ seed, record });
    defer a.free(bytes);
    var parsed = try project.parse(a, bytes);
    defer parsed.deinit();
    if (parsed.metadata().len != 1) return error.InvalidAuthorMetadata;
    return same(parsed.metadata()[0].id, metadata_id);
}
fn metadataSpan(a: std.mem.Allocator, parsed: *const project.Project) !?edit.Span {
    var exists = false;
    for (parsed.metadata()) |entry| if (same(entry.id, metadata_id)) {
        exists = true;
    };
    if (!exists) return null;
    var seed = try project.new(a, .{});
    defer seed.deinit();
    const bytes = parsed.originalSource();
    var start: ?usize = null;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (clean.len != 0 and clean[0] == '[') {
            if (start) |begin| if (try metadataMatches(a, seed.compilerSource(), bytes[begin..offset])) return .{ .start = begin, .end = offset };
            start = if (isMetadataHeader(line)) offset else null;
        }
        offset += line.len + @intFromBool(offset + line.len < bytes.len);
    }
    if (start) |begin| if (try metadataMatches(a, seed.compilerSource(), bytes[begin..])) return .{ .start = begin, .end = bytes.len };
    return error.InvalidAuthorMetadata;
}
fn valueSpan(bytes: []const u8, span: edit.Span) !edit.Span {
    var offset = span.start;
    var lines = std.mem.splitScalar(u8, bytes[span.start..span.end], '\n');
    while (lines.next()) |line| {
        const clean = trim(visible(line));
        if (std.mem.indexOfScalar(u8, clean, '=')) |equals| if (same(trim(clean[0..equals]), "value")) {
            const literal = trim(clean[equals + 1 ..]);
            const start = offset + (@intFromPtr(literal.ptr) - @intFromPtr(line.ptr));
            return .{ .start = start, .end = start + literal.len };
        };
        offset += line.len + @intFromBool(offset + line.len < span.end);
    }
    return error.InvalidAuthorMetadata;
}
fn less(_: void, left: Position, right: Position) bool {
    return std.mem.lessThan(u8, left.state, right.state);
}
pub fn candidate(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) ![]u8 {
    return candidateMode(a, supplied, policy, request, action, capacity, diagnostic_out, false);
}
pub fn candidateAuthored(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize) ![]u8 {
    return candidateMode(a, supplied, policy, request, action, capacity, null, true);
}
fn candidateMode(a: std.mem.Allocator, supplied: *const project.Project, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic, comptime authored: bool) ![]u8 {
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    if (!same(&request.expected_source_sha256, &edge.digest(supplied.originalSource()))) return error.StaleGraphSource;
    if (!same(&request.expected_policy_sha256, &edge.digest(policy))) return error.StaleGraphPolicy;
    const selected_policy: ?wire.Policy = if (!authored) try wire.Policy.parseSupported(a, policy) else null;
    try validateAction(action);
    var before = try project.parseDiagnosed(a, supplied.originalSource(), &diagnostic.source);
    defer before.deinit();
    if (authored) {
        const validation = @import("sme-author-authored-scene-validation-v1");
        _ = try validation.source.projectTiming(a, before.sourceAST(), try validation.Policy.parse(a, policy), null);
    } else _ = try graph.profileSupported(before.sourceAST(), selected_policy.?, &diagnostic.graph);
    if (before.sourceAST().lookup(.states, action.state) == null) return error.UnknownRecord;
    var old = try parse(a, &before);
    defer old.deinit();
    var positions: [max_positions]Position = undefined;
    @memcpy(positions[0..old.value.positions.len], old.value.positions);
    var count = old.value.positions.len;
    var found = false;
    for (positions[0..count]) |*position| if (same(position.state, action.state)) {
        if (position.x == action.x and position.y == action.y) return error.UnchangedCanvasPosition;
        position.* = action;
        found = true;
    };
    if (!found) {
        if (count == max_positions) return error.ResourceLimitExceeded;
        positions[count] = action;
        count += 1;
    }
    std.mem.sort(Position, positions[0..count], {}, less);
    const encoded = try std.json.Stringify.valueAlloc(a, Layout{ .schema = schema, .positions = positions[0..count] }, .{});
    defer a.free(encoded);
    if (encoded.len > max_layout_bytes) return error.ResourceLimitExceeded;
    const literal = try edge.quoted(a, encoded);
    defer a.free(literal);
    const original = before.originalSource();
    const span = try metadataSpan(a, &before);
    const newline = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
    const added = if (span == null) try std.fmt.allocPrint(a, "{s}[[author_metadata]]{s}id = \"{s}\"{s}optional = true{s}value = {s}{s}", .{ if (original.len != 0 and original[original.len - 1] != '\n') newline else "", newline, metadata_id, newline, newline, literal, newline }) else null;
    defer if (added) |text| a.free(text);
    var changes = [_]edge.Splice{.{ .span = if (span) |present| try valueSpan(original, present) else .{ .start = original.len, .end = original.len }, .text = added orelse literal }};
    const text = try edge.spliceSource(a, original, &changes, capacity);
    errdefer a.free(text);
    var after = try project.parseDiagnosed(a, text, &diagnostic.source);
    defer after.deinit();
    if (!same(before.compilerSource(), after.compilerSource())) return error.InvalidCanvasSourceChange;
    for (before.metadata()) |entry| {
        if (same(entry.id, metadata_id)) continue;
        const preserved = for (after.metadata()) |other| {
            if (same(entry.id, other.id)) break other.value;
        } else return error.InvalidCanvasSourceChange;
        if (!same(entry.value, preserved)) return error.InvalidCanvasSourceChange;
    }
    if (after.metadata().len != before.metadata().len + @intFromBool(span == null)) return error.InvalidCanvasSourceChange;
    var checked = try parse(a, &after);
    defer checked.deinit();
    if (checked.value.positions.len != count) return error.InvalidCanvasSourceChange;
    for (checked.value.positions, positions[0..count]) |actual, expected| if (!same(actual.state, expected.state) or actual.x != expected.x or actual.y != expected.y) return error.InvalidCanvasSourceChange;
    return text;
}
pub fn apply(a: std.mem.Allocator, doc: *work.Document, revision: u64, policy: []const u8, request: Request, action: Action, capacity: usize, diagnostic_out: ?*Diagnostic) !bool {
    if (doc.revision != revision) return error.StaleRevision;
    var local: Diagnostic = .{};
    const diagnostic = diagnostic_out orelse &local;
    diagnostic.* = .{};
    var parsed = try doc.snapshot(a, &diagnostic.source);
    defer parsed.deinit();
    const text = try candidate(a, &parsed, policy, request, action, @min(capacity, doc.limits.source_bytes), diagnostic);
    defer a.free(text);
    return doc.replace(revision, text);
}
