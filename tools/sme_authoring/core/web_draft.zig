//! Read-only web projection of the genuine Workspace/Document edit path.
//! This adapter owns no second TOML parser or mutable authoring model.
const std = @import("std");
const core = @import("sme-author-edit-scene");
const project = @import("sme-author-project");
const reader = @import("sme-author-scene-bundle");

pub const allocator_budget = 64 * 1024 * 1024;
pub const max_output_bytes = 128 * 1024;
pub const max_path_bytes = 4096;
pub const schema = "bugu.sme.web-draft/v1";
pub const Arguments = struct { project_path: []const u8, plan_path: []const u8 };

pub fn validateAbsolutePath(path: []const u8) !void {
    if (path.len < 2 or path.len > max_path_bytes or path[0] != '/') return error.AbsolutePathRequired;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| try project.validateComponent(part);
}

pub fn parseArguments(args: []const []const u8) !Arguments {
    if (args.len != 4) return error.InvalidArguments;
    var project_path: ?[]const u8 = null;
    var plan_path: ?[]const u8 = null;
    for (0..2) |i| {
        const flag = args[i * 2];
        const value = args[i * 2 + 1];
        try validateAbsolutePath(value);
        if (std.mem.eql(u8, flag, "--project") and project_path == null) {
            project_path = value;
        } else if (std.mem.eql(u8, flag, "--plan") and plan_path == null) {
            plan_path = value;
        } else return error.InvalidArguments;
    }
    return .{ .project_path = project_path orelse return error.InvalidArguments, .plan_path = plan_path orelse return error.InvalidArguments };
}

/// Walk and hold every actual directory; no symlink component or cwd-relative
/// fallback is accepted. The caller owns the final capability.
pub fn openAbsoluteDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    if (!std.mem.eql(u8, path, "/")) try validateAbsolutePath(path);
    var current = try std.Io.Dir.cwd().openDir(io, "/", .{ .follow_symlinks = false });
    errdefer current.close(io);
    if (std.mem.eql(u8, path, "/")) return current;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        const child = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = child;
    }
    return current;
}

pub const Layer = struct { id: []const u8, name: []const u8, sound_id: []const u8, sound_name: []const u8, path: []const u8, gain_db: f32 };
pub const Scene = struct { id: []const u8, name: []const u8, layers: []const Layer };
fn authorId(ast: *const core.pipeline.compiler.SourceAST, comptime table: core.pipeline.compiler.schema.Table, index: usize) ![]const u8 {
    for (ast.authors) |record| if (record.table == table and record.index == index) return record.id;
    return error.MissingAuthoredIdentity;
}

pub fn writeSnapshot(draft: *const core.DraftPreview, output: *std.Io.Writer) !void {
    const ast = draft.snapshot.sourceAST();
    if (ast.tables.segments.len != 4 or ast.tables.layers.len < 4 or ast.tables.layers.len > 16 or (!draft.variable_tracks and ast.tables.layers.len != 16) or ast.tables.sounds.len != 16) return error.UnsupportedSceneEditProfile;
    var scenes: [4]Scene = undefined;
    var layer_storage: [4][4]Layer = undefined;
    var used: [16]bool = @splat(false);
    for (ast.tables.segments, 0..) |segment, scene_index| {
        if (segment.layers.count < 1 or segment.layers.count > 4 or (!draft.variable_tracks and segment.layers.count != 4) or segment.layers.first > ast.tables.layers.len or segment.layers.count > ast.tables.layers.len - segment.layers.first) return error.UnsupportedSceneEditProfile;
        const scene_id = try authorId(ast, .segments, scene_index);
        // Source/v1 named records derive their display name from the authored
        // identity. Do not invent a second naming convention by stripping IDs.
        scenes[scene_index] = .{ .id = scene_id, .name = scene_id, .layers = layer_storage[scene_index][0..segment.layers.count] };
        for (segment.layers.first..segment.layers.first + segment.layers.count, 0..) |layer_index, row| {
            const layer = ast.tables.layers[layer_index];
            const layer_id = try authorId(ast, .layers, layer_index);
            const sound_id = try authorId(ast, .sounds, layer.sound);
            var path: ?[]const u8 = null;
            for (ast.sound_sources) |source| if (source.sound == layer.sound) {
                if (path != null) return error.DuplicateSoundSource;
                path = source.path;
            };
            if (layer.sound >= 16 or used[layer.sound]) return error.UnsupportedSceneEditProfile;
            used[layer.sound] = true;
            layer_storage[scene_index][row] = .{ .id = layer_id, .name = layer_id, .sound_id = sound_id, .sound_name = sound_id, .path = path orelse return error.MissingSoundSource, .gain_db = layer.gain_db };
        }
    }
    const AvailableSound = struct { id: []const u8, name: []const u8, path: []const u8 };
    var available: [16]AvailableSound = undefined;
    var available_count: usize = 0;
    for (used, 0..) |assigned, i| if (!assigned) {
        const id = try authorId(ast, .sounds, i);
        var path: ?[]const u8 = null;
        for (ast.sound_sources) |source| if (source.sound == i) {
            path = source.path;
        };
        available[available_count] = .{ .id = id, .name = id, .path = path orelse return error.MissingSoundSource };
        available_count += 1;
    };
    if (draft.variable_tracks) {
        try std.json.Stringify.value(.{
            .schema = "bugu.sme.web-draft/v2",
            .available_sounds = available[0..available_count],
            .base_project_sha256 = @as([]const u8, &draft.base_project_sha256),
            .draft_sha256 = @as([]const u8, &draft.draft_sha256),
            .plan_sha256 = @as([]const u8, &draft.plan_sha256),
            .document_revision = draft.document_revision,
            .dirty = draft.dirty,
            .can_undo = draft.can_undo,
            .can_redo = draft.can_redo,
            .generation = draft.generation,
            .scenes = scenes,
            .validation_status = "not_run",
            .published = false,
        }, .{}, output);
    } else {
        try std.json.Stringify.value(.{
            .schema = schema,
            .base_project_sha256 = @as([]const u8, &draft.base_project_sha256),
            .draft_sha256 = @as([]const u8, &draft.draft_sha256),
            .plan_sha256 = @as([]const u8, &draft.plan_sha256),
            .document_revision = draft.document_revision,
            .dirty = draft.dirty,
            .can_undo = draft.can_undo,
            .can_redo = draft.can_redo,
            .generation = draft.generation,
            .scenes = scenes,
            .validation_status = "not_run",
            .published = false,
        }, .{}, output);
    }
    try output.writeByte('\n');
}

/// Output is a private bounded buffer, never stdout. The executable releases all
/// capabilities and allocations and checks its live budget before emitting it.
pub fn execute(a: std.mem.Allocator, io: std.Io, args: []const []const u8, output: *std.Io.Writer, failure: *core.Failure) !void {
    const parsed = try parseArguments(args);
    const original = try openAbsoluteDirectory(io, parsed.project_path);
    defer original.close(io);
    const slash = std.mem.lastIndexOfScalar(u8, parsed.plan_path, '/').?;
    const plan_parent = try openAbsoluteDirectory(io, if (slash == 0) "/" else parsed.plan_path[0..slash]);
    defer plan_parent.close(io);
    const plan_leaf = parsed.plan_path[slash + 1 ..];
    const plan = try reader.readFile(a, io, plan_parent, plan_leaf, core.max_plan_bytes);
    defer a.free(plan);
    var draft = try core.preview(a, io, original, plan, failure);
    defer draft.deinit();
    const plan_after = try reader.readFile(a, io, plan_parent, plan_leaf, core.max_plan_bytes);
    defer a.free(plan_after);
    if (!std.mem.eql(u8, plan, plan_after)) return error.ProtectedPlanChanged;
    try writeSnapshot(&draft, output);
}

/// All application allocations, including capture, parser, history and snapshot,
/// pass through this budget. Stack argument/output buffers are separately fixed.
pub const BudgetAllocator = struct {
    child: std.mem.Allocator,
    limit: usize = allocator_budget,
    live: usize = 0,
    peak: usize = 0,
    exhausted: bool = false,
    pub fn allocator(self: *BudgetAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn permits(self: *BudgetAllocator, old: usize, new: usize) bool {
        const retained = self.live - old;
        if (retained > self.limit or new > self.limit - retained) {
            self.exhausted = true;
            return false;
        }
        return true;
    }
    fn account(self: *BudgetAllocator, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(raw));
        if (!self.permits(0, n)) return null;
        const result = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.account(0, n);
        return result;
    }
    fn resize(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *BudgetAllocator = @ptrCast(@alignCast(raw));
        if (!self.permits(mem.len, n) or !self.child.rawResize(mem, alignment, n, ra)) return false;
        self.account(mem.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(raw));
        if (!self.permits(mem.len, n)) return null;
        const result = self.child.rawRemap(mem, alignment, n, ra) orelse return null;
        self.account(mem.len, n);
        return result;
    }
    fn free(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *BudgetAllocator = @ptrCast(@alignCast(raw));
        self.child.rawFree(mem, alignment, ra);
        self.account(mem.len, 0);
    }
};
