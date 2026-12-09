//! Pure schema/ownership tests. Synthetic failed reports are not runtime evidence.
//! Full real eight-input inspection is covered by the separately frozen CLI matrix.
const std = @import("std");
const scene = @import("sme-debug-model").scene;
const cli = @import("sme-scene-inspect-cli");
const a = std.testing.allocator;
const bundle = @import("sme-scene-bundle");
fn report() scene.Report {
    return .{
        .schema = "bugu.sme.scene-project-report/v1",
        .result = "failed",
        .error_name = "InvalidSceneBundle",
        .cleanup_error = null,
        .overlap_frames = 6000,
        .peak_music_instances = 0,
        .peak_stream_windows = 0,
        .provider_binds = 0,
        .provider_unbound = 0,
        .provider_opened = 0,
        .provider_closed = 0,
        .provider_read_attempts = 0,
        .provider_live = 0,
        .provider_destroyed = false,
        .bank_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .content_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .platform_profile_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .output_sha256 = null,
        .rendered_frames = 0,
        .sample_rate = 48000,
        .channels = 2,
        .same_bank = false,
        .same_session = false,
        .script_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .bundle_manifest_sha256 = null,
        .bundle_validation = null,
        .content_metadata_observed = false,
        .resolved_state_ids = .{0,0,0,0},
        .resolved_transition_ids = .{0,0,0,0},
        .resolved_segment_ids = .{0,0,0,0},
        .resolved_sources = null,
        .script_actions_completed = 0,
        .stages = &.{},
        .transitions = &.{},
        .requests = &.{},
        .request_accepted = 0,
        .request_terminal = 0,
        .worker_started = false,
        .worker_joined = false,
        .session_closed = false,
        .shutdown_resources_observed = false,
        .shutdown_sample_leases = 0,
        .shutdown_live_instances = 0,
        .host_completion_dropped = 0,
        .cleanup_stage = "not_started",
        .sfx_absence_observed = false,
        .host_completions = &.{},
        .host_completion_count = 0,
        .host_completion_observation_complete = false,
        .host_completion_capacity_reached = false,
        .host_completion_loss_exhausted = false,
        .worker_calls = 0,
        .control_ticks = 0,
        .render_quanta = 0,
        .requested_allocator_peak_before_artifact_bytes = 0,
        .requested_allocator_limit_bytes = 536870912,
        .allocator_observation = "synthetic parser fixture",
        .max_render_frames = 1048576,
        .max_worker_calls = 32768,
        .max_control_ticks = 16384,
        .output_budget_bytes = 8388608,
        .wall_budget_seconds = 180,
        .metrics = .{.sample_count=0,.finite=true,.peak=0,.rms=0,.clipped_samples=0,.nonzero_samples=0},
        .warnings = .{.silent_or_low_rms=true,.clipped_samples=false,.peak_instances_below_eight=true,.peak_windows_below_eight=true},
        .oracle_scope = "synthetic parser fixture; no runtime execution",
    };
}
fn encoded(r: scene.Report) ![]u8 { return std.json.Stringify.valueAlloc(a,r,.{}); }
fn emptyInputs() scene.Inputs { return .{.bank="",.manifest="",.script="",.artifacts="",.report="",.output_script="",.output_manifest="",.wav=""}; }
fn row() scene.RequestRow { return .{.action_id=1,.request_id=7,.operation=.start,.submitted_frame=0,.bank_context=1,.asset_generation=207,.accepted_count=1,.accepted_control_tick=2,.accepted_render_frame=0,.terminal="executed",.terminal_observed_frame=256,.effective_frame=128,.input_order=null,.settled_frame=null}; }
fn partial(rows: []const scene.RequestRow) scene.Report {
    var r=report();r.requests=rows;r.request_accepted=rows.len;r.request_terminal=rows.len;r.rendered_frames=256;r.render_quanta=1;r.metrics.sample_count=512;r.control_ticks=2;r.worker_started=true;
    r.content_metadata_observed=true;r.resolved_state_ids=.{1,2,3,4};r.resolved_transition_ids=.{11,12,13,14};r.resolved_segment_ids=.{21,22,23,24};
    var sources:[16]bundle.Source=undefined;
    for(&sources,0..) |*source,i| source.*=.{.sound_id=100+i,.segment_id=21+i/4,.layer_id=200+i,.frames=384000,.channels=1,.source_sha256=@splat('0')};
    r.resolved_sources=sources;return r;
}
fn expectRejected(m: *scene.Model) !void {
    try std.testing.expectEqual(scene.State.rejected,m.state);
    try std.testing.expectEqual(@as(usize,0),m.ownedBytes());
    try std.testing.expectEqual(@as(usize,0),m.requestCount());
    try std.testing.expect(m.summary()==null and m.requestAt(0)==null and m.actionById(1)==null and m.sceneAt(0)==null);
}

test "scene empty model has no facts or implicit validation" {
    var m:scene.Model=.{};defer m.deinit();
    try std.testing.expectEqual(scene.State.empty,m.state);
    try std.testing.expect(m.summary()==null and m.report()==null and m.requestAt(0)==null and m.transitionAt(0)==null and m.stageAt(0)==null and m.sceneAt(0)==null and m.actionAt(0)==null);
    try std.testing.expectEqual(@as(usize,0),m.ownedBytes());
}
test "scene failed record remains unverified without bank names or cleanup inference" {
    const bytes=try encoded(report());defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);
    const s=m.summary().?;
    try std.testing.expectEqual(scene.State.recorded_failure_unverified,m.state);
    try std.testing.expect(!s.artifact_integrity_verified and !s.runtime_oracle_executed and !s.source_names_observed);
    try std.testing.expectEqual(scene.Cleanup.not_observed,s.cleanup);
    try std.testing.expectEqualStrings("InvalidSceneBundle",s.error_name.?);
    try std.testing.expect(m.sceneAt(0)==null and m.actionAt(0)==null);
}
test "scene parsed strings and rows own bytes after caller mutation" {
    const rows=[_]scene.RequestRow{row()};const bytes=try encoded(partial(&rows));defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);@memset(bytes,0);
    try std.testing.expectEqualStrings("InvalidSceneBundle",m.summary().?.error_name.?);
    try std.testing.expectEqualStrings("executed",m.requestAt(0).?.terminal.?);
    try std.testing.expectEqual(@as(u64,7),m.requestByActionId(1).?.request_id);
}
test "scene partial failed request preserves effective observed and absent settlement" {
    const rows=[_]scene.RequestRow{row()};const bytes=try encoded(partial(&rows));defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);
    const r=m.requestAt(0).?;try std.testing.expectEqual(@as(?u64,128),r.effective_frame);try std.testing.expectEqual(@as(?u64,256),r.terminal_observed_frame);try std.testing.expect(r.settled_frame==null);
    try std.testing.expect(m.requestAt(1)==null and m.requestByActionId(2)==null);
    try std.testing.expect(!m.summary().?.worker_joined and m.summary().?.cleanup==.not_observed);
}
test "scene failed diagnostic replacement clears previously owned failed rows" {
    const rows=[_]scene.RequestRow{row()};const bytes=try encoded(partial(&rows));defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,"",null));try expectRejected(&m);
}
test "scene verified entry failure cannot retain previous diagnostic facts" {
    const rows=[_]scene.RequestRow{row()};const bytes=try encoded(partial(&rows));defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);
    var diagnostic:scene.Diagnostic=.{};
    try std.testing.expectError(error.InvalidSceneArtifact,m.open(a,emptyInputs(),&diagnostic));try expectRejected(&m);
    try std.testing.expectEqualStrings("bank",diagnostic.path());
}
test "scene move keeps stable owner and allocation failure retains nothing" {
    const bytes=try encoded(report());defer a.free(bytes);
    var original:scene.Model=.{};try original.openDiagnostic(a,bytes,null);
    var moved=original;original=.{};defer moved.deinit();original.deinit();
    try std.testing.expectEqualStrings("failed",moved.summary().?.result);
    var storage:[8]u8=undefined;var small:std.heap.FixedBufferAllocator=.init(&storage);
    try std.testing.expectError(error.OutOfMemory,moved.openDiagnostic(small.allocator(),bytes,null));try expectRejected(&moved);
}
test "scene clear is idempotent and removes all ownership and selection lookups" {
    const rows=[_]scene.RequestRow{row()};const bytes=try encoded(partial(&rows));defer a.free(bytes);
    var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,bytes,null);try std.testing.expect(m.ownedBytes()>0 and m.peakOwnedBytes()<=scene.max_owned_bytes);
    m.clear();m.clear();try std.testing.expectEqual(scene.State.empty,m.state);try std.testing.expectEqual(@as(usize,0),m.ownedBytes());try std.testing.expect(m.requestByActionId(1)==null and m.actionById(1)==null);
}
test "scene diagnostic rejects incompatible result schema and malformed JSON" {
    var m:scene.Model=.{};defer m.deinit();
    var r=report();r.schema="bugu.sme.scene-project-report/v999";const version=try encoded(r);defer a.free(version);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,version,null));try expectRejected(&m);
    r=report();r.result="passed";const success=try encoded(r);defer a.free(success);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,success,null));try expectRejected(&m);
    const base=try encoded(report());defer a.free(base);
    const wrong_number=try std.mem.replaceOwned(u8,a,base,"\"rendered_frames\":0","\"rendered_frames\":\"0\"");defer a.free(wrong_number);
    try std.testing.expect(!std.mem.eql(u8,base,wrong_number));
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,wrong_number,null));try expectRejected(&m);
    const oversized=try a.alloc(u8,scene.max_report_bytes+1);defer a.free(oversized);@memset(oversized,' ');
    try std.testing.expectError(error.SceneArtifactByteBudget,m.openDiagnostic(a,oversized,null));try expectRejected(&m);
    for([_] []const u8{"[]","null","{}","{\"schema\":1}","{\"schema\":\"x\",\"schema\":\"y\"}"}) |bad| {
        if(m.openDiagnostic(a,bad,null)) |_| return error.ExpectedRejection else |_| {} try expectRejected(&m);
    }
}
test "scene diagnostic bounded NUL field uses length and rejects inconsistent tail" {
    var r=report();var d:scene.Diagnostic=.{};@memcpy(d.field[0..11],"bank.sha256");d.len=11;d.code="hash_mismatch";r.bundle_validation=d;
    const good=try encoded(r);defer a.free(good);var m:scene.Model=.{};defer m.deinit();try m.openDiagnostic(a,good,null);
    try std.testing.expectEqualStrings("bank.sha256",m.summary().?.diagnostic_field.?);
    d.field[20]='x';r.bundle_validation=d;const bad=try encoded(r);defer a.free(bad);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,bad,null));try expectRejected(&m);
    d.field[20]=0;d.len=d.field.len+1;r.bundle_validation=d;const length=try encoded(r);defer a.free(length);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,length,null));try expectRejected(&m);
}
test "scene diagnostic rejects duplicate action and backward receipt coordinates" {
    var rows=[_]scene.RequestRow{row(),row()};var r=partial(&rows);const duplicate=try encoded(r);defer a.free(duplicate);
    var m:scene.Model=.{};defer m.deinit();try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,duplicate,null));try expectRejected(&m);
    rows[0].effective_frame=512;r=partial(rows[0..1]);const backward=try encoded(r);defer a.free(backward);
    try std.testing.expectError(error.InvalidSceneArtifact,m.openDiagnostic(a,backward,null));try expectRejected(&m);
}
test "scene CLI strict routing normalized paths and bounded action identifiers" {
    const inspect=try cli.parse(&.{"inspect","--bundle","/a/bundle","--output","/a/output","--action","2"});try std.testing.expectEqual(@as(?u32,2),inspect.action);
    const diagnostic=try cli.parse(&.{"diagnostic","--report","/a/report.json"});try std.testing.expectEqualStrings("/a/report.json",diagnostic.report.?);
    for([_] []const u8{"relative","/a/../b","/a/./b","/a//b","/a/b/","/a\\b","/a/\n"}) |path| try std.testing.expectError(error.InvalidArguments,cli.parse(&.{"diagnostic","--report",path}));
    for([_] []const u8{"0","-1","4294967296","1.0","true"}) |id| try std.testing.expectError(error.InvalidArguments,cli.parse(&.{"inspect","--bundle","/b","--output","/o","--action",id}));
    try std.testing.expectError(error.InvalidArguments,cli.parse(&.{"inspect","--bundle","/b","--bundle","/o"}));
    try std.testing.expectError(error.InvalidArguments,cli.parse(&.{"diagnostic","--report","/r","--action","1"}));
}
