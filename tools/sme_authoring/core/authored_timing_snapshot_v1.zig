//! Read-only authored scene draft projection; never an audio/compile receipt.
const std = @import("std");
const project = @import("sme-author-project");
const layout_edit = @import("sme-author-graph-layout-edit-v3");
const validation = @import("sme-author-authored-scene-validation-v1");
const wire = @import("sme-authored-scene-bundle-v1");
const route_wire = wire.scene.wire;
const tempo = @import("sme-tempo");
const Hash = wire.scene.Hash;

const Layer = struct { id: []const u8, name: []const u8, sound_id: []const u8, sound_name: []const u8, path: []const u8, gain_db: f32 };
const Node = struct { id: []const u8, name: []const u8, segment_id: []const u8, layers: []const Layer };
const Edge = struct { id: []const u8, from: []const u8, to: []const u8 };
const Region = struct { id: []const u8, start_tick: u64, end_tick: u64, milli_bpm: u32, start_frame: u64, end_frame: u64 };
const Exit = struct { id: []const u8, state: []const u8, segment: []const u8, tick: u64, frame: u64 };
const Transition = struct { id: []const u8, from: []const u8, to: []const u8, fade_ticks: u64, fade_frames: u64 };
const Overlay = struct { definition: []const u8, runtime_qualified: bool = false, requires_explicit_overlay_bundle: bool = true };
const Sidechain = struct { definition: []const u8, source_only: bool = true, runtime_qualified: bool = false, requires_explicit_sidechain_bundle: bool = true };

fn author(ast: anytype, comptime table: @TypeOf(ast.authors[0].table), i: usize) ![]const u8 {
    for (ast.authors) |row| if (row.table == table and row.index == i) return row.id;
    return error.MissingAuthoredIdentity;
}

fn definition(parsed: *const project.Project, id: []const u8) ?[]const u8 {
    for (parsed.metadata()) |item| if (std.mem.eql(u8, item.id, id)) return item.value;
    return null;
}

fn retainedMedia(files: anytype, path: []const u8) ![]const u8 {
    for (files) |file| if (std.mem.eql(u8, file.path, path)) return file.bytes;
    return error.MissingSoundSource;
}

pub fn write(state: anytype, output: *std.Io.Writer) !void {
    const a = state.allocator;
    if (state.plan.route != null) return error.CheckpointRouteNotAllowed;
    var parsed = try project.parse(a, state.doc.source());
    defer parsed.deinit();
    try @import("sme-author-authored-timing-edit-v1").validateEditorSource(&parsed);
    var layout = try layout_edit.parse(a, &parsed);
    defer layout.deinit();
    var layout_storage: [8]layout_edit.Position = undefined;
    const author_layout: layout_edit.Layout = .{ .schema = layout_edit.schema, .positions = try layout_edit.current(&parsed, layout.value, &layout_storage) };
    const ast = parsed.sourceAST();
    const t = ast.tables;
    const config = try validation.Policy.parse(a, state.policy);
    const p = try validation.source.projectTiming(a, ast, config, null);

    // projectTiming authenticates the source platform and all table sizes
    // before allocating. Compile the same checked spans for the full view.
    var compiled = try tempo.compile(a, .{ .header = t.tempos[0], .regions = t.tempo_spans }, .{ .max_regions = @min(config.max_regions, t.platforms[0].max_tempo_spans), .max_grid_entries = t.platforms[0].max_grid_entries, .max_peak_bytes = t.platforms[0].max_bank_bytes });
    defer compiled.deinit();
    const map = try compiled.map();
    const loop_frames = try map.frameAtTick(p.loop_ticks);
    if (loop_frames != p.loop_frames) return error.AuthoredSourceBankMismatch;
    var regions: [8]Region = undefined;
    for (t.tempo_spans, regions[0..t.tempo_spans.len], 0..) |span, *r, i| r.* = .{
        .id = try author(ast, .tempo_spans, i),
        .start_tick = span.start_tick,
        .end_tick = span.end_tick,
        .milli_bpm = span.start_milli_bpm,
        .start_frame = try map.frameAtTick(span.start_tick),
        .end_frame = try map.frameAtTick(span.end_tick),
    };

    var states: [8]Node = undefined;
    var layers: [8][4]Layer = undefined;
    var exits: [8]Exit = undefined;
    for (p.states[0..p.state_count], 0..) |node, i| {
        const id = try author(ast, .states, node.state_index);
        const segment = try author(ast, .segments, node.segment_index);
        states[i] = .{ .id = id, .name = id, .segment_id = segment, .layers = layers[i][0..node.layer_range.count] };
        const tick = t.cues[node.exit_cue_index].tick;
        exits[i] = .{ .id = try author(ast, .cues, node.exit_cue_index), .state = id, .segment = segment, .tick = tick, .frame = try map.frameAtTick(tick) };
        for (node.layer_range.first..node.layer_range.first + node.layer_range.count, 0..) |index, j| {
            const row = t.layers[index];
            const lid = try author(ast, .layers, index);
            const sid = try author(ast, .sounds, row.sound);
            const path = for (ast.sound_sources) |snd| {
                if (snd.sound == row.sound) break snd.path;
            } else return error.MissingSoundSource;
            layers[i][j] = .{ .id = lid, .name = lid, .sound_id = sid, .sound_name = sid, .path = path, .gain_db = row.gain_db };
        }
    }

    var edges: [8]Edge = undefined;
    var transitions: [8]Transition = undefined;
    for (p.edges[0..p.edge_count], 0..) |edge, i| {
        const row = t.transitions[edge.transition_index];
        const id = try author(ast, .transitions, edge.transition_index);
        const from = try author(ast, .states, row.from);
        const to = try author(ast, .states, row.to);
        edges[i] = .{ .id = id, .from = from, .to = to };
        const tick = t.cues[edge.source_exit_index].tick;
        const frame = try map.frameAtTick(tick);
        transitions[i] = .{ .id = id, .from = from, .to = to, .fade_ticks = row.fade_ticks, .fade_frames = (try map.frameAtTick(tick + row.fade_ticks)) - frame };
    }

    const program = try wire.program(&p.graph);
    const steps = program.actions();
    const route = try p.graph.route(&.{ steps[0].state_id.?, steps[1].state_id.?, steps[2].state_id.? }, null);
    var route_states: [9][]const u8 = undefined;
    var route_edges: [8][]const u8 = undefined;
    for (route.states(), 0..) |id, i| {
        route_states[i] = for (p.states[0..p.state_count]) |node| {
            if (node.state_id == id) break try author(ast, .states, node.state_index);
        } else return error.UnknownRouteStateId;
    }
    for (route.edges(), 0..) |id, i| {
        route_edges[i] = for (p.edges[0..p.edge_count]) |edge| {
            if (edge.id == id) break try author(ast, .transitions, edge.transition_index);
        } else return error.UnknownRouteEdgeId;
    }

    const script = try wire.scriptBytes(a, &p.graph);
    defer a.free(script);
    const source_hash = Hash.of(state.doc.source());
    const policy_hash = Hash.of(state.policy);
    var provenance: wire.Provenance = .{ .project_sha256 = source_hash, .policy_sha256 = policy_hash, .sources = undefined };
    for (ast.sound_sources, &provenance.sources) |snd, *row| {
        const bytes = try retainedMedia(state.retained.files, snd.path);
        row.* = .{ .sound_id = .{ .value = t.sounds[snd.sound].key.id }, .path = snd.path, .bytes = bytes.len, .sha256 = Hash.of(bytes) };
        if (snd.import) |decl| if (!std.mem.eql(u8, &decl.source_hash, &row.sha256.bytes)) return error.ProtectedMediaChanged;
    }
    const provenance_bytes = try std.json.Stringify.valueAlloc(a, provenance, .{});
    defer a.free(provenance_bytes);
    const overlay: ?Overlay = if (definition(&parsed, "bugu.stinger-overlay.v1")) |bytes| .{ .definition = bytes } else null;
    const sidechain: ?Sidechain = if (definition(&parsed, "bugu.fixed-sidechain.v1")) |bytes| .{ .definition = bytes } else null;

    try std.json.Stringify.value(.{
        .schema = "bugu.sme.web-draft/v3",
        .base_project_sha256 = Hash.of(state.saved),
        .draft_sha256 = source_hash,
        .policy_sha256 = policy_hash,
        .authority_sha256 = Hash.of(state.authority),
        .plan_sha256 = Hash.of(state.plan_bytes),
        .document_revision = state.doc.revision,
        .saved_revision = state.saved_revision,
        .dirty = state.dirty(),
        .source_dirty = state.sourceDirty(),
        .history_dirty = state.historyDirty(),
        .can_undo = state.doc.canUndo(),
        .can_redo = state.doc.canRedo(),
        .published = false,
        .validation_status = "not_run",
        .generation = state.journal.generations.len,
        .states = states[0..p.state_count],
        .edges = edges[0..p.edge_count],
        .initial_state = try author(ast, .states, ast.metadata.initial_state),
        .author_layout = author_layout,
        .stinger_overlay = overlay,
        .fixed_sidechain = sidechain,
        .route = .{ .state_ids = route_states[0..route.state_count], .edge_ids = route_edges[0..route.edge_count] },
        .script_sha256 = Hash.of(script),
        .provenance_sha256 = Hash.of(provenance_bytes),
        .route_binding_sha256 = Hash{ .bytes = try route_wire.routeBindingHash(source_hash.bytes, policy_hash.bytes, &route) },
        .authored_timing_edit = .{ .schema = "bugu.sme.authored-timing-edit/v1" },
        .authored_timing = .{
            .schema = "bugu.sme.authored-timing-draft/v1",
            .tempo_id = try author(ast, .tempos, 0),
            .ppq = @as(u32, 960),
            .meter = .{ .numerator = @as(u32, 4), .denominator = @as(u32, 4) },
            .loop_end_tick = p.loop_ticks,
            .loop_frames = loop_frames,
            .regions = regions[0..t.tempo_spans.len],
            .exit_cues = exits[0..p.state_count],
            .transitions = transitions[0..p.edge_count],
        },
    }, .{ .emit_null_optional_fields = false }, output);
    try output.writeByte('\n');
}
