//! Standalone read-only scene artifact inspector. No runtime/Worker/transport.
const std = @import("std");
const builtin = @import("builtin");
pub const scene = @import("sme-debug-model").scene;
pub const max_arguments = 7;
pub const max_argument_bytes = 16384;
pub const max_input_bytes = 32 * 1024 * 1024;
pub const Options = struct { mode: enum { inspect, diagnostic }, bundle: ?[]const u8 = null, output: ?[]const u8 = null, report: ?[]const u8 = null, action: ?u32 = null };
pub const Failure = struct {
    file: [8192]u8 = @splat(0), file_len: usize = 0,
    model: scene.Diagnostic = .{},
    validation_inputs: bool = false,
    bundle_input: [4096]u8 = @splat(0), bundle_len: usize = 0,
    output_input: [4096]u8 = @splat(0), output_len: usize = 0,
    fn compound(self: *Failure, bundle_path: []const u8, output_path: []const u8) void {
        // Both paths already passed the 4096-byte absolute-path grammar.
        @memcpy(self.bundle_input[0..bundle_path.len], bundle_path);
        @memcpy(self.output_input[0..output_path.len], output_path);
        self.bundle_len = bundle_path.len; self.output_len = output_path.len;
        self.validation_inputs = true;
    }
    pub fn path(self: *const Failure) []const u8 { return self.file[0..self.file_len]; }
    fn set(self: *Failure, root: []const u8, name: []const u8) void {
        const value = if (name.len == 0) std.fmt.bufPrint(&self.file, "{s}", .{root}) else std.fmt.bufPrint(&self.file, "{s}/{s}", .{root,name});
        self.file_len = (value catch unreachable).len;
    }
};
pub const Outcome = enum { inspected_artifacts_not_execution_oracle, recorded_failure_unverified };
pub const help = "sme-debug-scene inspect --bundle ABS --output ABS [--action ID]\nsme-debug-scene diagnostic --report ABS\nRead-only artifacts; no playback, replay, PCM oracle or current-runtime cleanup claim.\n";
fn safeAbsolute(path: []const u8) bool {
    if (path.len < 2 or path.len > 4096 or path[0] != '/' or path[path.len-1] == '/') return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 255 or std.mem.eql(u8,part,".") or std.mem.eql(u8,part,"..")) return false;
        for (part) |byte| if (byte < 32 or byte == 127 or byte == '\\') return false;
    }
    return std.unicode.utf8ValidateSlice(path);
}
pub fn parse(args: []const []const u8) !Options {
    if (args.len == 0 or args.len > max_arguments) return error.InvalidArguments;
    var size: usize = 0;
    for (args) |arg| { size = try std.math.add(usize,size,arg.len); if (size > max_argument_bytes) return error.InvalidArguments; }
    if (std.mem.eql(u8,args[0],"diagnostic")) {
        if (args.len != 3 or !std.mem.eql(u8,args[1],"--report") or !safeAbsolute(args[2])) return error.InvalidArguments;
        return .{ .mode = .diagnostic, .report = args[2] };
    }
    if (!std.mem.eql(u8,args[0],"inspect") or (args.len != 5 and args.len != 7)) return error.InvalidArguments;
    var result: Options = .{ .mode = .inspect };
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const key = args[i]; const value = args[i+1];
        if (std.mem.eql(u8,key,"--bundle")) {
            if (result.bundle != null or !safeAbsolute(value)) return error.InvalidArguments;
            result.bundle = value;
        } else if (std.mem.eql(u8,key,"--output")) {
            if (result.output != null or !safeAbsolute(value)) return error.InvalidArguments;
            result.output = value;
        } else if (std.mem.eql(u8,key,"--action")) {
            if (result.action != null or value.len == 0) return error.InvalidArguments;
            for (value) |byte| if (byte < '0' or byte > '9') return error.InvalidArguments;
            const action = std.fmt.parseInt(u32,value,10) catch return error.InvalidArguments;
            if (action == 0) return error.InvalidArguments;
            result.action = action;
        } else return error.InvalidArguments;
    }
    if (result.bundle == null or result.output == null) return error.InvalidArguments;
    return result;
}
fn openDir(io: std.Io, path: []const u8) !std.Io.Dir {
    if (!safeAbsolute(path)) return error.InvalidArguments;
    var current = try std.Io.Dir.cwd().openDir(io,"/",.{ .follow_symlinks=false,.iterate=true });
    errdefer current.close(io);
    var parts=std.mem.splitScalar(u8,path[1..],'/');
    while(parts.next()) |part| {
        const next=try current.openDir(io,part,.{ .follow_symlinks=false,.iterate=true });
        current.close(io); current=next;
    }
    return current;
}
fn openLeaf(dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (builtin.os.tag == .windows) return error.UnsupportedOperation;
    if (comptime @hasField(std.posix.O,"NONBLOCK") and @hasField(std.posix.O,"NOFOLLOW")) {
        var flags: std.posix.O=.{ .ACCMODE=.RDONLY,.NONBLOCK=true,.NOFOLLOW=true };
        if (@hasField(std.posix.O,"CLOEXEC")) flags.CLOEXEC=true;
        if (@hasField(std.posix.O,"NOCTTY")) flags.NOCTTY=true;
        return .{ .handle=try std.posix.openat(dir.handle,name,flags,0),.flags=.{ .nonblocking=true } };
    } else return error.UnsupportedOperation;
}
fn inventory(io: std.Io, dir: std.Io.Dir, names: []const []const u8, path: []const u8, failure: *Failure) !void {
    var seen: u8=0; var iterator=dir.iterate();
    while(try iterator.next(io)) |entry| {
        failure.set(path,entry.name);
        const index = for(names,0..) |name,i| { if(std.mem.eql(u8,name,entry.name)) break i; } else return error.UnexpectedArtifact;
        const bit=@as(u8,1)<<@as(u3,@intCast(index));
        if(seen&bit != 0) return error.DuplicateArtifact;
        seen|=bit;
        const file=try openLeaf(dir,entry.name); defer file.close(io);
        if((try file.stat(io)).kind != .file) return error.InvalidInputFile;
    }
    failure.set(path,"");
    if(seen != (@as(u8,1)<<@as(u3,@intCast(names.len)))-1) {
        for(names,0..) |name,i| if(seen & (@as(u8,1)<<@as(u3,@intCast(i))) == 0) { failure.set(path,name); break; };
        return error.MissingArtifact;
    }
}
fn readAt(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, limit: usize, total: *usize) ![]u8 {
    const file=try openLeaf(dir,name); defer file.close(io);
    const before=try file.stat(io);
    if(before.kind != .file) return error.InvalidInputFile;
    if(before.size > limit or before.size > max_input_bytes-total.*) return error.InputBudgetExceeded;
    var reader=file.reader(io,&.{});
    const bytes=try reader.interface.allocRemaining(a,.limited(limit+1)); errdefer a.free(bytes);
    const after=try file.stat(io);
    if(bytes.len > limit or after.kind != .file or after.size != before.size or after.inode != before.inode or !std.meta.eql(after.mtime,before.mtime) or !std.meta.eql(after.ctime,before.ctime) or bytes.len != before.size) return error.InputChangedDuringRead;
    if(bytes.len > max_input_bytes-total.*) return error.InputBudgetExceeded;
    total.* += bytes.len;
    return bytes;
}
/// Quotes every user/report string; no terminal escape or control byte is emitted.
pub fn escaped(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    for(text) |byte| {
        if(byte >= 32 and byte < 127 and byte != '"' and byte != '\\') try writer.writeByte(byte)
        else try writer.print("\\x{x:0>2}",.{byte});
    }
    try writer.writeByte('"');
}
pub fn run(a: std.mem.Allocator, io: std.Io, args: []const []const u8, writer: *std.Io.Writer, failure: *Failure) !Outcome {
    failure.*= .{};
    const options=try parse(args);
    var total: usize=0;
    if(options.mode == .diagnostic) {
        const path=options.report.?; failure.set(path,"");
        const slash=std.mem.lastIndexOfScalar(u8,path,'/').?;
        // A filesystem-root report is allowed, but no arbitrary root directory inventory is required.
        const dir=if(slash==0) try std.Io.Dir.cwd().openDir(io,"/",.{ .follow_symlinks=false }) else try openDir(io,path[0..slash]);
        defer dir.close(io);
        const bytes=try readAt(a,io,dir,path[slash+1..],1024*1024,&total); defer a.free(bytes);
        var model: scene.Model= .{}; defer model.deinit();
        try model.openDiagnostic(a,bytes,&failure.model);
        try renderDiagnostic(&model,writer);
        return .recorded_failure_unverified;
    }
    const bank_names=[_] []const u8{"bank.smebank","manifest.json","scene-script.json"};
    const output_names=[_] []const u8{"artifacts.json","report.json","script.json","bundle-manifest.json","output.wav"};
    failure.set(options.bundle.?,"");
    const bankdir=try openDir(io,options.bundle.?); defer bankdir.close(io);
    try inventory(io,bankdir,&bank_names,options.bundle.?,failure);
    failure.set(options.output.?,"");
    const outdir=try openDir(io,options.output.?); defer outdir.close(io);
    try inventory(io,outdir,&output_names,options.output.?,failure);
    var data: [8][]u8=undefined; var count: usize=0;
    defer for(data[0..count]) |bytes| a.free(bytes);
    for(bank_names,[_]usize{16*1024*1024,64*1024,16*1024}) |name,cap| {
        failure.set(options.bundle.?,name); data[count]=try readAt(a,io,bankdir,name,cap,&total); count+=1;
    }
    const output_start=total;
    for(output_names,[_]usize{64*1024,1024*1024,16*1024,64*1024,8*1024*1024}) |name,cap| {
        failure.set(options.output.?,name); data[count]=try readAt(a,io,outdir,name,cap,&total); count+=1;
        if(total-output_start > 8*1024*1024) return error.OutputBudgetExceeded;
    }
    try inventory(io,bankdir,&bank_names,options.bundle.?,failure);
    try inventory(io,outdir,&output_names,options.output.?,failure);
    failure.set(options.output.?,"");
    var model: scene.Model= .{}; defer model.deinit();
    failure.compound(options.bundle.?,options.output.?);
    try model.open(a,.{ .bank=data[0],.manifest=data[1],.script=data[2],.artifacts=data[3],.report=data[4],.output_script=data[5],.output_manifest=data[6],.wav=data[7] },&failure.model);
    try renderInspect(&model,options.action,writer);
    return .inspected_artifacts_not_execution_oracle;
}

fn optionalNumber(writer: *std.Io.Writer, value: ?u64) !void {
    if(value) |number| try writer.print("{d}",.{number}) else try writer.writeAll("unknown");
}
fn optionalText(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if(value) |text| try escaped(writer,text) else try writer.writeAll("unknown");
}
pub fn renderFailure(writer: *std.Io.Writer, err: anyerror, failure: *const Failure) !void {
    try writer.writeAll("scene-inspect error="); try escaped(writer,@errorName(err));
    if (failure.validation_inputs) {
        try writer.writeAll(" inputs(bundle="); try escaped(writer,failure.bundle_input[0..failure.bundle_len]);
        try writer.writeAll(", output="); try escaped(writer,failure.output_input[0..failure.output_len]);
        try writer.writeByte(')');
    } else {
        try writer.writeAll(" file="); try escaped(writer,failure.path());
    }
    try writer.writeAll(" field="); try escaped(writer,failure.model.path());
    try writer.writeAll(" reason="); try escaped(writer,failure.model.code);
    try writer.writeAll("; no verified scene result\n");
}
fn renderDiagnostic(model: *const scene.Model, writer: *std.Io.Writer) !void {
    const summary=model.summary() orelse return error.MissingModelSummary;
    try writer.writeAll("Recorded failure report (unverified; not an authenticated execution record)\nrecorded_result=");
    try escaped(writer,summary.result);
    try writer.writeAll(" recorded_error_name="); try optionalText(writer,summary.error_name);
    try writer.writeAll(" recorded_cleanup_error="); try optionalText(writer,summary.cleanup_error);
    try writer.writeAll("\nrecorded_field="); try optionalText(writer,summary.diagnostic_field);
    try writer.writeAll(" recorded_code="); try optionalText(writer,summary.diagnostic_code);
    try writer.writeAll("\nbank_identity=unverified artifact_integrity=unverified cleanup=unknown\nNo current runtime was queried. No playback, replay, PCM comparison, join or release was performed by this reader.\n");
}
fn requestLine(writer: *std.Io.Writer, action: scene.ActionRow, request: scene.RequestRow) !void {
    try writer.print("action={d} operation={s} scene=",.{action.action_id,@tagName(action.operation)});
    if(action.scene_label) |label| try escaped(writer,label) else try writer.writeAll("none");
    try writer.writeAll(" state_id="); try optionalNumber(writer,action.state_id);
    try writer.print(" requested_at={d} deadline={d} request_id={d} submitted={d} accepted_count={d} accepted_tick=",.{action.at_frame,action.deadline_frame,request.request_id,request.submitted_frame,request.accepted_count});
    try optionalNumber(writer,request.accepted_control_tick);
    try writer.writeAll(" accepted_frame="); try optionalNumber(writer,request.accepted_render_frame);
    try writer.writeAll(" terminal="); try optionalText(writer,request.terminal);
    try writer.writeAll(" effective="); try optionalNumber(writer,request.effective_frame);
    try writer.writeAll(" observed_terminal="); try optionalNumber(writer,request.terminal_observed_frame);
    try writer.writeAll(" settled_observation="); try optionalNumber(writer,request.settled_frame);
    try writer.writeByte('\n');
}
fn renderInspect(model: *const scene.Model, selected: ?u32, writer: *std.Io.Writer) !void {
    if(selected) |id| if(model.actionById(id)==null or model.requestByActionId(id)==null) return error.ActionNotFound;
    const summary=model.summary() orelse return error.MissingModelSummary;
    const report=model.report() orelse return error.MissingModelSummary;
    try writer.writeAll("Scene artifacts: byte/hash bindings verified; NOT an execution, authenticity or PCM oracle\nrecorded_result=");
    try escaped(writer,summary.result);
    try writer.print(" rendered_frames={d} actions={d} accepted={d} terminal={d} transitions={d}\n",.{summary.rendered_frames,summary.completed_actions,summary.accepted_count,summary.terminal_count,summary.transition_count});
    try writer.writeAll("Scenes (resolved from the inspected bank and manifest):\n");
    for(0..4) |i| {
        const row=model.sceneAt(i) orelse return error.MissingScene;
        try writer.print("scene[{d}] label=",.{i}); try escaped(writer,row.label);
        try writer.writeAll(" state="); try escaped(writer,row.state_name);
        try writer.print(" state_id={d} segment_id={d} transition=",.{row.state_id,row.segment_id});
        try escaped(writer,row.transition_name); try writer.print(" transition_id={d}\n",.{row.transition_id});
    }
    try writer.writeAll("Actions (frames are separate recorded facts, not interchangeable timestamps):\n");
    for(0..summary.completed_actions) |i| {
        const action=model.actionAt(i) orelse return error.MissingAction;
        const request=model.requestByActionId(action.action_id) orelse return error.MissingRequest;
        try requestLine(writer,action,request);
    }
    if(selected) |id| {
        const request=model.requestByActionId(id).?;
        try writer.print("Action detail: action={d} bank_context={d} asset_generation={d} input_order=",.{id,request.bank_context,request.asset_generation});
        try optionalNumber(writer,request.input_order); try writer.writeByte('\n');
        var found=false;
        for(0..model.transitionCount()) |i| {
            const row=model.transitionAt(i).?;
            if(row.request_id != request.request_id) continue;
            found=true;
            try writer.print("transition request_id={d} from_state={d} to_state={d} source_segment={d} target_segment={d} onset={d} overlap_frames={d} settled_observation={d} retired_groups_at_onset={d} settled_window_count={d}\n",.{row.request_id,row.from_state,row.to_state,row.source_segment,row.target_segment,row.onset_frame,row.overlap_frames,row.settled_frame,row.retired_groups_at_onset,row.settled_window_count});
        }
        if(!found) try writer.writeAll("transition=not_applicable (no corresponding transition row)\n");
    }
    try writer.writeAll("Recorded cleanup observations (not reader activity or current runtime status):\n");
    if(summary.cleanup == .not_observed) {
        try writer.writeAll("cleanup=unknown (not observed)\n");
    } else {
        try writer.print("cleanup={s} worker_started={any} worker_joined={any} session_closed={any} provider_opened={d} provider_closed={d} provider_live={d} provider_destroyed={any} sample_leases={d} live_instances={d}\n",.{@tagName(summary.cleanup),summary.worker_started,summary.worker_joined,summary.session_closed,summary.provider_opened,summary.provider_closed,summary.provider_live,report.provider_destroyed,report.shutdown_sample_leases,report.shutdown_live_instances});
    }
    try writer.print("peak_instances={d} peak_windows={d} host_completion_count={d} host_completion_dropped={d} host_completion_observation_complete={any}\n",.{summary.peak_instances,summary.peak_windows,report.host_completion_count,report.host_completion_dropped,report.host_completion_observation_complete});
    try writer.writeAll("Settled observations are not separate resource-retired receipts; host completions are not attributed to actions here.\nNo runtime, Worker, device, socket, playback, replay or PCM oracle was started.\n");
}
