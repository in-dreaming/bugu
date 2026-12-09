//! New recovery consumer tests, not native persistence UI acceptance.
const std = @import("std");
const app = @import("sme-author-app");
const work = @import("sme-author-workspace");
const a = std.testing.allocator;
const io = std.testing.io;
fn edit(doc: *work.Document) !void {
    const source = try std.mem.concat(a, u8, &.{ doc.source(), "\n# autosaved change 中文\n" });
    defer a.free(source);
    _ = try doc.replace(doc.revision, source);
}

test "recovery exact draft roundtrip never creates or replaces project source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    try edit(doc);
    var autosave = try app.recovery.Autosave.init(io, tmp.dir);
    defer autosave.deinit(io);
    try autosave.save(io, doc);
    var snapshot = try app.recovery.read(a, io, tmp.dir, &autosave.name);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(doc.source(), snapshot.source);
    try std.testing.expectEqual(doc.revision, snapshot.origin_revision);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{}));
    var sessions: [32]app.recovery.SessionName = undefined;
    try std.testing.expectEqual(@as(usize, 1), (try app.recovery.list(io, tmp.dir, &sessions)).len);
}

test "recovery explicit restore edits only memory and remains undoable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    try edit(doc);
    var autosave = try app.recovery.Autosave.init(io, tmp.dir);
    defer autosave.deinit(io);
    try autosave.save(io, doc);
    var snapshot = try app.recovery.read(a, io, tmp.dir, &autosave.name);
    defer snapshot.deinit();
    _ = try doc.undo(doc.revision);
    try std.testing.expect(try snapshot.restore(doc, doc.revision));
    try std.testing.expectEqualStrings(snapshot.source, doc.source());
    _ = try doc.undo(doc.revision);
    try std.testing.expectEqualStrings(original, doc.source());
}

test "recovery preserves incomplete syntax as inert exact draft bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    var autosave = try app.recovery.Autosave.init(io, tmp.dir);
    defer autosave.deinit(io);
    try autosave.save(io, doc);
    _ = try doc.replace(doc.revision, "unfinished = \"中文");
    try autosave.save(io, doc);
    var snapshot = try app.recovery.read(a, io, tmp.dir, &autosave.name);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(doc.source(), snapshot.source);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{}));
}

test "recovery discard clears owned payload and does not enumerate empty container" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    var autosave = try app.recovery.Autosave.init(io, tmp.dir);
    defer autosave.deinit(io);
    try autosave.save(io, try workspace.get(id));
    try autosave.discard(io);
    var sessions: [32]app.recovery.SessionName = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try app.recovery.list(io, tmp.dir, &sessions)).len);
    try std.testing.expectError(error.FileNotFound, app.recovery.read(a, io, tmp.dir, &autosave.name));
}

test "recovery rejects traversal session identifiers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.InvalidRecoverySession, app.recovery.read(a, io, tmp.dir, "../project.toml"));
}

const ui = @import("sme-ui");
const fixture = @import("sme-author-pipeline-fixture");
const media = @import("sme-media-pipeline-fixtures");
fn controller(workspace: *work.Workspace, id: u64) !*app.Controller {
    const value = try a.create(app.Controller);
    errdefer a.destroy(value);
    value.* = try app.Controller.init(workspace, id, 7, 800, 600);
    value.dispatcher.window_focused = true;
    value.focusSource();
    return value;
}
fn click(value: *app.Controller, sequence: *u64, window: u32, rect: ui.geometry.Rect) !void {
    const point: ui.geometry.Point = .{ .x = rect.x + 2, .y = rect.y + 2 };
    const down: ui.input.Event = .{ .window_id = window, .sequence = sequence.*, .timestamp_ns = sequence.*, .session_epoch = value.dispatcher.epoch, .payload = .{ .pointer_down = .{ .point = point, .button = 1, .clicks = 1 } } };
    sequence.* += 1;
    try value.handle(&down);
    const up: ui.input.Event = .{ .window_id = window, .sequence = sequence.*, .timestamp_ns = sequence.*, .session_epoch = value.dispatcher.epoch, .payload = .{ .pointer_up = .{ .point = point, .button = 1 } } };
    sequence.* += 1;
    try value.handle(&up);
}
fn setup(root: std.Io.Dir) !void {
    try root.createDir(io, "audio", .default_dir);
    try root.createDir(io, "markers", .default_dir);
    const source = try fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    try root.writeFile(io, .{ .sub_path = "project.toml", .data = source });
    try root.writeFile(io, .{ .sub_path = "audio/private-recording.wav", .data = media.src44100 });
}

test "autosave rejects another project with matching document and revision" {
    var left = std.testing.tmpDir(.{});
    defer left.cleanup();
    var right = std.testing.tmpDir(.{});
    defer right.cleanup();
    var one = work.Workspace.init(a);
    defer one.deinit();
    var two = work.Workspace.init(a);
    defer two.deinit();
    const first = try one.get(try one.create(left.dir, .{}, .{}));
    const second = try two.get(try two.create(right.dir, .{}, .{}));
    _ = try first.replace(first.revision, "left = \"draft\"");
    _ = try second.replace(second.revision, "right = \"draft\"");
    try std.testing.expectEqual(first.id, second.id);
    try std.testing.expectEqual(first.revision, second.revision);
    var save = try app.recovery.Autosave.init(io, left.dir);
    defer save.deinit(io);
    try save.save(io, first);
    try std.testing.expectError(error.RecoveryProjectMismatch, save.save(io, second));
    var held = try app.recovery.read(a, io, left.dir, &save.name);
    defer held.deinit();
    try std.testing.expectEqualStrings(first.source(), held.source);
    try std.testing.expectError(error.FileNotFound, right.dir.statFile(io, ".sme-recovery", .{}));
}

test "autosave rejects a different document at the same project revision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const first = try workspace.get(try workspace.create(tmp.dir, .{}, .{}));
    const second = try workspace.get(try workspace.create(tmp.dir, .{}, .{}));
    try std.testing.expectEqual(first.revision, second.revision);
    var save = try app.recovery.Autosave.init(io, tmp.dir);
    defer save.deinit(io);
    try save.save(io, first);
    try std.testing.expectError(error.RecoveryDocumentMismatch, save.save(io, second));
}

test "coordinator interval writes exact incomplete draft and throttles retries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    _ = try doc.replace(doc.revision, "unfinished = \"中文");
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 100, 10);
    defer model.deinit();
    try model.tick(109);
    try std.testing.expect(!model.autosave.?.payload_present);
    try model.tick(110);
    var snapshot = try app.recovery.read(a, io, tmp.dir, &model.autosave.?.name);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(doc.source(), snapshot.source);
    try std.testing.expectError(error.NonMonotonicAutosaveClock, model.tick(109));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{}));
}

test "coordinator retains workspace identity and rejects a closed document" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var one = work.Workspace.init(a);
    defer one.deinit();
    var two = work.Workspace.init(a);
    defer two.deinit();
    const id = try one.create(tmp.dir, .{}, .{});
    const other = try two.create(tmp.dir, .{}, .{});
    var model = try app.recovery_coordinator.Model.init(a, io, &one, id, 0, 10);
    defer model.deinit();
    const value = try controller(&two, other);
    defer a.destroy(value);
    try std.testing.expectError(error.RecoveryDocumentMismatch, value.attachRecovery(&model));
    try one.close(id, true);
    try std.testing.expectError(error.UnknownDocument, model.tick(10));
    try std.testing.expect(!model.autosave.?.payload_present);
}

test "startup pointer restore captures input and applies an undoable exact draft" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const doc = try workspace.get(id);
    const original = try a.dupe(u8, doc.source());
    defer a.free(original);
    _ = try doc.replace(doc.revision, "unfinished = \"中文");
    var previous = try app.recovery.Autosave.init(io, tmp.dir);
    defer previous.deinit(io);
    try previous.save(io, doc);
    _ = try doc.undo(doc.revision);
    const value = try controller(&workspace, id);
    defer a.destroy(value);
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try value.attachRecovery(&model);
    try std.testing.expect(value.modalActive());
    try std.testing.expectError(error.ModalCapture, value.action(.save));
    try std.testing.expect(value.registry.hit(.{ .x = 20, .y = 20 }) == null);
    var sequence: u64 = 1;
    try click(value, &sequence, 8, value.layout.recoveryButtons()[0]);
    try std.testing.expect(model.pendingChoice());
    try model.tick(50);
    try std.testing.expect(!model.autosave.?.payload_present);
    try click(value, &sequence, 7, value.layout.recoveryButtons()[0]);
    try std.testing.expect(!value.modalActive());
    try std.testing.expectEqualStrings("unfinished = \"中文", doc.source());
    try std.testing.expectEqualStrings(doc.source(), value.buffer.bytes());
    try std.testing.expectEqual(doc.revision, value.revision);
    try value.action(.undo);
    try std.testing.expectEqualStrings(original, doc.source());
    var retained = try app.recovery.read(a, io, tmp.dir, &previous.name);
    defer retained.deinit();
    try std.testing.expectEqualStrings("unfinished = \"中文", retained.source);
}

test "startup keep and discard choose only the held snapshot payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    var previous = try app.recovery.Autosave.init(io, tmp.dir);
    defer previous.deinit(io);
    try previous.save(io, try workspace.get(id));
    {
        var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
        defer model.deinit();
        try model.keep();
        try std.testing.expect(!model.pendingChoice());
        _ = try previous.session.statFile(io, "draft.sme-recovery", .{});
    }
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try model.discardSelected();
    try std.testing.expect(!model.pendingChoice());
    try std.testing.expectError(error.FileNotFound, previous.session.statFile(io, "draft.sme-recovery", .{}));
    _ = try previous.parent.statFile(io, &previous.name, .{});
}

test "held snapshot replacement refuses discard and preserves replacement bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    var previous = try app.recovery.Autosave.init(io, tmp.dir);
    defer previous.deinit(io);
    try previous.save(io, try workspace.get(id));
    var held = try app.recovery.Held.open(a, io, tmp.dir, previous.name);
    defer held.deinit(io);
    try previous.session.writeFile(io, .{ .sub_path = "draft.sme-recovery", .data = "replacement" });
    try std.testing.expectError(error.RecoverySnapshotChanged, held.discard(io));
    try std.testing.expectError(error.RecoverySnapshotChanged, previous.discard(io));
    const actual = try previous.session.readFileAlloc(io, "draft.sme-recovery", a, .limited(64));
    defer a.free(actual);
    try std.testing.expectEqualStrings("replacement", actual);
}

test "held session rename does not redirect deletion through its old name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    var previous = try app.recovery.Autosave.init(io, tmp.dir);
    defer previous.deinit(io);
    try previous.save(io, try workspace.get(id));
    var held = try app.recovery.Held.open(a, io, tmp.dir, previous.name);
    defer held.deinit(io);
    try previous.parent.rename(&previous.name, previous.parent, "moved", io);
    try previous.parent.createDir(io, &previous.name, .default_dir);
    const replacement = try previous.parent.openDir(io, &previous.name, .{});
    defer replacement.close(io);
    try replacement.writeFile(io, .{ .sub_path = "draft.sme-recovery", .data = "unrelated" });
    try held.discard(io);
    try std.testing.expectError(error.FileNotFound, previous.session.statFile(io, "draft.sme-recovery", .{}));
    const actual = try replacement.readFileAlloc(io, "draft.sme-recovery", a, .limited(64));
    defer a.free(actual);
    try std.testing.expectEqualStrings("unrelated", actual);
}

test "storage failure stays visible and retries only at the next interval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".sme-recovery", .data = "occupied" });
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try std.testing.expectEqual(error.UnsafeRecoveryEntry, model.failure.?);
    try model.tick(9);
    try std.testing.expectError(error.UnsafeRecoveryEntry, model.tick(10));
    try model.tick(11);
    try std.testing.expectEqual(@as(u64, 10), model.last_tick_ns);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "project.toml", .{}));
}

test "actual controller save clears restored snapshot and rejects its stale receipt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    try edit(doc);
    var previous = try app.recovery.Autosave.init(io, tmp.dir);
    defer previous.deinit(io);
    try previous.save(io, doc);
    _ = try doc.undo(doc.revision);
    const value = try controller(&workspace, id);
    defer a.destroy(value);
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try value.attachRecovery(&model);
    try value.action(.recovery_restore);
    try model.tick(10);
    try value.action(.save);
    try value.runRequested(io, .{});
    try std.testing.expect(value.status == .saved);
    const receipt = value.status.saved;
    try std.testing.expect(!doc.dirty() and model.restored == null);
    try std.testing.expect(!model.autosave.?.payload_present);
    try std.testing.expectError(error.FileNotFound, previous.session.statFile(io, "draft.sme-recovery", .{}));
    try edit(doc);
    try model.tick(20);
    try std.testing.expectError(error.StaleRecoveryCleanup, model.saved(receipt));
    var current = try app.recovery.read(a, io, tmp.dir, &model.autosave.?.name);
    defer current.deinit();
    try std.testing.expectEqualStrings(doc.source(), current.source);
}

test "dirty close cancel retains autosave and explicit discard removes its payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.create(tmp.dir, .{}, .{});
    const value = try controller(&workspace, id);
    defer a.destroy(value);
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try value.attachRecovery(&model);
    try model.tick(10);
    try value.action(.close);
    try value.action(.cancel_close);
    try std.testing.expect(model.autosave.?.payload_present and !value.quit_requested);
    try value.action(.close);
    try value.action(.discard_close);
    try std.testing.expect(value.quit_requested and !model.autosave.?.payload_present);
    try std.testing.expect((try value.document()).dirty());
}

test "clean close after undo retires only current autosave and restart preserves kept candidate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir);
    var workspace = work.Workspace.init(a);
    defer workspace.deinit();
    const id = try workspace.open(io, tmp.dir, .{});
    const doc = try workspace.get(id);
    try edit(doc);
    var kept = try app.recovery.Autosave.init(io, tmp.dir);
    defer kept.deinit(io);
    try kept.save(io, doc);
    _ = try doc.undo(doc.revision);
    const value = try controller(&workspace, id);
    defer a.destroy(value);
    var model = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 0, 10);
    defer model.deinit();
    try value.attachRecovery(&model);
    try value.action(.recovery_keep);
    try value.paste("\n# current session change\n");
    try model.tick(10);
    try std.testing.expect(model.autosave.?.payload_present);
    try value.action(.undo);
    try std.testing.expect(!doc.dirty());
    // No intervening timer tick or save receipt can hide the clean-close path.
    try value.action(.close);
    try std.testing.expect(value.quit_requested and !value.modal_close);
    try std.testing.expect(!model.autosave.?.payload_present);
    try std.testing.expectError(error.FileNotFound, model.autosave.?.session.statFile(io, "draft.sme-recovery", .{}));
    var restarted = try app.recovery_coordinator.Model.init(a, io, &workspace, id, 20, 10);
    defer restarted.deinit();
    try std.testing.expectEqual(@as(usize, 1), restarted.count);
    try std.testing.expectEqualDeep(kept.name, restarted.selected.?.name);
    var preserved = try app.recovery.read(a, io, tmp.dir, &kept.name);
    defer preserved.deinit();
    try std.testing.expectEqualStrings(preserved.source, restarted.selected.?.snapshot.source);
}
