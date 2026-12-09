//! New application consumers; synthetic events do not qualify native input.
const std = @import("std");
const app = @import("sme-author-app");
const ui = @import("sme-ui");
const work = @import("sme-author-workspace");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}
fn send(controller: *app.Controller, sequence: u64, payload: @FieldType(ui.input.Event, "payload")) !void {
    const event: ui.input.Event = .{ .window_id = 7, .timestamp_ns = sequence, .sequence = sequence, .session_epoch = controller.dispatcher.epoch, .payload = payload };
    try controller.handle(&event);
}

test "inspector navigation uses real pointer release and never edits source" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    var model = app.inspector.Model.init(a); defer model.deinit();
    const controller = try a.create(app.Controller); defer a.destroy(controller);
    controller.* = try app.Controller.init(&workspace, id, 7, 960, 640);
    try controller.attachInspector(&model);
    controller.dispatcher.window_focused = true;
    const revision = doc.revision;
    const rect = controller.layout.inspector_buttons[1];
    const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
    try send(controller, 1, .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } });
    try send(controller, 2, .{ .pointer_up = .{ .point = point, .button = 1 } });
    try std.testing.expectEqual(@as(usize, 1), model.selected);
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(controller.layout.source.x + controller.layout.source.w < controller.layout.inspector.x);
    _ = controller.dispatcher.focus(@intFromEnum(app.layout.Widget.inspect_page));
    try send(controller, 3, .{ .key = .{ .code = 40, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try std.testing.expectEqual(app.inspector.Page.quality, model.page);
}

test "actual app validate retains product then source edits make report stale" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup(); try setup(tmp.dir);
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    var model = app.inspector.Model.init(a); defer model.deinit();
    const controller = try a.create(app.Controller); defer a.destroy(controller);
    controller.* = try app.Controller.init(&workspace, id, 7, 960, 640);
    try controller.attachInspector(&model);
    controller.dispatcher.window_focused = true;
    controller.focusSource();
    try controller.dispatcher.beginSession(@intFromEnum(app.layout.Widget.source), 0, .initial);
    try send(controller, 1, .{ .key = .{ .code = 21, .scan = 21, .modifiers = .{ .ctrl = true }, .down = true, .repeat = false } });
    try controller.runRequested(io, .{});
    try std.testing.expect(model.product != null);
    try std.testing.expect(model.product.?.current(doc));
    try std.testing.expect((try model.product.?.report(doc)).bank_bytes.? > 0);
    try send(controller, 2, .{ .commit = try ui.input.Text.init("\n# later revision\n") });
    model.refresh(doc);
    try std.testing.expect(!model.product.?.current(doc));
    model.page = .quality;
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Compiled report is stale; validate again", try model.row(doc, 1, &buffer));
}

test "invalid draft clears parsed inspector and exposes exact parser diagnostic" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    var model = app.inspector.Model.init(a); defer model.deinit();
    model.refresh(doc);
    try std.testing.expect(model.parsed != null);
    _ = try doc.replace(doc.revision, "invalid source");
    model.refresh(doc);
    try std.testing.expect(model.parsed == null);
    try std.testing.expect(model.parse_error != null);
    var buffer: [512]u8 = undefined;
    const row = try model.row(doc, 0, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, row, @errorName(model.parse_error.?)) != null);
    try std.testing.expect(doc.dirty());
}

test "narrow window removes inspector controls from the hit registry" {
    const layout = (try app.layout.Layout.init(480, 320)).withInspector(true);
    var registry: app.layout.Registry = .{};
    try layout.registry(false, &registry);
    try std.testing.expectEqual(@as(f32, 0), layout.inspector.w);
    for (registry.nodes[0..registry.len]) |item| try std.testing.expect(item.id < @intFromEnum(app.layout.Widget.inspect_previous));
}


test "inspector diagnostic distinguishes known and absent line without inventing a position" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var workspace = work.Workspace.init(a); defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    var model = app.inspector.Model.init(a); defer model.deinit();
    _ = try doc.replace(doc.revision, "invalid source");
    model.refresh(doc);
    const cause = model.parse_error orelse return error.ExpectedParseFailure;
    const line = model.diagnostic.context.line orelse return error.ExpectedSourceLine;
    const revision = doc.revision;
    var expected: [512]u8 = undefined;
    var actual: [512]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{s} at line {d}", .{ @errorName(cause), line }), try model.row(doc, 0, &actual));
    // Explicit optional-location consumer state, not a claim that this parser
    // failure lacked a location. Absence must not become fabricated line zero.
    model.diagnostic.context.line = null;
    try std.testing.expectEqualStrings(@errorName(cause), try model.row(doc, 0, &actual));
    try std.testing.expectEqualStrings("", try model.row(doc, 1, &actual));
    try std.testing.expectEqualStrings("invalid source", doc.source());
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(doc.dirty());
}
