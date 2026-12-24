//! Test-only exporter for the same deliberately non-audio fixture as
//! web_draft_test. Run only in a new private test working directory.
const std = @import("std");
const fixture = @import("web_draft_fixture.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    {
        // Exclusive parent creation: existing fixture directories are never
        // opened for writing, even when invoked accidentally a second time.
        const cwd = std.Io.Dir.cwd();
        try cwd.createDir(io, "native fixture", .default_dir);
        const root = try cwd.openDir(io, "native fixture", .{ .follow_symlinks = false });
        defer root.close(io);
        try root.createDir(io, "中文 project space", .default_dir);
        const project = try root.openDir(io, "中文 project space", .{ .follow_symlinks = false });
        defer project.close(io);
        var data = try fixture.init(heap.allocator(), io, project, false);
        defer data.deinit();
        try root.createDir(io, "独立 plans", .default_dir);
        const plans = try root.openDir(io, "独立 plans", .{ .follow_symlinks = false });
        defer plans.close(io);
        try plans.writeFile(io, .{ .sub_path = "编辑 plan.json", .data = try data.plan(fixture.swap ++ "," ++ fixture.save2) });
        try plans.writeFile(io, .{ .sub_path = "过期 plan.json", .data = try data.plan(fixture.swap ++ "," ++ fixture.save1) });
        try root.symLink(io, "中文 project space", "linked project", .{ .is_directory = true });
        try plans.symLink(io, "编辑 plan.json", "linked plan.json", .{});
    }
    if (heap.deinit() == .leak) return error.FixtureAllocatorLeak;
}
