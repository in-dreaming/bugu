//! TASK-017-A: bounded, immutable authoring source documents.
//!
//! Runtime fields are accepted ONLY by the existing compiler.parse / SourceAST.
//! This layer retains source literals, normalizes layout, adds optional text
//! metadata and enforces the project-relative filesystem boundary. It neither
//! creates a second music model nor validates/builds a runtime bank.
//!
//! Extension: [[author_metadata]] with id, optional=true and string
//! value. IDs and values use the existing parser's strings-record grammar.
//! Unknown IDs are preserved; unknown fields and mandatory metadata are errors.
//! Structured vendor metadata can be encoded inside value (for example JSON).
//!
//! Documents are immutable. Edit source text and parse a replacement document;
//! never mutate its implementation storage or SourceAST. Serialization preserves
//! source literals/default omissions and array-table order, which can encode
//! positional ranges. Canonical serialization drops comments; originalSource()
//! and writeOriginal() retain the exact input for text-editor round trips.
const std = @import("std");
const builtin = @import("builtin");
const file_compat = @import("sme-native-file-compat");
const compiler = @import("sme-compiler");

pub const source_schema = compiler.source_schema;
pub const source_byte_limit = compiler.source_byte_limit;
pub const metadata_byte_limit = 64 * 1024;
pub const metadata_record_limit = 256;
pub const manifest_name = "project.toml";
pub const recovery_directory = ".sme-recovery";

pub const Error = compiler.CompileError || error{
    InvalidProjectPath,
    NonCanonicalAssetPath,
    InvalidAuthorMetadata,
    RequiredAuthorMetadata,
    MissingProject,
    MissingProjectDirectory,
    MissingSourceFile,
    UnsafeProjectEntry,
};
/// Owned failure context shared by CLI and future authoring consumers. No raw
/// source/asset/metadata strings survive in a diagnostic.
pub const ProjectDiagnostic = struct {
    context: compiler.ParseDiagnostic = .{},
    author_metadata: bool = false,
    file_manifest: bool = false,
    synthetic: bool = false,
};
const LineMap = struct {
    offset: usize,
    line: usize,
    column: usize,
    // Rewritten metadata values promise their real key, not synthetic bytes.
    key_only: bool = false,
};
fn at(diagnostic: ?*ProjectDiagnostic, anchor: LineMap, kind: compiler.LocationKind, name: ?[]const u8, metadata_index: ?usize) void {
    if (diagnostic) |d| {
        d.* = .{ .file_manifest = true, .author_metadata = metadata_index != null };
        d.context = .{ .offset = anchor.offset, .line = anchor.line, .column = anchor.column, .location_kind = kind, .record_index = if (metadata_index) |i| @intCast(i) else null };
        d.context.setField(name);
    }
}
fn document(diagnostic: ?*ProjectDiagnostic) void {
    at(diagnostic, .{ .offset = 0, .line = 1, .column = 1 }, .document, null, null);
}
fn sourceContext(diagnostic: ?*ProjectDiagnostic, ast: *const compiler.SourceAST, source: compiler.SoundSource) void {
    const sound = source.sound;
    if (diagnostic) |d| {
        d.* = .{ .file_manifest = true };
        d.context.table = .sounds;
        d.context.record_index = sound;
        d.context.object_id = ast.tables.sounds[sound].key.id;
        d.context.setField("source");
    }
}
fn mappedParse(allocator: std.mem.Allocator, text: []const u8, maps: []const ?LineMap, metadata: bool, diagnostic: ?*ProjectDiagnostic) compiler.CompileError!compiler.SourceAST {
    const d = diagnostic orelse return compiler.parse(allocator, text);
    var context: compiler.ParseDiagnostic = .{};
    return compiler.parseDiagnosed(allocator, text, &context) catch |err| {
        d.* = .{ .context = context, .file_manifest = true };
        if (context.location_kind == .document and !metadata) {
            d.context.offset = 0;
            d.context.line = 1;
            d.context.column = 1;
            return err;
        }
        if (context.line) |line| {
            if (line > 0 and line <= maps.len) {
                if (maps[line - 1]) |original| {
                    const relative_column = if (original.key_only) 0 else context.column.? - 1;
                    d.context.offset = original.offset + relative_column;
                    d.context.line = original.line;
                    d.context.column = original.column + relative_column;
                    if (metadata and context.table == .strings) {
                        d.author_metadata = true;
                        d.context.table = null;
                        d.context.object_id = null;
                    }
                    return err;
                }
            }
        }
        // Compiler-generated metadata roots/tail are not user source. In
        // particular their IDs and line numbers must never escape this seam.
        d.* = .{ .synthetic = metadata };
        return err;
    };
}
pub const AssetDirectory = enum { audio, markers, profiles };
pub const AuthorMetadata = struct { id: []const u8, value: []const u8 };
pub const NewOptions = struct {
    initial_state: []const u8 = "initial",
    profile: []const u8 = "base",
    profiles_directory: bool = false,
};
pub const WriteMode = enum { create_new, replace_existing };

pub const Project = struct {
    // Implementation storage. Consumers access the read-only methods below.
    arena: std.heap.ArenaAllocator,
    ast: compiler.SourceAST,
    runtime_source: []const u8,
    source: []const u8,
    original_source: []const u8,
    author_metadata: []const AuthorMetadata,

    pub fn deinit(self: *Project) void {
        self.ast.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn sourceAST(self: *const Project) *const compiler.SourceAST {
        return &self.ast;
    }
    /// Compiler-ready source with no author-only metadata extension.
    pub fn compilerSource(self: *const Project) []const u8 {
        return self.runtime_source;
    }
    /// Stable LF formatting; borrowed until deinit. No implicit filesystem I/O.
    pub fn canonicalSource(self: *const Project) []const u8 {
        return self.source;
    }
    /// Exact owned parse/read input, including comments and original line
    /// endings. Borrowed until deinit. This does not change canonical write().
    pub fn originalSource(self: *const Project) []const u8 {
        return self.original_source;
    }
    pub fn metadata(self: *const Project) []const AuthorMetadata {
        return self.author_metadata;
    }

    /// Saves only project.toml. Layout and every referenced source must already
    /// exist. Atomic replacement never follows an existing manifest symlink.
    /// This is an atomic file save, not a multi-file transaction or migration.
    pub fn write(self: *const Project, io: std.Io, root: std.Io.Dir, mode: WriteMode) !void {
        try verifyLayout(io, root);
        try verifySources(io, root, &self.ast);
        try writeAtomic(io, root, manifest_name, self.source, mode);
    }

    /// Text-editor save: preserve the exact original bytes. Reparse the bytes
    /// actually written with the sole shared parser, rather than trusting that
    /// a caller left the exposed AST/storage unchanged. Existing canonical
    /// write() and CLI behavior are unaffected. No new source grammar exists.
    pub fn writeOriginal(self: *const Project, io: std.Io, root: std.Io.Dir, mode: WriteMode) !void {
        var checked = try parse(self.arena.child_allocator, self.original_source);
        defer checked.deinit();
        try verifyLayout(io, root);
        try verifySources(io, root, checked.sourceAST());
        try writeAtomic(io, root, manifest_name, checked.originalSource(), mode);
    }
};

const metadata_root =
    \\schema = "bugu.music.source/v1"
    \\generation = 1
    \\initial_state = "metadata-state"
    \\profile = "metadata-profile"
    \\
;
const metadata_tail =
    \\[[states]]
    \\id = "metadata-state"
    \\[[platforms]]
    \\id = "metadata-profile"
    \\
;

/// Parse typed source without reading assets. All runtime syntax, field types,
/// duplicates and references are delegated to the unchanged compiler parser.
/// File existence is deliberately checked by read/write, not by this function.
pub fn parse(allocator: std.mem.Allocator, input: []const u8) Error!Project {
    return parseImpl(allocator, input, null);
}
pub fn parseDiagnosed(allocator: std.mem.Allocator, input: []const u8, diagnostic: *ProjectDiagnostic) Error!Project {
    diagnostic.* = .{};
    const result = try parseImpl(allocator, input, diagnostic);
    diagnostic.* = .{};
    return result;
}
fn parseImpl(allocator: std.mem.Allocator, input: []const u8, diagnostic: ?*ProjectDiagnostic) Error!Project {
    document(diagnostic);
    if (input.len > source_byte_limit) return error.ResourceLimitExceeded;
    if (!std.unicode.utf8ValidateSlice(input) or std.mem.indexOfScalar(u8, input, 0) != null) return error.InvalidUtf8;
    // Do not discard invalid bytes just because they occur in a comment.
    for (input, 0..) |c, i| {
        if (c < 0x20 and c != '\n' and c != '\r' and c != '\t' or c == 0x7f or c == '\r' and (i + 1 == input.len or input[i + 1] != '\n')) {
            at(diagnostic, .{ .offset = i, .line = 1 + std.mem.count(u8, input[0..i], "\n"), .column = i - (if (std.mem.lastIndexOfScalar(u8, input[0..i], '\n')) |nl| nl + 1 else 0) + 1 }, .token, null, null);
            return error.InvalidSource;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var runtime: std.ArrayList(u8) = .empty;
    var meta_source: std.ArrayList(u8) = .empty;
    var runtime_map: std.ArrayList(?LineMap) = .empty;
    var metadata_map: std.ArrayList(?LineMap) = .empty;
    try meta_source.appendSlice(a, metadata_root);
    if (diagnostic != null) try metadata_map.appendNTimes(a, null, std.mem.count(u8, metadata_root, "\n"));
    var in_metadata = false;
    var optional_seen = false;
    var metadata_count: usize = 0;
    var metadata_bytes: usize = 0;
    var metadata_header: LineMap = undefined;
    var raw_offset: usize = 0;
    var raw_number: usize = 1;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        defer {
            raw_offset += raw_line.len + 1;
            raw_number += 1;
        }
        const line = trim(withoutComment(raw_line));
        if (line.len == 0) continue;
        const prefix = @intFromPtr(line.ptr) - @intFromPtr(raw_line.ptr);
        const original: LineMap = .{ .offset = raw_offset + prefix, .line = raw_number, .column = prefix + 1 };
        if (line[0] == '[') {
            if (in_metadata and !optional_seen) {
                at(diagnostic, metadata_header, .record, "optional", metadata_count - 1);
                return error.InvalidAuthorMetadata;
            }
            in_metadata = isMetadataHeader(line);
            optional_seen = false;
            if (in_metadata) {
                metadata_count += 1;
                metadata_header = original;
                at(diagnostic, original, .record, null, metadata_count - 1);
                if (metadata_count > metadata_record_limit) return error.ResourceLimitExceeded;
                try meta_source.appendSlice(a, "[[strings]]\n");
                if (diagnostic != null) try metadata_map.append(a, original);
                continue;
            }
        }
        if (in_metadata) {
            at(diagnostic, original, .field, null, metadata_count - 1);
            metadata_bytes += line.len;
            if (metadata_bytes > metadata_byte_limit) return error.ResourceLimitExceeded;
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                if (std.mem.eql(u8, trim(line[0..eq]), "optional")) {
                    at(diagnostic, original, .field, "optional", metadata_count - 1);
                    if (optional_seen) return error.DuplicateField;
                    optional_seen = true;
                    const value = trim(line[eq + 1 ..]);
                    if (std.mem.eql(u8, value, "false")) return error.RequiredAuthorMetadata;
                    if (!std.mem.eql(u8, value, "true")) return error.InvalidAuthorMetadata;
                    continue;
                }
                // The existing music string pool excludes empty strings. A
                // fixed prefix lets that same parser decode empty metadata
                // strings too, without adding another string/TOML parser.
                if (std.mem.eql(u8, trim(line[0..eq]), "value")) {
                    const value = trim(line[eq + 1 ..]);
                    if (value.len != 0 and (value[0] == '\'' or value[0] == '"')) {
                        try meta_source.appendSlice(a, "value = ");
                        try meta_source.append(a, value[0]);
                        try meta_source.append(a, 'x');
                        try meta_source.appendSlice(a, value[1..]);
                        try meta_source.append(a, '\n');
                        if (diagnostic != null) {
                            var key_map = original;
                            key_map.key_only = true;
                            try metadata_map.append(a, key_map);
                        }
                        continue;
                    }
                }
            }
            // Validated as a normal strings record, including duplicate/missing
            // id/value and unknown fields. No permissive metadata parser.
            try meta_source.appendSlice(a, line);
            try meta_source.append(a, '\n');
            if (diagnostic != null) try metadata_map.append(a, original);
        } else {
            try runtime.appendSlice(a, line);
            try runtime.append(a, '\n');
            if (diagnostic != null) try runtime_map.append(a, original);
        }
    }
    if (in_metadata and !optional_seen) {
        at(diagnostic, metadata_header, .record, "optional", metadata_count - 1);
        return error.InvalidAuthorMetadata;
    }
    var ast = try mappedParse(allocator, runtime.items, runtime_map.items, false, diagnostic);
    errdefer ast.deinit();
    for (ast.sound_sources) |sound| {
        sourceContext(diagnostic, &ast, sound);
        try validateRelativePath(sound.path, .audio);
    }
    try meta_source.appendSlice(a, metadata_tail);
    if (diagnostic != null) try metadata_map.appendNTimes(a, null, std.mem.count(u8, metadata_tail, "\n"));
    var metadata_ast = try mappedParse(allocator, meta_source.items, metadata_map.items, true, diagnostic);
    defer metadata_ast.deinit();
    const metadata_items = try a.alloc(AuthorMetadata, metadata_count);
    var next_metadata: usize = 0;
    for (metadata_ast.authors) |author| {
        if (author.table != .strings) continue;
        const range = metadata_ast.tables.strings[author.index].bytes;
        const prefixed = metadata_ast.tables.string_data[range.first..][0..range.count];
        std.debug.assert(prefixed.len != 0 and prefixed[0] == 'x');
        const value = prefixed[1..];
        metadata_items[next_metadata] = .{ .id = try a.dupe(u8, author.id), .value = try a.dupe(u8, value) };
        next_metadata += 1;
    }
    std.debug.assert(next_metadata == metadata_count);
    std.mem.sort(AuthorMetadata, metadata_items, {}, metadataLessThan);
    const canonical_runtime = try formatRuntime(a, runtime.items);
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(a, canonical_runtime);
    const metadata_start = source.items.len;
    for (metadata_items) |entry| {
        try source.appendSlice(a, "\n[[author_metadata]]\nid = ");
        try appendString(a, &source, entry.id);
        try source.appendSlice(a, "\noptional = true\nvalue = ");
        try appendString(a, &source, entry.value);
        try source.append(a, '\n');
    }
    // Formatting/escaping can grow the source. Never emit a document our own
    // reader rejects for exceeding its bounded source/metadata limits.
    if (source.items.len > source_byte_limit or source.items.len - metadata_start > metadata_byte_limit) {
        document(diagnostic);
        return error.ResourceLimitExceeded;
    }
    const final_source = try source.toOwnedSlice(a);
    const original_source = try a.dupe(u8, input);
    return .{ .arena = arena, .ast = ast, .runtime_source = canonical_runtime, .source = final_source, .original_source = original_source, .author_metadata = metadata_items };
}

/// Typed edits over an already parsed canonical document. Existing sound fields
/// and order stay intact; new sounds are appended without reindexing any table.
/// The replacement is always parsed by the sole source/v1 parser before return.
pub const SoundImportEdit = struct {
    id: []const u8,
    source: []const u8,
    import: compiler.SourceImportV1,
    /// Required only when adding a new sound. Existing format constraints are
    /// not silently changed to fit an incompatible replacement recording.
    new_format: ?struct { layout: compiler.schema.Layout, channels: u16, channel_mask: u32 } = null,
};
pub fn editSoundImports(allocator: std.mem.Allocator, input: *const Project, edits: []const SoundImportEdit) Error!Project {
    if (edits.len > 4096) return error.ResourceLimitExceeded;
    var names: std.StringHashMap(void) = .init(allocator);
    defer names.deinit();
    const indexes = try allocator.alloc(?u32, edits.len);
    defer allocator.free(indexes);
    for (edits, indexes) |edit, *index| {
        if (edit.id.len == 0 or edit.id.len > compiler.schema.Limits.id_bytes) return error.InvalidSource;
        try validateRelativePath(edit.source, .audio);
        const entry = try names.getOrPut(edit.id);
        if (entry.found_existing) return error.DuplicateField;
        index.* = input.sourceAST().lookup(.sounds, edit.id);
        if ((index.* == null) != (edit.new_format != null)) return error.InvalidSource;
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var sound_index: u32 = 0;
    var current_edit: ?usize = null;
    var lines = std.mem.splitScalar(u8, input.compilerSource(), '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "[[")) {
            if (current_edit) |index| try appendImportEdit(allocator, &text, input, edits[index]);
            current_edit = null;
            // This is the existing formatter's exact header, not accepted raw
            // caller syntax. Identity comes from the parser's SourceAST.
            if (std.mem.eql(u8, line, "[[sounds]]")) {
                for (indexes, 0..) |index, i| if (index != null and index.? == sound_index) {
                    current_edit = i;
                    break;
                };
                sound_index += 1;
            }
        } else if (current_edit != null) {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                const name = trim(line[0..eq]);
                if (std.mem.eql(u8, name, "source") or std.mem.eql(u8, name, "source_import")) continue;
            }
        }
        try text.appendSlice(allocator, line);
        try text.append(allocator, '\n');
        try boundSource(text.items);
    }
    if (current_edit) |index| try appendImportEdit(allocator, &text, input, edits[index]);
    for (edits, indexes) |edit, index| if (index == null) {
        try text.appendSlice(allocator, "\n[[sounds]]\nid = ");
        try appendString(allocator, &text, edit.id);
        try text.appendSlice(allocator, "\nlayout = ");
        try appendString(allocator, &text, @tagName(edit.new_format.?.layout));
        try text.appendSlice(allocator, "\nchannels = ");
        try appendNumber(allocator, &text, edit.new_format.?.channels);
        try text.appendSlice(allocator, "\nchannel_mask = ");
        try appendNumber(allocator, &text, edit.new_format.?.channel_mask);
        try text.append(allocator, '\n');
        try appendImportEdit(allocator, &text, input, edit);
    };
    // Project owns this prefix relationship; optional metadata already uses the
    // existing canonical writer and remains opaque to the editing operation.
    try text.appendSlice(allocator, input.canonicalSource()[input.compilerSource().len..]);
    try boundSource(text.items);
    return parse(allocator, text.items);
}
fn boundSource(bytes: []const u8) Error!void {
    if (bytes.len > source_byte_limit) return error.ResourceLimitExceeded;
}
fn appendNumber(a: std.mem.Allocator, text: *std.ArrayList(u8), number: anytype) std.mem.Allocator.Error!void {
    var buffer: [32]u8 = undefined;
    try text.appendSlice(a, std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable);
}
fn authorId(ast: *const compiler.SourceAST, table: compiler.schema.Table, index: u32) Error![]const u8 {
    for (ast.authors) |author| if (author.table == table and author.index == index) return author.id;
    return error.InvalidReference;
}
fn appendImportEdit(a: std.mem.Allocator, text: *std.ArrayList(u8), input: *const Project, edit: SoundImportEdit) Error!void {
    const declaration = edit.import;
    if (declaration.markers.len > compiler.schema.Limits.records) return error.ResourceLimitExceeded;
    try text.appendSlice(a, "source = ");
    try appendString(a, text, edit.source);
    try text.appendSlice(a, "\nsource_import = {version = ");
    try appendNumber(a, text, declaration.version);
    try text.appendSlice(a, ", source_hash = ");
    try appendString(a, text, &std.fmt.bytesToHex(declaration.source_hash, .lower));
    try text.appendSlice(a, ", source_rate_hz = ");
    try appendNumber(a, text, declaration.source_rate_hz);
    try text.appendSlice(a, ", source_layout = ");
    try appendString(a, text, @tagName(declaration.source_layout));
    try text.appendSlice(a, ", source_channel_mask = ");
    try appendNumber(a, text, declaration.source_channel_mask);
    try text.appendSlice(a, ", markers = [");
    for (declaration.markers, 0..) |marker, i| {
        if (i != 0) try text.appendSlice(a, ", ");
        try text.appendSlice(a, "{id = ");
        try appendNumber(a, text, marker.id);
        try text.appendSlice(a, ", kind = ");
        try appendString(a, text, @tagName(marker.kind));
        try text.appendSlice(a, ", source_frame = ");
        try appendNumber(a, text, marker.source_frame);
        if (marker.target != compiler.schema.none) {
            try text.appendSlice(a, ", target = ");
            try appendString(a, text, try authorId(input.sourceAST(), if (marker.kind == .cue) .cues else .anchors, marker.target));
        }
        try text.append(a, '}');
        try boundSource(text.items);
    }
    try text.append(a, ']');
    if (declaration.loop) |loop| {
        try text.appendSlice(a, ", loop = {start = ");
        try appendNumber(a, text, loop.start);
        try text.appendSlice(a, ", end = ");
        try appendNumber(a, text, loop.end);
        try text.appendSlice(a, ", play_count = ");
        try appendNumber(a, text, loop.play_count);
        try text.append(a, '}');
    }
    try text.appendSlice(a, "}\n");
    try boundSource(text.items);
}

/// A new editable skeleton. It is source-valid, not a compiled/validated bank.
pub fn new(allocator: std.mem.Allocator, options: NewOptions) Error!Project {
    if (options.initial_state.len > compiler.schema.Limits.id_bytes or options.profile.len > compiler.schema.Limits.id_bytes) return error.InvalidSource;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "schema = \"bugu.music.source/v1\"\ngeneration = 1\ninitial_state = ");
    try appendString(allocator, &source, options.initial_state);
    try source.appendSlice(allocator, "\nprofile = ");
    try appendString(allocator, &source, options.profile);
    try source.appendSlice(allocator, "\n[[states]]\nid = ");
    try appendString(allocator, &source, options.initial_state);
    try source.appendSlice(allocator, "\n[[platforms]]\nid = ");
    try appendString(allocator, &source, options.profile);
    try source.append(allocator, '\n');
    return parse(allocator, source.items);
}

/// Creates a fresh child directory; never merges into or overwrites an existing
/// path. On failure, removes only the directory created by this invocation.
/// Recovery data is ignored by both this reader and the generated .gitignore.
pub fn create(allocator: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8, options: NewOptions) !Project {
    try validateComponent(name);
    var project = try new(allocator, options);
    errdefer project.deinit();
    try parent.createDir(io, name, .default_dir);
    errdefer parent.deleteTree(io, name) catch {};
    const root = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer root.close(io);
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    if (options.profiles_directory) try root.createDir(io, "profiles", .default_dir);
    try writeAtomic(io, root, ".gitignore", "/.sme-recovery/\n", .create_new);
    try project.write(io, root, .create_new);
    return project;
}

/// Reads only the canonical manifest. Referenced sounds must be ordinary files
/// beneath audio/; directory components and final files may not be symlinks.
/// Does not inspect media contents, enumerate recovery data, or run passes.
pub fn read(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Project {
    return readImpl(allocator, io, root, null, true);
}
pub fn readDiagnosed(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, diagnostic: *ProjectDiagnostic) !Project {
    diagnostic.* = .{};
    const result = try readImpl(allocator, io, root, diagnostic, true);
    diagnostic.* = .{};
    return result;
}
/// Import-template read: identical layout/manifest/parser checks, deferring
/// referenced asset existence to the import capture of selected/unchanged files.
pub fn readSourceDiagnosed(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, diagnostic: *ProjectDiagnostic) !Project {
    diagnostic.* = .{};
    const result = try readImpl(allocator, io, root, diagnostic, false);
    diagnostic.* = .{};
    return result;
}
fn readImpl(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, diagnostic: ?*ProjectDiagnostic, require_sources: bool) !Project {
    try verifyLayout(io, root);
    if (diagnostic) |d| d.* = .{ .file_manifest = true };
    const stat = root.statFile(io, manifest_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.MissingProject,
        else => return err,
    };
    if (stat.kind != .file) return error.UnsafeProjectEntry;
    const file = try file_compat.openFile(root, io, manifest_name, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.UnsafeProjectEntry;
    var reader = file.reader(io, &.{});
    const input = reader.interface.allocRemaining(allocator, .limited(source_byte_limit + 1)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => {
            document(diagnostic);
            return error.ResourceLimitExceeded;
        },
        else => return err,
    };
    defer allocator.free(input);
    var project = try parseImpl(allocator, input, diagnostic);
    errdefer project.deinit();
    if (diagnostic) |d| d.* = .{};
    if (require_sources) try verifySourcesDiagnosed(io, root, &project.ast, diagnostic);
    return project;
}

/// Portable forward-slash relative names only. Explicitly rejects traversal,
/// Windows drives/UNC/ADS, device aliases, empty components, and backslashes.
/// The asset namespace is checked after lexical path safety.
pub fn validateRelativePath(path: []const u8, directory: AssetDirectory) Error!void {
    if (path.len == 0 or path.len > 4096 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidProjectPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    const first = parts.next() orelse return error.InvalidProjectPath;
    try validateComponent(first);
    var count: usize = 1;
    while (parts.next()) |part| {
        try validateComponent(part);
        count += 1;
    }
    if (count < 2 or !std.mem.eql(u8, first, @tagName(directory))) return error.NonCanonicalAssetPath;
}

pub const native_max_path_bytes = 4096;

// Only native drive-rooted paths on Windows: no drive-relative, rooted-relative,
// UNC, device namespace, alternate streams, or dot/empty components. Accept
// both native separators so CLI callers need not rewrite path.join output.
fn separator(c: u8) bool {
    return c == '/' or (builtin.os.tag == .windows and c == '\\');
}
fn rootLength(path: []const u8) !usize {
    if (path.len == 0 or path.len > native_max_path_bytes) return error.AbsolutePathRequired;
    if (builtin.os.tag == .windows) {
        if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or !separator(path[2])) return error.AbsolutePathRequired;
        return 3;
    }
    if (path[0] != '/') return error.AbsolutePathRequired;
    return 1;
}
pub fn validateNativeAbsolutePath(path: []const u8) !void {
    const root = try rootLength(path);
    if (path.len == root) return error.AbsolutePathRequired;
    var begin = root;
    for (root..path.len) |i| {
        if (separator(path[i])) {
            try validateComponent(path[begin..i]);
            begin = i + 1;
        }
    }
    try validateComponent(path[begin..]);
}
pub fn splitNativeAbsoluteFile(path: []const u8) !struct { parent: []const u8, leaf: []const u8 } {
    try validateNativeAbsolutePath(path);
    const root = try rootLength(path);
    var i = path.len;
    while (i > root and !separator(path[i - 1])) i -= 1;
    return .{ .parent = path[0..if (i == root) root else i - 1], .leaf = path[i..] };
}
/// Walk and hold every actual directory; no symlink component or cwd-relative
/// fallback is accepted. The caller owns the final capability.
pub fn openNativeAbsoluteDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    const root = try rootLength(path);
    if (path.len != root) try validateNativeAbsolutePath(path);
    // Normalize the drive separator only, not user-controlled components.
    const root_path = if (builtin.os.tag == .windows) &[_]u8{ path[0], ':', '\\' } else "/";
    var current = try std.Io.Dir.cwd().openDir(io, root_path, .{ .follow_symlinks = false });
    errdefer current.close(io);
    if ((try current.stat(io)).kind != .directory) return error.UnsafeProjectEntry;
    var begin = root;
    while (begin < path.len) {
        var end = begin;
        while (end < path.len and !separator(path[end])) end += 1;
        const child = try current.openDir(io, path[begin..end], .{ .follow_symlinks = false });
        // Windows OPEN_REPARSE_POINT can return a handle to the reparse
        // directory itself. Inspect the acquired handle before descending;
        // all symlinks/junctions/unknown reparse types must fail closed.
        const stat = child.stat(io) catch |err| {
            child.close(io);
            return err;
        };
        if (stat.kind != .directory) {
            child.close(io);
            return error.UnsafeProjectEntry;
        }
        current.close(io);
        current = child;
        begin = end + 1;
    }
    return current;
}

pub fn validateComponent(part: []const u8) Error!void {
    if (!std.unicode.utf8ValidateSlice(part) or part.len == 0 or part.len > 255 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidProjectPath;
    if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidProjectPath;
    for (part) |c| if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "/\\:<>\"|?*", c) != null) return error.InvalidProjectPath;
    const base = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |reserved| if (std.ascii.eqlIgnoreCase(base, reserved)) return error.InvalidProjectPath;
    if (base.len > 3 and (std.ascii.eqlIgnoreCase(base[0..3], "com") or std.ascii.eqlIgnoreCase(base[0..3], "lpt"))) {
        const suffix = base[3..];
        if (suffix.len == 1 and suffix[0] >= '1' and suffix[0] <= '9') return error.InvalidProjectPath;
        // Windows also recognizes ISO-8859-1 superscript digits as device
        // aliases, including when an extension follows the reserved basename.
        for ([_][]const u8{ "¹", "²", "³" }) |digit| {
            if (std.mem.eql(u8, suffix, digit)) return error.InvalidProjectPath;
        }
    }
}

fn verifyLayout(io: std.Io, root: std.Io.Dir) !void {
    for ([_][]const u8{ "audio", "markers", "profiles" }) |name| {
        const stat = root.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (std.mem.eql(u8, name, "profiles")) continue else return error.MissingProjectDirectory,
            else => return err,
        };
        if (stat.kind != .directory) return error.UnsafeProjectEntry;
    }
}

fn verifySources(io: std.Io, root: std.Io.Dir, ast: *const compiler.SourceAST) !void {
    return verifySourcesDiagnosed(io, root, ast, null);
}
fn verifySourcesDiagnosed(io: std.Io, root: std.Io.Dir, ast: *const compiler.SourceAST, diagnostic: ?*ProjectDiagnostic) !void {
    for (ast.sound_sources) |source| {
        sourceContext(diagnostic, ast, source);
        try validateRelativePath(source.path, .audio);
        var parts = std.mem.splitScalar(u8, source.path, '/');
        var current = root;
        var owned = false;
        defer if (owned) current.close(io);
        var component = parts.next().?;
        while (parts.next()) |next| {
            const stat = current.statFile(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return error.MissingSourceFile,
                else => return err,
            };
            if (stat.kind != .directory) return error.UnsafeProjectEntry;
            const child = try current.openDir(io, component, .{ .follow_symlinks = false });
            if (owned) current.close(io);
            current = child;
            owned = true;
            component = next;
        }
        const stat = current.statFile(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.MissingSourceFile,
            else => return err,
        };
        if (stat.kind != .file) return error.UnsafeProjectEntry;
    }
}

fn writeAtomic(io: std.Io, root: std.Io.Dir, name: []const u8, bytes: []const u8, mode: WriteMode) !void {
    if (mode == .replace_existing) {
        const stat = root.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.MissingProject,
            else => return err,
        };
        if (stat.kind != .file) return error.UnsafeProjectEntry;
    }
    // Atomic.link gives create_new its no-clobber semantics even under a race.
    // Atomic.replace changes the directory entry, never a symlink's target.
    var atomic = try root.createFileAtomic(io, name, .{ .replace = mode == .replace_existing });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    switch (mode) {
        .create_new => try atomic.link(io),
        .replace_existing => try atomic.replace(io),
    }
}

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r");
}
fn withoutComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
            } else if (quote == '"' and c == '\\') {
                escaped = true;
            } else if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '#') return line[0..i];
    }
    return line;
}
fn isMetadataHeader(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]") and std.mem.eql(u8, trim(line[2 .. line.len - 2]), "author_metadata");
}
fn metadataLessThan(_: void, lhs: AuthorMetadata, rhs: AuthorMetadata) bool {
    return std.mem.lessThan(u8, lhs.id, rhs.id);
}
const Field = struct { name: []const u8, value: []const u8 };
fn fieldLessThan(_: void, lhs: Field, rhs: Field) bool {
    // schema/id first for readability; other fields lexical and deterministic.
    const left_first = std.mem.eql(u8, lhs.name, "schema") or std.mem.eql(u8, lhs.name, "id");
    const right_first = std.mem.eql(u8, rhs.name, "schema") or std.mem.eql(u8, rhs.name, "id");
    if (left_first != right_first) return left_first;
    return std.mem.lessThan(u8, lhs.name, rhs.name);
}
fn formatRuntime(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var fields: std.ArrayList(Field) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '[') {
            try writeFields(a, &result, fields.items);
            fields.clearRetainingCapacity();
            try result.appendSlice(a, "\n[[");
            try result.appendSlice(a, trim(line[2 .. line.len - 2]));
            try result.appendSlice(a, "]]\n");
        } else {
            const eq = std.mem.indexOfScalar(u8, line, '=').?;
            try fields.append(a, .{ .name = trim(line[0..eq]), .value = trim(line[eq + 1 ..]) });
        }
    }
    try writeFields(a, &result, fields.items);
    return result.toOwnedSlice(a);
}
fn writeFields(a: std.mem.Allocator, output: *std.ArrayList(u8), fields: []Field) std.mem.Allocator.Error!void {
    std.mem.sort(Field, fields, {}, fieldLessThan);
    for (fields) |field| {
        try output.appendSlice(a, field.name);
        try output.appendSlice(a, " = ");
        try writeLiteral(a, output, field.value);
        try output.append(a, '\n');
    }
}
/// A formatter for already-validated literals, not another TOML/music parser.
/// Quoted contents, numeric spelling and field omission are retained exactly.
fn writeLiteral(a: std.mem.Allocator, output: *std.ArrayList(u8), value: []const u8) std.mem.Allocator.Error!void {
    var quote: u8 = 0;
    var escaped = false;
    for (value) |c| {
        if (quote != 0) {
            try output.append(a, c);
            if (escaped) {
                escaped = false;
            } else if (quote == '"' and c == '\\') {
                escaped = true;
            } else if (c == quote) quote = 0;
        } else switch (c) {
            '"', '\'' => {
                quote = c;
                try output.append(a, c);
            },
            ' ', '\t' => {},
            ',' => try output.appendSlice(a, ", "),
            '=' => try output.appendSlice(a, " = "),
            else => try output.append(a, c),
        }
    }
}
fn appendString(a: std.mem.Allocator, output: *std.ArrayList(u8), value: []const u8) std.mem.Allocator.Error!void {
    try output.append(a, '"');
    const hex = "0123456789abcdef";
    for (value) |c| switch (c) {
        '"' => try output.appendSlice(a, "\\\""),
        '\\' => try output.appendSlice(a, "\\\\"),
        '\n' => try output.appendSlice(a, "\\n"),
        '\r' => try output.appendSlice(a, "\\r"),
        '\t' => try output.appendSlice(a, "\\t"),
        0...8, 11, 12, 14...31, 127 => try output.appendSlice(a, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15] }),
        else => try output.append(a, c),
    };
    try output.append(a, '"');
}
