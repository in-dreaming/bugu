//! Separate headless artifact inspector, never the GUI/semantic process entry.
const std = @import("std");
const cli = @import("sme-scene-inspect-cli");
const budget: usize = 64 * 1024 * 1024;
const Tracked = struct {
    child: std.mem.Allocator,
    // Counts only requests routed through this supplied allocator, not C/OS
    // allocation or unrelated allocator instances.
    calls: u64 = 0,
    live: usize = 0,
    peak: usize = 0,
    measuring: bool = false,
    measured_peak: usize = 0,
    limit: ?usize = null,
    budget_exhausted: bool = false,
    fn permits(self: *Tracked, old: usize, new: usize) bool {
        const limit = self.limit orelse return true;
        const retained = self.live - old;
        if (retained > limit or new > limit - retained) {
            self.budget_exhausted = true;
            return false;
        }
        return true;
    }
    fn allocator(self: *Tracked) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(self: *Tracked, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
        if (self.measuring) self.measured_peak = @max(self.measured_peak, self.live);
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(0, n)) return null;
        const result = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.grow(0, n);
        return result;
    }
    fn resize(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return false;
        if (!self.child.rawResize(mem, alignment, n, ra)) return false;
        self.grow(mem.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return null;
        const result = self.child.rawRemap(mem, alignment, n, ra) orelse return null;
        self.grow(mem.len, n);
        return result;
    }
    fn free(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.child.rawFree(mem, alignment, ra);
        self.grow(mem.len, 0);
    }
};


pub fn main(init: std.process.Init) void {
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    var arg_storage: [cli.max_argument_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&arg_storage);
    var iterator = std.process.Args.Iterator.initAllocator(init.minimal.args, fixed.allocator()) catch {
        stderr.interface.writeAll("scene-inspect: bounded argument conversion failed\n") catch {};
        std.process.exit(2);
    };
    _ = iterator.skip();
    var argv: [cli.max_arguments+1][]const u8 = undefined;
    var count: usize = 0;
    while(iterator.next()) |arg| {
        if(count == argv.len) break;
        argv[count]=arg; count+=1;
    }
    if(count==1 and std.mem.eql(u8,argv[0],"--help")) {
        iterator.deinit();
        stdout.interface.writeAll(cli.help) catch std.process.exit(1);
        stdout.interface.flush() catch std.process.exit(1);
        return;
    }
    var heap: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var tracked: Tracked=.{ .child=heap.allocator(), .limit=budget };
    var failure: cli.Failure= .{};
    var code: u8=0;
    const outcome: ?cli.Outcome=cli.run(tracked.allocator(),init.io,argv[0..count],&stdout.interface,&failure) catch |err| blk: {
        code=if(err==error.InvalidArguments) 2 else 1;
        cli.renderFailure(&stderr.interface,err,&failure) catch {};
        break :blk null;
    };
    iterator.deinit();
    const leaked=heap.deinit() == .leak;
    if(tracked.live != 0 or tracked.budget_exhausted or leaked) {
        stderr.interface.writeAll("scene-inspect: allocator cleanup/budget failure; no successful inspection marker\n") catch {};
        code=1;
    }
    if(code==0) {
        stdout.interface.print("Reader allocation released: live=0, peak={d}, supplied_limit={d}; no runtime session opened.\n",.{tracked.peak,budget}) catch std.process.exit(1);
        stdout.interface.writeAll(switch(outcome.?) {
            .inspected_artifacts_not_execution_oracle => "sme-debug-scene: INSPECTED\n",
            .recorded_failure_unverified => "sme-debug-scene: RECORDED_FAILURE_UNVERIFIED\n",
        }) catch std.process.exit(1);
    }
    stdout.interface.flush() catch {code=1;};
    stderr.interface.flush() catch {code=1;};
    if(code!=0) std.process.exit(code);
}
