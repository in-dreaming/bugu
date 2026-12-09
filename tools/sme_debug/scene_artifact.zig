//! Owned, read-only scene-run artifact inspection. No runtime, Worker, trace,
//! replay, PCM decoding, or claim of execution/author authenticity.
const std = @import("std");
const bundle = @import("sme-scene-bundle");
const script_host = @import("sme-scene-script-host");
pub const max_input_bytes: usize = 32 * 1024 * 1024;
pub const max_owned_bytes: usize = 64 * 1024 * 1024;
pub const max_report_bytes: usize = 1024 * 1024;
pub const Inputs = struct { bank: []const u8, manifest: []const u8, script: []const u8, artifacts: []const u8, report: []const u8, output_script: []const u8, output_manifest: []const u8, wav: []const u8 };
pub const State = enum { empty, verified_artifacts_not_execution_oracle, recorded_failure_unverified, rejected };
pub const Issue = enum { incomplete, incompatible, malformed, integrity, ordering, capacity, allocation };
pub const Diagnostic = bundle.Diagnostic;
pub const Operation = enum { start, state, stop };
pub const RequestRow = struct {
    action_id: u32, request_id: u64, operation: Operation, submitted_frame: u64,
    bank_context: u64, asset_generation: u64, accepted_count: usize,
    accepted_control_tick: ?u64, accepted_render_frame: ?u64, terminal: ?[]const u8,
    terminal_observed_frame: ?u64, effective_frame: ?u64, input_order: ?u64, settled_frame: ?u64,
};
pub const TransitionRow = struct { request_id: u64, from_state: u64, to_state: u64, source_segment: u64, target_segment: u64, onset_frame: u64, settled_frame: u64, overlap_frames: u32, retired_groups_at_onset: u32, settled_window_count: u32 };
pub const StageRow = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
pub const Completion = struct { instance: struct { index: u16, generation: u16 }, reason: enum { finished, stopped, stolen, rejected } };
pub const Metrics = struct { sample_count: usize, finite: bool, peak: f64, rms: f64, clipped_samples: usize, nonzero_samples: usize };
pub const Warnings = struct { silent_or_low_rms: bool, clipped_samples: bool, peak_instances_below_eight: bool, peak_windows_below_eight: bool };
/// Exact current report schema. Public for schema fixtures, not a model install
/// API. All retained strings/rows are parsed with alloc_always and owned.
pub const Report = struct {
    schema: []const u8, result: []const u8, error_name: ?[]const u8, cleanup_error: ?[]const u8,
    overlap_frames: u32, peak_music_instances: u32, peak_stream_windows: u32,
    provider_binds: usize, provider_unbound: usize, provider_opened: usize, provider_closed: usize,
    provider_read_attempts: usize, provider_live: usize, provider_destroyed: bool,
    bank_sha256: []const u8, content_sha256: []const u8, platform_profile_sha256: []const u8,
    output_sha256: ?[]const u8, rendered_frames: u64, sample_rate: u32, channels: u32,
    same_bank: bool, same_session: bool, script_sha256: []const u8, bundle_manifest_sha256: ?[]const u8,
    bundle_validation: ?Diagnostic, content_metadata_observed: bool,
    resolved_state_ids: [4]u64, resolved_transition_ids: [4]u64, resolved_segment_ids: [4]u64,
    resolved_sources: ?[16]bundle.Source, script_actions_completed: usize,
    stages: []const StageRow, transitions: []const TransitionRow, requests: []const RequestRow,
    request_accepted: usize, request_terminal: usize, worker_started: bool, worker_joined: bool,
    session_closed: bool, shutdown_resources_observed: bool, shutdown_sample_leases: u64,
    shutdown_live_instances: u64, host_completion_dropped: u64, cleanup_stage: []const u8,
    sfx_absence_observed: bool, host_completions: []const Completion, host_completion_count: usize,
    host_completion_observation_complete: bool, host_completion_capacity_reached: bool,
    host_completion_loss_exhausted: bool, worker_calls: usize, control_ticks: usize, render_quanta: usize,
    requested_allocator_peak_before_artifact_bytes: usize, requested_allocator_limit_bytes: usize,
    allocator_observation: []const u8, max_render_frames: u32, max_worker_calls: usize,
    max_control_ticks: usize, output_budget_bytes: usize, wall_budget_seconds: u32,
    metrics: Metrics, warnings: Warnings, oracle_scope: []const u8,
};
pub const Cleanup = enum { not_observed, observed_clean, observed_nonzero };
pub const Summary = struct {
    result: []const u8, error_name: ?[]const u8, cleanup_error: ?[]const u8,
    diagnostic_field: ?[]const u8, diagnostic_code: ?[]const u8,
    rendered_frames: u64, request_count: usize, transition_count: usize,
    accepted_count: usize, terminal_count: usize, completed_actions: usize,
    worker_started: bool, worker_joined: bool, session_closed: bool, cleanup: Cleanup,
    provider_opened: usize, provider_closed: usize, provider_live: usize,
    peak_instances: u32, peak_windows: u32, artifact_integrity_verified: bool,
    runtime_oracle_executed: bool = false, source_names_observed: bool,
};
pub const SceneRow = struct { label: []const u8, state_name: []const u8, state_id: u64, segment_id: u64, transition_name: []const u8, transition_id: u64 };
pub const ActionRow = struct { action_id: u32, operation: Operation, at_frame: u64, deadline_frame: u64, scene_label: ?[]const u8, state_id: ?u64 };
const File = struct { name: []const u8, bytes: usize, sha256: []const u8 };
const Artifacts = struct { schema: []const u8, result: []const u8, files: []const File, listed_bytes: usize, output_budget_bytes: usize, self_hash_excluded: bool };

fn fail(diag: ?*Diagnostic, path: []const u8, code: []const u8) error{InvalidSceneArtifact} {
    if (diag) |d| { d.* = .{}; d.len = @min(path.len, d.field.len); @memcpy(d.field[0..d.len], path[0..d.len]); d.code = code; }
    return error.InvalidSceneArtifact;
}
fn same(a: []const u8, b: []const u8) bool { return std.mem.eql(u8, a, b); }
fn text(value: []const u8, cap: usize) bool {
    if (value.len == 0 or value.len > cap or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn hashValid(value: []const u8) bool { if (value.len != 64) return false; for (value) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false; return true; }

// Stable heap owner, never allocator.ptr=&movableModel. All parser/bank temporary
// and retained allocations use this caller-backed hard requested-byte budget.
const Owner = struct {
    backing: std.mem.Allocator, used: usize = 0, peak: usize = 0,
    parsed_report: ?std.json.Parsed(Report) = null,
    parsed_manifest: ?std.json.Parsed(bundle.Manifest) = null,
    program: ?script_host.Program = null,
    fn allocator(self: *Owner) std.mem.Allocator { return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } }; }
    fn reserve(self: *Owner, amount: usize) bool { if (amount > max_owned_bytes or self.used > max_owned_bytes - amount) return false; self.used += amount; self.peak = @max(self.peak,self.used); return true; }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Owner = @ptrCast(@alignCast(raw)); if (!self.reserve(len)) return null;
        return self.backing.rawAlloc(len,alignment,ra) orelse blk: { self.used -= len; break :blk null; };
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Owner = @ptrCast(@alignCast(raw)); const growth=len-|memory.len; if(!self.reserve(growth)) return false;
        if(!self.backing.rawResize(memory,alignment,len,ra)){self.used-=growth;return false;} self.used-=memory.len-|len;return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Owner = @ptrCast(@alignCast(raw)); const growth=len-|memory.len; if(!self.reserve(growth)) return null;
        const result=self.backing.rawRemap(memory,alignment,len,ra) orelse {self.used-=growth;return null;}; self.used-=memory.len-|len;return result;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void { const self: *Owner=@ptrCast(@alignCast(raw)); self.backing.rawFree(memory,alignment,ra); self.used-=memory.len; }
    fn destroy(self: *Owner) void {
        if (self.parsed_manifest) |*parsed| parsed.deinit();
        if (self.parsed_report) |*parsed| parsed.deinit();
        const backing=self.backing; std.debug.assert(self.used==@sizeOf(Owner)); backing.destroy(self);
    }
};

/// Models can be moved, but must not be duplicated and independently deinitialized.
/// Returned views remain valid only until the next open/clear/deinit on this owner.
pub const Model = struct {
    owned: ?*Owner = null, state: State = .empty, issue: ?Issue = null,
    pub fn clear(self: *Model) void { if(self.owned) |owner| owner.destroy(); self.*=.{}; }
    pub fn deinit(self: *Model) void { self.clear(); }
    fn reject(self: *Model, err: anyerror) void { self.state=.rejected; self.issue=if(err==error.OutOfMemory) .allocation else if(err==error.SceneArtifactByteBudget) .capacity else .malformed; }
    pub fn open(self: *Model, allocator: std.mem.Allocator, inputs: Inputs, diag: ?*Diagnostic) !void {
        self.clear(); if(diag) |d| d.*=.{};
        self.load(allocator,inputs,diag) catch |err| { self.clear(); self.reject(err); return err; };
        self.state=.verified_artifacts_not_execution_oracle;
    }
    pub fn openDiagnostic(self: *Model, allocator: std.mem.Allocator, report_data: []const u8, diag: ?*Diagnostic) !void {
        self.clear(); if(diag) |d| d.*=.{};
        self.loadDiagnostic(allocator,report_data,diag) catch |err| { self.clear(); self.reject(err); return err; };
        self.state=.recorded_failure_unverified;
    }
    fn create(self: *Model, allocator: std.mem.Allocator) !*Owner { const owner=try allocator.create(Owner);owner.*=.{.backing=allocator,.used=@sizeOf(Owner),.peak=@sizeOf(Owner)};self.owned=owner;return owner; }
    fn loadDiagnostic(self: *Model, allocator: std.mem.Allocator, data: []const u8, diag: ?*Diagnostic) !void {
        if(data.len==0) return fail(diag,"report","missing_report");
        if(data.len>max_report_bytes) return error.SceneArtifactByteBudget;
        const owner=try self.create(allocator);
        owner.parsed_report=try parseStrict(Report,owner.allocator(),data,diag);
        const r=&owner.parsed_report.?.value;
        try validateReport(r,false,diag);
        if(!same(r.result,"failed")) return fail(diag,"result","failure_report_required");
    }
    fn load(self: *Model, allocator: std.mem.Allocator, inputs: Inputs, diag: ?*Diagnostic) !void {
        const caps=.{ bundle.max_bank_bytes,bundle.max_manifest_bytes,bundle.max_script_bytes,@as(usize,65536),max_report_bytes,bundle.max_script_bytes,bundle.max_manifest_bytes,@as(usize,8*1024*1024) };
        var total:usize=0;
        inline for(std.meta.fields(Inputs),0..) |field,i| { const data=@field(inputs,field.name);if(data.len==0)return fail(diag,field.name,"missing_input");if(data.len>caps[i] or total>max_input_bytes-data.len)return error.SceneArtifactByteBudget;total+=data.len; }
        const owner=try self.create(allocator);const a=owner.allocator();
        const artifacts=try parseStrict(Artifacts,a,inputs.artifacts,diag);defer artifacts.deinit();
        try validateArtifacts(artifacts.value,inputs,diag);
        if(!same(inputs.script,inputs.output_script))return fail(diag,"output_script","copied_script_mismatch");
        if(!same(inputs.manifest,inputs.output_manifest))return fail(diag,"output_manifest","copied_manifest_mismatch");
        var detail:bundle.Diagnostic=.{};
        const resolved=bundle.inspectVerified(a,inputs.manifest,inputs.bank,inputs.script,&detail) catch |err| {if(diag)|d|d.*=detail;return err;};
        owner.parsed_manifest=try bundle.parseManifest(a,inputs.manifest,&detail);
        owner.program=try script_host.Program.parse(a,inputs.script,resolved.catalog);
        owner.parsed_report=try parseStrict(Report,a,inputs.report,diag);
        const r=&owner.parsed_report.?.value;
        try validateReport(r,true,diag);
        if(!same(r.result,"passed"))return fail(diag,"result","passed_report_required_for_verified_route");
        if(!same(r.bank_sha256,&bundle.digest(inputs.bank)) or !same(r.script_sha256,&bundle.digest(inputs.script)) or !same(r.bundle_manifest_sha256 orelse "",&bundle.digest(inputs.manifest)) or !same(r.output_sha256 orelse "",&bundle.digest(inputs.wav)))return fail(diag,"report.hashes","payload_hash_mismatch");
        if(!same(r.content_sha256,&resolved.content_sha256) or !same(r.platform_profile_sha256,&resolved.platform_profile_sha256))return fail(diag,"report.bank","content_profile_mismatch");
        for(resolved.state_ids,resolved.transition_ids,resolved.segment_ids,0..) |state,edge,segment,i| if(r.resolved_state_ids[i]!=state.value() or r.resolved_transition_ids[i]!=edge or r.resolved_segment_ids[i]!=segment)return fail(diag,"resolved_state_ids","resolved_mapping_mismatch");
        if(!std.meta.eql(r.resolved_sources orelse return fail(diag,"resolved_sources","missing_sources"),resolved.sources))return fail(diag,"resolved_sources","source_mapping_mismatch");
        try validateTimeline(r,&owner.program.?,diag);
        try validateWav(inputs.wav,r,diag);
    }
    pub fn report(self: *const Model) ?*const Report { const owner=self.owned orelse return null;return if(owner.parsed_report) |*parsed| &parsed.value else null; }
    pub fn requestCount(self: *const Model) usize {const r=self.report() orelse return 0;return r.requests.len;}
    pub fn requestAt(self: *const Model,index:usize) ?RequestRow {const r=self.report() orelse return null;return if(index<r.requests.len) r.requests[index] else null;}
    pub fn requestByActionId(self: *const Model,id:u32) ?RequestRow {const r=self.report() orelse return null;for(r.requests)|row|if(row.action_id==id)return row;return null;}
    pub fn transitionCount(self: *const Model) usize {const r=self.report() orelse return 0;return r.transitions.len;}
    pub fn transitionAt(self: *const Model,index:usize) ?TransitionRow {const r=self.report() orelse return null;return if(index<r.transitions.len) r.transitions[index] else null;}
    pub fn stageCount(self: *const Model) usize {const r=self.report() orelse return 0;return r.stages.len;}
    pub fn stageAt(self: *const Model,index:usize) ?StageRow {const r=self.report() orelse return null;return if(index<r.stages.len) r.stages[index] else null;}
    pub fn sceneAt(self: *const Model,index:usize) ?SceneRow {
        const owner=self.owned orelse return null;if(index>=4 or owner.parsed_manifest==null)return null;
        const m=&owner.parsed_manifest.?.value;const r=self.report() orelse return null;
        return .{.label=m.scenes[index].label,.state_name=m.scenes[index].state,.state_id=m.scenes[index].id,.segment_id=r.resolved_segment_ids[index],.transition_name=m.transitions[index].name,.transition_id=m.transitions[index].id};
    }
    pub fn actionAt(self: *const Model,index:usize) ?ActionRow {
        const owner=self.owned orelse return null;const program=owner.program orelse return null;if(index>=program.count)return null;const action=program.actions[index];
        return .{.action_id=action.action_id,.operation=@enumFromInt(@intFromEnum(action.operation)),.at_frame=action.at_frame,.deadline_frame=action.deadline_frame,.scene_label=if(action.scene_index)|i| self.sceneAt(i).?.label else null,.state_id=if(action.state)|id|id.value() else null};
    }
    pub fn actionById(self: *const Model,id:u32) ?ActionRow {if(id==0)return null;const row=self.actionAt(id-1) orelse return null;return if(row.action_id==id)row else null;}
    pub fn summary(self: *const Model) ?Summary {
        const r=self.report() orelse return null;
        return .{.result=r.result,.error_name=r.error_name,.cleanup_error=r.cleanup_error,
            .diagnostic_field=if(r.bundle_validation)|*d|d.path() else null,.diagnostic_code=if(r.bundle_validation)|d|d.code else null,
            .rendered_frames=r.rendered_frames,.request_count=r.requests.len,.transition_count=r.transitions.len,
            .accepted_count=r.request_accepted,.terminal_count=r.request_terminal,.completed_actions=r.script_actions_completed,
            .worker_started=r.worker_started,.worker_joined=r.worker_joined,.session_closed=r.session_closed,
            .cleanup=if(!r.shutdown_resources_observed).not_observed else if(r.shutdown_sample_leases==0 and r.shutdown_live_instances==0 and r.host_completion_dropped==0).observed_clean else .observed_nonzero,
            .provider_opened=r.provider_opened,.provider_closed=r.provider_closed,.provider_live=r.provider_live,
            .peak_instances=r.peak_music_instances,.peak_windows=r.peak_stream_windows,.artifact_integrity_verified=self.state==.verified_artifacts_not_execution_oracle,.source_names_observed=self.state==.verified_artifacts_not_execution_oracle};
    }
    pub fn ownedBytes(self:*const Model) usize {return if(self.owned)|o|o.used else 0;}
    pub fn peakOwnedBytes(self:*const Model) usize {return if(self.owned)|o|o.peak else 0;}
};
pub const SceneRunModel = Model;

// Validate actual JSON token kinds before typed decode: std.json otherwise
// permits integer strings and numeric enum tags. Walk only this fixed schema.
fn validateTokens(comptime T:type,value:std.json.Value,path:[]const u8,diag:?*Diagnostic) error{InvalidSceneArtifact}!void {
    switch(@typeInfo(T)) {
        .optional=>|info|{if(value!=.null)try validateTokens(info.child,value,path,diag);},
        .bool=>if(value!=.bool)return fail(diag,path,"boolean_required"),
        .int=>{
            switch(value){.integer=>|n|if(n<0)return fail(diag,path,"unsigned_integer_required"),.number_string=>|n|{if(n.len==0)return fail(diag,path,"unsigned_integer_required");for(n)|c|if(c<'0' or c>'9')return fail(diag,path,"unsigned_integer_required");},else=>return fail(diag,path,"unsigned_integer_required")}
        },
        .float=>switch(value){.integer,.float,.number_string=>{},else=>return fail(diag,path,"number_required")},
        .@"enum"=>if(value!=.string)return fail(diag,path,"enum_string_required"),
        .array=>|info|{
            if(info.child==u8){if(value!=.string or value.string.len!=info.len)return fail(diag,path,"fixed_byte_string_required");}
            else {if(value!=.array or value.array.items.len!=info.len)return fail(diag,path,"fixed_array_required");for(value.array.items,0..)|item,i|{var b:[256]u8=undefined;const p=std.fmt.bufPrint(&b,"{s}[{d}]",.{path,i}) catch path;try validateTokens(info.child,item,p,diag);}}
        },
        .pointer=>|info|{
            if(info.size!=.slice)@compileError("scene schema only supports slices");
            if(info.child==u8){if(value!=.string or value.string.len>4096)return fail(diag,path,"bounded_string_required");}
            else {if(value!=.array or value.array.items.len>64)return fail(diag,path,"bounded_array_required");for(value.array.items,0..)|item,i|{var b:[256]u8=undefined;const p=std.fmt.bufPrint(&b,"{s}[{d}]",.{path,i}) catch path;try validateTokens(info.child,item,p,diag);}}
        },
        .@"struct"=>|info|{
            if(value!=.object)return fail(diag,path,"object_required");
            var it=value.object.iterator();while(it.next())|entry|{
                var known=false;inline for(info.fields)|field|if(same(field.name,entry.key_ptr.*)){known=true;};
                if(!known){var b:[256]u8=undefined;return fail(diag,std.fmt.bufPrint(&b,"{s}.{s}",.{path,entry.key_ptr.*}) catch path,"unknown_field");}
            }
            inline for(info.fields)|field|{
                var b:[256]u8=undefined;const p=std.fmt.bufPrint(&b,"{s}.{s}",.{path,field.name}) catch path;
                const child=value.object.get(field.name) orelse return fail(diag,p,"missing_field");
                try validateTokens(field.type,child,p,diag);
            }
        },
        else=>@compileError("unsupported scene artifact schema type"),
    }
}
fn parseStrict(comptime T:type,allocator:std.mem.Allocator,data:[]const u8,diag:?*Diagnostic)!std.json.Parsed(T) {
    const tree=std.json.parseFromSlice(std.json.Value,allocator,data,.{.allocate=.alloc_always,.duplicate_field_behavior=.@"error"}) catch |err| {if(err==error.OutOfMemory)return err;return fail(diag,"$",@errorName(err));};defer tree.deinit();
    try validateTokens(T,tree.value,"$",diag);
    return std.json.parseFromSlice(T,allocator,data,.{.allocate=.alloc_always,.ignore_unknown_fields=false,.duplicate_field_behavior=.@"error"}) catch |err| {if(err==error.OutOfMemory)return err;return fail(diag,"$",@errorName(err));};
}
fn validateArtifacts(art:Artifacts,inputs:Inputs,diag:?*Diagnostic)!void {
    if(!same(art.schema,"bugu.sme.scene-project-artifacts/v1") or !same(art.result,"passed") or art.files.len!=4 or !art.self_hash_excluded or art.output_budget_bytes!=8*1024*1024)return fail(diag,"artifacts","invalid_artifact_header");
    const names=[_] []const u8{"output.wav","script.json","bundle-manifest.json","report.json"};
    const payloads=[_] []const u8{inputs.wav,inputs.output_script,inputs.output_manifest,inputs.report};
    var seen:u8=0;var total:usize=0;
    for(art.files)|file|{
        const index=for(names,0..)|name,i|{if(same(name,file.name))break i;}else return fail(diag,"artifacts.files.name","unexpected_member");
        const bit=@as(u8,1)<<@as(u3,@intCast(index));if(seen&bit!=0)return fail(diag,"artifacts.files","duplicate_member");seen|=bit;
        if(file.bytes!=payloads[index].len or !hashValid(file.sha256) or !same(file.sha256,&bundle.digest(payloads[index])))return fail(diag,file.name,"artifact_hash_or_size_mismatch");
        if(file.bytes>art.output_budget_bytes or total>art.output_budget_bytes-file.bytes)return fail(diag,"artifacts.listed_bytes","artifact_budget");total+=file.bytes;
    }
    if(seen!=15 or total!=art.listed_bytes or inputs.artifacts.len>art.output_budget_bytes-total)return fail(diag,"artifacts.listed_bytes","artifact_byte_accounting");
}
fn validateReport(r:*const Report,verified:bool,diag:?*Diagnostic)!void {
    if(!same(r.schema,"bugu.sme.scene-project-report/v1") or (!same(r.result,"passed") and !same(r.result,"failed")))return fail(diag,"report.schema","unsupported_report_version");
    if(r.error_name)|value|{if(!text(value,255))return fail(diag,"error_name","invalid_error_name");}
    if(r.cleanup_error)|value|{if(!text(value,255))return fail(diag,"cleanup_error","invalid_error_name");}
    if(!text(r.allocator_observation,2048) or !text(r.oracle_scope,2048) or !text(r.cleanup_stage,64))return fail(diag,"report","invalid_report_text");
    if(r.bundle_validation)|d|{
        if(d.len==0 or d.len>d.field.len or !text(d.field[0..d.len],256) or !text(d.code,255))return fail(diag,"bundle_validation","invalid_diagnostic");
        for(d.field[d.len..])|byte|if(byte!=0)return fail(diag,"bundle_validation.field","nonzero_unused_tail");
    }
    for([_] []const u8{r.bank_sha256,r.content_sha256,r.platform_profile_sha256,r.script_sha256})|hash|if(!hashValid(hash))return fail(diag,"report.hashes","invalid_hash");
    if(r.output_sha256)|hash|{if(!hashValid(hash))return fail(diag,"output_sha256","invalid_hash");}
    if(r.bundle_manifest_sha256)|hash|{if(!hashValid(hash))return fail(diag,"bundle_manifest_sha256","invalid_hash");}
    if(r.overlap_frames!=6000 or r.sample_rate!=48000 or r.channels!=2 or r.max_render_frames!=1048576 or r.max_worker_calls!=32768 or r.max_control_ticks!=16384 or r.output_budget_bytes!=8*1024*1024 or r.wall_budget_seconds!=180 or r.requested_allocator_limit_bytes!=512*1024*1024)return fail(diag,"report.limits","unsupported_profile");
    if(r.rendered_frames>r.max_render_frames or r.rendered_frames%256!=0 or r.render_quanta!=r.rendered_frames/256 or r.worker_calls>r.max_worker_calls or r.control_ticks>r.max_control_ticks or r.requested_allocator_peak_before_artifact_bytes>r.requested_allocator_limit_bytes or r.peak_music_instances>8 or r.peak_stream_windows>8)return fail(diag,"report.limits","reported_limit_exceeded");
    if(r.requests.len>10 or r.transitions.len>8 or r.stages.len>9 or r.host_completions.len>64 or r.host_completion_count!=r.host_completions.len or r.script_actions_completed>r.requests.len)return fail(diag,"report.rows","row_count_mismatch");
    if(r.worker_joined and !r.worker_started)return fail(diag,"worker_joined","worker_not_started");
    if(r.provider_closed>r.provider_opened or r.provider_live!=r.provider_opened-r.provider_closed or r.provider_unbound>r.provider_binds)return fail(diag,"provider_live","provider_count_mismatch");
    if(r.metrics.sample_count!=r.rendered_frames*2 or !std.math.isFinite(r.metrics.peak) or !std.math.isFinite(r.metrics.rms) or r.metrics.peak<0 or r.metrics.rms<0 or r.metrics.clipped_samples>r.metrics.sample_count or r.metrics.nonzero_samples>r.metrics.sample_count)return fail(diag,"metrics","invalid_metrics");
    if(!r.content_metadata_observed){
        if(r.resolved_sources!=null or r.requests.len!=0 or r.transitions.len!=0 or r.stages.len!=0)return fail(diag,"content_metadata_observed","unobserved_content_rows");
        for(r.resolved_state_ids,r.resolved_transition_ids,r.resolved_segment_ids)|state,edge,segment|if(state!=0 or edge!=0 or segment!=0)return fail(diag,"resolved_state_ids","unobserved_content_ids");
    }else{
        if(r.resolved_sources==null)return fail(diag,"resolved_sources","missing_observed_sources");
        for(r.resolved_state_ids,r.resolved_transition_ids,r.resolved_segment_ids)|state,edge,segment|if(state==0 or edge==0 or segment==0)return fail(diag,"resolved_state_ids","invalid_observed_ids");
    }
    var accepted:usize=0;var terminal:usize=0;var settled:usize=0;
    for(r.requests,0..)|row,i|{
        if(row.action_id!=i+1 or row.request_id==0 or row.bank_context==0 or row.asset_generation==0 or row.accepted_count>1 or row.submitted_frame>r.rendered_frames or row.input_order!=null)return fail(diag,"requests","invalid_request_identity");
        if(row.operation!=(if(i==0) Operation.start else if(i==9) Operation.stop else Operation.state))return fail(diag,"requests.operation","invalid_action_order");
        if(i>0){const prior=r.requests[i-1];if(row.request_id<=prior.request_id or row.bank_context!=prior.bank_context or row.asset_generation!=prior.asset_generation or prior.settled_frame==null or row.submitted_frame<prior.settled_frame.?)return fail(diag,"requests","invalid_request_order");}
        accepted+=row.accepted_count;
        if(row.accepted_count==0){if(row.accepted_control_tick!=null or row.accepted_render_frame!=null or row.terminal!=null or row.terminal_observed_frame!=null or row.effective_frame!=null or row.settled_frame!=null)return fail(diag,"requests.accepted_count","unaccepted_request_facts");}
        else{
            const tick=row.accepted_control_tick orelse return fail(diag,"requests.accepted_control_tick","missing_acceptance");const frame=row.accepted_render_frame orelse return fail(diag,"requests.accepted_render_frame","missing_acceptance");
            if(tick==0 or tick>r.control_ticks or frame<row.submitted_frame or frame>r.rendered_frames)return fail(diag,"requests.accepted_render_frame","invalid_acceptance_order");
        }
        if(row.terminal)|kind|{
            terminal+=1;if(!text(kind,64) or row.accepted_count!=1)return fail(diag,"requests.terminal","invalid_terminal");
            const observed=row.terminal_observed_frame orelse return fail(diag,"requests.terminal_observed_frame","missing_terminal_observation");
            if(observed<row.accepted_render_frame.? or observed>r.rendered_frames)return fail(diag,"requests.terminal_observed_frame","invalid_terminal_order");
            if(row.effective_frame)|frame|{if(frame<row.accepted_render_frame.? or frame>observed)return fail(diag,"requests.effective_frame","invalid_effective_order");}
            if(verified and (!same(kind,"executed") or row.effective_frame==null))return fail(diag,"requests.terminal","executed_fact_required");
        }else if(row.terminal_observed_frame!=null or row.effective_frame!=null or row.settled_frame!=null)return fail(diag,"requests.terminal","unobserved_terminal_facts");
        if(row.settled_frame)|frame|{settled+=1;if(row.terminal==null or !same(row.terminal.?,"executed") or row.effective_frame==null or frame<row.terminal_observed_frame.? or frame>r.rendered_frames)return fail(diag,"requests.settled_frame","invalid_settled_observation");}
    }
    // A failed run can stop after recording settle but before incrementing
    // completed_actions (the producer still checks provider state in between).
    if(accepted!=r.request_accepted or terminal!=r.request_terminal or r.script_actions_completed>settled or (verified and settled!=r.script_actions_completed))return fail(diag,"request_accepted","receipt_counter_mismatch");
    for(r.host_completions,0..)|completion,i|{if(completion.instance.generation==0)return fail(diag,"host_completions","invalid_instance");for(r.host_completions[0..i])|prior|if(std.meta.eql(prior.instance,completion.instance))return fail(diag,"host_completions","duplicate_instance");}
    for(r.stages,0..)|stage,i|{
        if(stage.entry_frame>r.rendered_frames or stage.compare_end_frame>r.rendered_frames or stage.segment_id==0 or stage.asset_generation==0 or stage.transport_epoch==0)return fail(diag,"stages","invalid_stage_fact");
        if(i>0 and (stage.entry_frame<r.stages[i-1].entry_frame or stage.transport_epoch!=r.stages[0].transport_epoch or stage.asset_generation!=r.stages[0].asset_generation))return fail(diag,"stages","invalid_stage_order");
    }
    for(r.transitions,0..)|edge,i|{
        if(edge.overlap_frames!=6000 or edge.onset_frame>r.rendered_frames or edge.settled_frame>r.rendered_frames or edge.settled_frame<edge.onset_frame+6000 or edge.settled_window_count!=4 or edge.retired_groups_at_onset==0 or i+1>=r.stages.len or i+1>=r.requests.len)return fail(diag,"transitions","invalid_transition_observation");
        const row=r.requests[i+1];if(row.request_id!=edge.request_id or row.effective_frame==null or row.effective_frame.?!=edge.onset_frame or row.settled_frame==null or row.settled_frame.?!=edge.settled_frame or edge.source_segment!=r.stages[i].segment_id or edge.target_segment!=r.stages[i+1].segment_id)return fail(diag,"transitions","request_stage_binding_mismatch");
    }
    if(verified){
        if(r.requests.len!=10 or r.stages.len!=9 or r.transitions.len!=8 or r.script_actions_completed!=10 or r.request_accepted!=10 or r.request_terminal!=10 or r.error_name!=null or r.cleanup_error!=null or r.bundle_validation!=null)return fail(diag,"report","incomplete_success");
        if(!r.content_metadata_observed or !r.same_bank or !r.same_session or !r.worker_started or !r.worker_joined or !r.session_closed or !r.provider_destroyed or !r.shutdown_resources_observed or !r.sfx_absence_observed or !r.host_completion_observation_complete or r.host_completion_capacity_reached or r.host_completion_loss_exhausted or !r.metrics.finite)return fail(diag,"report","missing_success_observation");
        if(r.provider_binds!=1 or r.provider_unbound!=1 or r.provider_opened!=16 or r.provider_closed!=16 or r.provider_live!=0 or r.provider_read_attempts==0 or r.host_completion_count!=36 or r.shutdown_sample_leases!=0 or r.shutdown_live_instances!=0 or r.host_completion_dropped!=0 or !same(r.cleanup_stage,"closed"))return fail(diag,"cleanup","success_resource_mismatch");
    }
}
fn validateTimeline(r:*const Report,program:*const script_host.Program,diag:?*Diagnostic)!void {
    if(program.count!=10)return fail(diag,"script.actions","two_cycles_required");
    for(r.requests,0..)|row,i|{
        const action=program.actions[i];if(row.action_id!=action.action_id or @intFromEnum(row.operation)!=@intFromEnum(action.operation) or row.submitted_frame<action.at_frame or row.settled_frame==null or row.settled_frame.?>action.deadline_frame)return fail(diag,"requests","script_binding_mismatch");
        if(i<9){const stage=r.stages[i];if(stage.entry_frame!=row.effective_frame.? or stage.segment_id!=r.resolved_segment_ids[i%4] or stage.asset_generation!=row.asset_generation)return fail(diag,"stages","actual_entry_binding_mismatch");
            if(stage.compare_start_frame!=stage.entry_frame+@as(u64,if(i==0)1024 else 6000) or stage.compare_end_frame!=(if(i<8)r.stages[i+1].entry_frame else r.requests[9].submitted_frame))return fail(diag,"stages","comparison_window_binding_mismatch");}
    }
    for(r.transitions,0..)|edge,i|if(edge.from_state!=r.resolved_state_ids[i%4] or edge.to_state!=r.resolved_state_ids[(i+1)%4])return fail(diag,"transitions","state_edge_binding_mismatch");
}
fn validateWav(data:[]const u8,r:*const Report,diag:?*Diagnostic)!void {
    // Inspect only the producer's fixed PCM16 RIFF header and byte accounting;
    // no sample decoding, listening, PCM oracle or playback is performed.
    if(data.len<44 or !same(data[0..4],"RIFF") or !same(data[8..16],"WAVEfmt ") or !same(data[36..40],"data"))return fail(diag,"wav","unsupported_wav_header");
    if(std.mem.readInt(u32,data[4..8],.little)!=data.len-8 or std.mem.readInt(u32,data[16..20],.little)!=16 or std.mem.readInt(u16,data[20..22],.little)!=1 or std.mem.readInt(u16,data[22..24],.little)!=2 or std.mem.readInt(u32,data[24..28],.little)!=48000 or std.mem.readInt(u32,data[28..32],.little)!=192000 or std.mem.readInt(u16,data[32..34],.little)!=4 or std.mem.readInt(u16,data[34..36],.little)!=16 or std.mem.readInt(u32,data[40..44],.little)!=data.len-44 or data.len!=44+r.rendered_frames*4)return fail(diag,"wav","wav_report_size_mismatch");
}
