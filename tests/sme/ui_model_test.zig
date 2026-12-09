const std = @import("std");
const ui = @import("sme-ui");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const textEqual = std.testing.expectEqualStrings;
test "Unicode 17 entire official extended grapheme conformance fixture" {
    for (ui.unicode.conformance.cases) |case| {
        var bytes: [256]u8 = undefined;
        var offsets: [128]usize = undefined;
        var len: usize = 0;
        for (case.codepoints, 0..) |cp, i| {
            offsets[i] = len;
            len += try std.unicode.utf8Encode(cp, bytes[len..][0..4]);
        }
        offsets[case.codepoints.len] = len;
        var it = try ui.unicode.Iterator.init(bytes[0..len]);
        for (case.breaks) |b| try equal(@as(?usize, offsets[b]), it.next());
        try equal(@as(?usize, null), it.next());
    }
}
test "UTF8 editor selection grapheme deletion combining emoji and CJK" {
    var b: ui.text.Buffer(128) = .{};
    try b.set("a\u{301}中文👩‍👩‍👧‍👦");
    try b.erase(true);
    try textEqual("a\u{301}中文", b.bytes());
    try b.setSelection(.{ .anchor = 3, .caret = 6 });
    try b.insert("X");
    try textEqual("a\u{301}X文", b.bytes());
    try std.testing.expectError(error.InvalidSelection, b.setSelection(.{ .anchor = 1, .caret = 1 }));
    try b.set("a");
    try b.insert("\u{301}");
    try equal(@as(usize, 3), b.selection.caret);
    try b.erase(true);
    try equal(@as(usize, 0), b.len);
}
test "text mutation is atomic on invalid UTF8 capacity and aliased input" {
    var b: ui.text.Buffer(6) = .{};
    try b.set("abc");
    try b.insert(b.bytes());
    try textEqual("abcabc", b.bytes());
    try std.testing.expectError(error.BufferFull, b.insert("x"));
    try textEqual("abcabc", b.bytes());
    try std.testing.expectError(error.InvalidUtf8, b.set("\xff"));
    try textEqual("abcabc", b.bytes());
    try std.testing.expectError(error.EmbeddedNul, b.insert("\x00"));
}
test "multiline navigation selection clipboard transaction" {
    var b: ui.text.Buffer(128) = .{};
    try b.set("abc\n中文\nxyz");
    b.move(.home, false);
    b.move(.up, false);
    try equal(@as(usize, 4), b.selection.caret);
    b.move(.right, false);
    try equal(@as(usize, 7), b.selection.caret);
    b.move(.down, true);
    try equal(@as(usize, 12), b.selection.caret);
    var out: [128]u8 = undefined;
    const copied = try b.copy(&out);
    const selection = b.selection;
    try b.finishCut(selection, copied);
    try textEqual("abc\n中yz", b.bytes());
}
fn event(seq: u64, epoch: u64, payload: @FieldType(ui.input.Event, "payload")) ui.input.Event {
    return .{ .window_id = 1, .timestamp_ns = 100 + seq, .sequence = seq, .session_epoch = epoch, .payload = payload };
}
test "IME preedit is separate commit is exactly once observed sequence" {
    var d = try ui.dispatch.Dispatcher.init(1);
    var b: ui.text.Buffer(128) = .{};
    var e = event(1, 0, .{ .focus = true });
    _ = try d.dispatch(&e, &b);
    _ = d.focus(7);
    try d.beginSession(7, 100, .initial);
    var pre = try ui.input.Text.init("中文");
    pre.start_codepoint = 1;
    pre.length_codepoint = 1;
    e = event(2, d.epoch, .{ .composition = pre });
    _ = try d.dispatch(&e, &b);
    try equal(@as(usize, 0), b.len);
    try expect(!d.shortcutsAllowed());
    e = event(3, d.epoch, .{ .commit = try ui.input.Text.init("中文") });
    try equal(.document_changed, try d.dispatch(&e, &b));
    try equal(.ignored, try d.dispatch(&e, &b));
    try textEqual("中文", b.bytes());
    try expect(d.shortcutsAllowed());
    e.sequence = 4;
    _ = try d.dispatch(&e, &b);
    try textEqual("中文中文", b.bytes());
}
test "focus loss cancels preedit capture and gates stale/late native sessions" {
    var d = try ui.dispatch.Dispatcher.init(1);
    var b: ui.text.Buffer(128) = .{};
    var e = event(1, 0, .{ .focus = true });
    _ = try d.dispatch(&e, &b);
    _ = d.focus(7);
    try d.beginSession(7, 100, .initial);
    const old = d.epoch;
    try d.confirmCapture(7, true);
    e = event(2, old, .{ .composition = try ui.input.Text.init("中文") });
    _ = try d.dispatch(&e, &b);
    e = event(3, old, .{ .focus = false });
    _ = try d.dispatch(&e, &b);
    try expect(!d.composition.active and d.captured == null and !d.text_active);
    const effects = d.takeEffects();
    try expect(effects.stop_text and effects.cancel_native_composition and effects.release_native_capture);
    e = event(4, old, .{ .commit = try ui.input.Text.init("中文") });
    try equal(.ignored, try d.dispatch(&e, &b));
    e = event(5, 0, .{ .focus = true });
    _ = try d.dispatch(&e, &b);
    _ = d.focus(8);
    try std.testing.expectError(error.NativeClosureUnverified, d.beginSession(8, 105, .initial));
    // Test-only proof exercises model epochs; no assertion of actual native closure.
    try d.beginSession(8, 105, .verified_native_close);
    e = event(6, old, .{ .commit = try ui.input.Text.init("中文") });
    try equal(.ignored, try d.dispatch(&e, &b));
    try equal(@as(usize, 0), b.len);
}
test "bounded queue overflow faults whole stream and explicit reset" {
    var q: ui.input.Queue(2) = .{};
    try q.push(event(1, 0, .{ .focus = true }));
    try q.push(event(2, 0, .{ .focus = false }));
    try std.testing.expectError(error.QueueFull, q.push(event(3, 0, .{ .focus = true })));
    try expect(q.pop() == null);
    try std.testing.expectError(error.InputFaulted, q.push(event(4, 0, .{ .close = {} })));
    q.reset();
    try q.push(event(5, 0, .{ .close = {} }));
    try equal(@as(u64, 5), q.pop().?.sequence);
}
test "DPI ratios distinct from content scale and widgets have explicit bounds" {
    const m = try ui.geometry.Metrics.init(.{ .x = 100, .y = 50 }, .{ .x = 200, .y = 150 }, 1.25);
    const p = try m.toPhysical(.{ .x = 10, .y = 10 });
    try equal(@as(f32, 20), p.x);
    try equal(@as(f32, 30), p.y);
    try std.testing.expectError(error.InvalidMetrics, ui.geometry.Metrics.init(.{ .x = 0, .y = 1 }, .{ .x = 2, .y = 2 }, 1));
    var r: ui.widgets.Registry(2) = .{};
    try r.add(.{ .id = 1, .rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 } });
    try r.add(.{ .id = 2, .rect = .{ .x = 5, .y = 5, .w = 10, .h = 10 } });
    try equal(@as(?u64, 2), r.hit(.{ .x = 7, .y = 7 }));
    try equal(@as(?u64, 2), r.nextFocus(1, false));
    try std.testing.expectError(error.DuplicateWidget, r.add(.{ .id = 1, .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }));
    var slider = try ui.widgets.Slider.init(0, 10, 5);
    try std.testing.expectError(error.CaptureRequired, slider.begin(false));
    try slider.begin(true);
    try slider.drag(99, .{ .x = 0, .y = 0, .w = 10, .h = 1 });
    try equal(@as(f32, 10), slider.value);
    slider.cancel();
    var button: ui.widgets.Button = .{};
    try expect(button.down(true, true));
    try expect(button.up(true, true));
    try expect(!button.up(true, true));
}
test "text box cut preserves selection on clipboard failure and composition suppresses commands" {
    const Clipboard = struct {
        fn fail(_: []const u8) error{ClipboardUnavailable}!void {
            return error.ClipboardUnavailable;
        }
        fn read(out: []u8) ![]const u8 {
            @memcpy(out[0..3], "xyz");
            return out[0..3];
        }
    };
    var b: ui.textbox.TextBox(32) = .{};
    try b.buffer.set("abc");
    b.buffer.selectAll();
    var d = try ui.dispatch.Dispatcher.init(1);
    var scratch: [32]u8 = undefined;
    try std.testing.expectError(error.ClipboardUnavailable, b.cut(&d, &scratch, Clipboard.fail));
    try textEqual("abc", b.buffer.bytes());
    try b.paste(&d, &scratch, Clipboard.read);
    try textEqual("xyz", b.buffer.bytes());
    try d.composition.update("中", 0, 1);
    try std.testing.expectError(error.CompositionActive, b.command(&d, .backspace));
    try textEqual("xyz", b.buffer.bytes());
}
test "composition range failures and text capacity failures preserve preedit/document" {
    var comp: ui.text.Composition = .{};
    try comp.update("中文", 0, 2);
    try std.testing.expectError(error.InvalidCompositionRange, comp.update("中文", 1, 2));
    try textEqual("中文", comp.bytes());
    var d = try ui.dispatch.Dispatcher.init(1);
    d.window_focused = true;
    _ = d.focus(1);
    try d.beginSession(1, 100, .initial);
    var b: ui.text.Buffer(3) = .{};
    try b.set("abc");
    var e = event(1, d.epoch, .{ .composition = try ui.input.Text.init("中") });
    _ = try d.dispatch(&e, &b);
    e = event(2, d.epoch, .{ .commit = try ui.input.Text.init("中") });
    try std.testing.expectError(error.BufferFull, d.dispatch(&e, &b));
    try textEqual("abc", b.bytes());
    try expect(d.composition.active);
    try equal(@as(u64, 1), d.last_sequence);
}
test "extreme finite slider rectangle and DPI arithmetic never emits nonfinite values" {
    const max = std.math.floatMax(f32);
    var slider = try ui.widgets.Slider.init(-max, max, 0);
    try slider.begin(true);
    try slider.drag(0, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
    try equal(-max, slider.value);
    try slider.drag(0.5, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
    try equal(@as(f32, 0), slider.value);
    try slider.drag(1, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
    try equal(max, slider.value);
    try slider.adjust(max, false);
    try equal(max, slider.value);
    try expect(!(ui.geometry.Rect{ .x = max, .y = 0, .w = max, .h = 1 }).valid());
    const metrics = try ui.geometry.Metrics.init(.{ .x = 1, .y = 1 }, .{ .x = max, .y = max }, 1);
    try std.testing.expectError(error.CoordinateOverflow, metrics.toPhysical(.{ .x = max, .y = 1 }));
    const identity = try ui.geometry.Metrics.init(.{ .x = max, .y = max }, .{ .x = max, .y = max }, 1);
    try equal(max, (try identity.toPhysical(.{ .x = max, .y = max })).x);
}
test "base profile explicit memory bounds and long-line navigation" {
    try expect(@sizeOf(ui.input.Queue(ui.profile.queue_events)) <= 1100 * 1024);
    try expect(@sizeOf(ui.text.Buffer(ui.profile.document_bytes)) <= ui.profile.document_bytes + 64);
    var b: ui.text.Buffer(ui.profile.document_bytes) = .{};
    var bytes: [ui.profile.document_bytes]u8 = undefined;
    @memset(&bytes, 'a');
    bytes[bytes.len / 2] = '\n';
    try b.set(&bytes);
    b.move(.up, false);
    try equal(@as(usize, bytes.len / 2 - 1), b.selection.caret);
}
test "composition key repeat remains suppressed through commit until key release" {
    var d = try ui.dispatch.Dispatcher.init(1);
    d.window_focused = true;
    _ = d.focus(1);
    try d.beginSession(1, 100, .initial);
    var b: ui.text.Buffer(32) = .{};
    var e = event(1, d.epoch, .{ .composition = try ui.input.Text.init("中") });
    _ = try d.dispatch(&e, &b);
    e = event(2, d.epoch, .{ .key = .{ .code = 13, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try equal(.shortcut_suppressed, try d.dispatch(&e, &b));
    e = event(3, d.epoch, .{ .commit = try ui.input.Text.init("中") });
    _ = try d.dispatch(&e, &b);
    e = event(4, d.epoch, .{ .key = .{ .code = 13, .scan = 40, .modifiers = .{}, .down = true, .repeat = true } });
    try equal(.shortcut_suppressed, try d.dispatch(&e, &b));
    e = event(5, d.epoch, .{ .key = .{ .code = 13, .scan = 40, .modifiers = .{}, .down = false, .repeat = false } });
    try equal(.shortcut_suppressed, try d.dispatch(&e, &b));
    e = event(6, d.epoch, .{ .key = .{ .code = 13, .scan = 40, .modifiers = .{}, .down = true, .repeat = false } });
    try equal(.handled, try d.dispatch(&e, &b));
    try textEqual("中", b.bytes());
}
