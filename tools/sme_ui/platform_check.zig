//! Compile-only harness for every platform adapter operation. Not a native smoke.
const ui = @import("sme-ui");
const platform = @import("sme-ui-platform");
const gpu = @import("gpu_adapter");
export fn sme_ui_platform_api_check(window: gpu.c.GpuWindow, buffer: [*]u8, len: usize) c_int {
    var adapter = platform.Adapter.init(window) catch return 1;
    var dispatch = ui.dispatch.Dispatcher.init(adapter.window_id) catch return 2;
    dispatch.window_focused = true;
    _ = dispatch.focus(1);
    adapter.startText(&dispatch, 1, 1) catch return 3;
    _ = adapter.poll(dispatch.epoch) catch return 4;
    var events: ui.input.Queue(2) = .{};
    _ = adapter.pump(&events, &dispatch, 2) catch return 11;
    adapter.capture(&dispatch, 1) catch return 5;
    adapter.setCaret(.{ .x = 1, .y = 1, .w = 12, .h = 16 }, 2) catch return 6;
    _ = adapter.metrics() catch return 7;
    _ = dispatch.stopSession();
    adapter.applyEffects(&dispatch) catch return 8;
    _ = platform.clipboardRead(buffer[0..len]) catch return 9;
    platform.clipboardWrite("SME smoke") catch return 10;
    return 0;
}
