//! Failure-only, allocation-free native startup diagnostics. Never logs native
//! text, paths, shader source, pointer values, or a post-cleanup GetLastError.
const std = @import("std");
pub const Error = error{GpuFailed};
pub const Source = enum { unavailable, sdl_reported_after_gpu_return, shader_compiler_before_cleanup };
pub const Detail = enum {
    unavailable,
    absent,
    native_text_redacted,
    sdl_memory_resources,
    sdl_window_creation_failed,
    sdl_invalid_property_table,
    slang_session_unavailable,
    shader_program_creation_failed,
    shader_module_load_failed,
    shader_vertex_entry_missing,
    shader_fragment_entry_missing,
};
pub const Snapshot = struct { source: Source, detail: Detail, scan_limit_reached: bool = false };
pub const scan_limit = 512;
/// Borrowed C diagnostics are inspected synchronously; no pointer is retained.
/// Classification identifies reported text only, never proves an OS root cause.
pub fn snapshot(source: Source, text: ?[*:0]const u8) Snapshot {
    if (source == .unavailable) return .{ .source = source, .detail = .unavailable };
    const ptr = text orelse return .{ .source = source, .detail = .absent };
    var len: usize = 0;
    while (len < scan_limit and ptr[len] != 0) : (len += 1) {}
    const bytes = ptr[0..len];
    var result: Snapshot = .{ .source = source, .detail = if (len == 0) .absent else .native_text_redacted, .scan_limit_reached = len == scan_limit };
    if (source == .sdl_reported_after_gpu_return) {
        if (std.mem.eql(u8, bytes, "Not enough memory resources are available to process this command.") or
            std.mem.eql(u8, bytes, "Not enough memory resources are available to process this command.\r\n")) result.detail = .sdl_memory_resources;
        if (std.mem.startsWith(u8, bytes, "Couldn't create window: ")) result.detail = .sdl_window_creation_failed;
        if (std.mem.eql(u8, bytes, "Parameter 'table' is invalid") or std.mem.eql(u8, bytes, "Parameter 'table' is invalid.")) result.detail = .sdl_invalid_property_table;
    } else {
        if (std.mem.eql(u8, bytes, "Failed to get Slang session")) result.detail = .slang_session_unavailable;
        if (std.mem.eql(u8, bytes, "Failed to create shader program")) result.detail = .shader_program_creation_failed;
        if (std.mem.startsWith(u8, bytes, "Failed to load module: ")) result.detail = .shader_module_load_failed;
        if (std.mem.startsWith(u8, bytes, "Entry point not found: ")) result.detail = .shader_vertex_entry_missing;
        if (std.mem.startsWith(u8, bytes, "Fragment entry point not found: ")) result.detail = .shader_fragment_entry_missing;
    }
    return result;
}
pub fn check(result: i32, comptime stage: []const u8, detail: Snapshot) Error!void {
    return checkWith(result, stage, detail, log);
}
/// Shared decision path permits deterministic tests without native devices.
pub fn checkWith(result: i32, comptime stage: []const u8, detail: Snapshot, emit: anytype) Error!void {
    if (result == 0) return;
    emit(stage, result, detail);
    return error.GpuFailed;
}
fn log(comptime stage: []const u8, result: i32, detail: Snapshot) void {
    std.log.err("SME native startup: stage={s} gpu_result={d} detail_source={s} detail={s} scan_limit_reached={}", .{ stage, result, @tagName(detail.source), @tagName(detail.detail), detail.scan_limit_reached });
}

test "diagnostic classification is bounded and does not retain native text" {
    const t = std.testing;
    try t.expectEqual(Detail.unavailable, snapshot(.unavailable, "secret").detail);
    try t.expectEqual(Detail.absent, snapshot(.sdl_reported_after_gpu_return, null).detail);
    try t.expectEqual(Detail.absent, snapshot(.shader_compiler_before_cleanup, "").detail);
    try t.expectEqual(Detail.sdl_memory_resources, snapshot(.sdl_reported_after_gpu_return, "Not enough memory resources are available to process this command.").detail);
    try t.expectEqual(Detail.sdl_window_creation_failed, snapshot(.sdl_reported_after_gpu_return, "Couldn't create window: private diagnostic").detail);
    try t.expectEqual(Detail.native_text_redacted, snapshot(.shader_compiler_before_cleanup, "C:\\private\\user\\shader.slang\nprivate source").detail);
    var long: [scan_limit + 1:0]u8 = @splat('X');
    long[scan_limit] = 'Y';
    const s = snapshot(.shader_compiler_before_cleanup, &long);
    try t.expect(s.scan_limit_reached);
    try t.expectEqual(Detail.native_text_redacted, s.detail);
}
test "shader categories remove all supplied suffixes" {
    const cases = .{
        .{ "Failed to get Slang session", Detail.slang_session_unavailable },
        .{ "Failed to create shader program", Detail.shader_program_creation_failed },
        .{ "Failed to load module: C:\\private\\shader", Detail.shader_module_load_failed },
        .{ "Entry point not found: privateName", Detail.shader_vertex_entry_missing },
        .{ "Fragment entry point not found: privateName", Detail.shader_fragment_entry_missing },
    };
    inline for (cases) |item| try std.testing.expectEqual(item[1], snapshot(.shader_compiler_before_cleanup, item[0]).detail);
}
test "success is silent and failure retains exact stage result and snapshot" {
    const Sink = struct {
        var count: usize = 0;
        var result: i32 = 0;
        var value: Snapshot = undefined;
        fn emit(comptime stage: []const u8, code: i32, detail: Snapshot) void {
            std.debug.assert(std.mem.eql(u8, stage, "device_create"));
            count += 1;
            result = code;
            value = detail;
        }
    };
    Sink.count = 0;
    const detail = snapshot(.unavailable, null);
    try checkWith(0, "device_create", detail, Sink.emit);
    try std.testing.expectEqual(@as(usize, 0), Sink.count);
    try std.testing.expectError(error.GpuFailed, checkWith(-12345, "device_create", detail, Sink.emit));
    try std.testing.expectEqual(@as(usize, 1), Sink.count);
    try std.testing.expectEqual(@as(i32, -12345), Sink.result);
    try std.testing.expectEqualDeep(detail, Sink.value);
}
