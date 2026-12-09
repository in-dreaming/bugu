//! CLI boundary only. Source and ID validity remain owned by project/compiler.
const std = @import("std");
const project = @import("sme-author-project");
const preview = @import("sme-author-preview");
const preview_v1 = @import("sme-author-preview-v1");
pub const PreviewRequest = struct {
    frame: u32,
    kind: enum { state, pause, @"resume", stop, parameter, context },
    state: []const u8 = "",
    parameter: []const u8 = "",
    value: f32 = 0,
    // Context values stay borrowed text until dispatch resolves the authored type.
    context: []const u8 = "",
    context_value: []const u8 = "",
    argument_index: usize,
};
/// Session-local names borrowed from argv. Dispatch resolves both through the
/// shared project/compiler; the CLI neither invents nor persists source IDs.
pub const PreviewLayerGainBinding = struct {
    layer: []const u8,
    parameter: []const u8,
    attack_frames: u64 = 0,
    release_frames: u64 = 0,
    argument_index: usize,
};
// Seven bindings fit the full token budget alongside the required V1 flags.
pub const max_preview_layer_gain_bindings = 7;
/// Transition names are borrowed from argv and resolved by dispatch through
/// the compiler. Curves retain the public runtime's exact enum type.
pub const PreviewCrossfadeBinding = struct {
    transition: []const u8,
    curve: @FieldType(std.meta.Child(@FieldType(@FieldType(preview_v1.configuration.Config, "crossfade"), "bindings")), "curve"),
    argument_index: usize,
};
// Seven three-token bindings fit alongside all required V1 preview options.
pub const max_preview_crossfade_bindings = 7;
pub const Command = enum { help, version, new, validate, import, build, inspect, @"build-scene", @"inspect-scene", @"create-scene", @"check-scene", @"edit-project", preview, migrate };
pub const Reason = enum { missing, duplicate, unknown, extra, unsafe, empty, unsupported_target, invalid_id, invalid_value };
pub const FailureKind = enum { invalid_arguments, argument_limit, invalid_text };
pub const Failure = struct { kind: FailureKind = .invalid_arguments, reason: Reason, argument_index: ?usize = null };
pub const ImportAsset = struct { id: []const u8, source: []const u8, destination: []const u8 };
pub const max_import_assets = 7;
pub const Invocation = struct {
    command: ?Command = null,
    operand: []const u8 = "",
    report: ?[]const u8 = null,
    source_only: bool = false,
    analyze_only: bool = false,
    pre_arrangement: bool = false,
    bank_output: ?[]const u8 = null,
    create_scene_output: ?[]const u8 = null,
    edit_commands: ?[]const u8 = null,
    edit_project_output: ?[]const u8 = null,
    scene_spec: ?[]const u8 = null,
    scene_output: ?[]const u8 = null,
    preview_output: ?[]const u8 = null,
    preview_frames: ?u32 = null,
    preview_runtime: enum { compatibility, v1 } = .compatibility,
    preview_runtime_explicit: bool = false,
    preview_parameter_sampling: @FieldType(preview_v1.configuration.LayerConfig, "parameter_sampling") = .accepted_only,
    preview_parameter_sampling_explicit: bool = false,
    preview_parameter_sampling_index: ?usize = null,
    render_only: bool = false,
    preview_requests: [preview.max_requests - 1]PreviewRequest = undefined,
    preview_request_count: usize = 0,
    preview_layer_gain_bindings: [max_preview_layer_gain_bindings]PreviewLayerGainBinding = undefined,
    preview_layer_gain_binding_count: usize = 0,
    preview_crossfade_bindings: [max_preview_crossfade_bindings]PreviewCrossfadeBinding = undefined,
    preview_crossfade_binding_count: usize = 0,
    import_destination: ?[]const u8 = null,
    import_assets: [max_import_assets]ImportAsset = undefined,
    import_count: usize = 0,
    options: project.NewOptions = .{},
    operand_index: ?usize = null,
    initial_state_index: ?usize = null,
    profile_index: ?usize = null,
    failure: ?Failure = null,
};
pub const max_tokens = 32;
pub const max_bytes = 16384;
pub const max_token_bytes = 4096;

fn failed(inv: Invocation, kind: FailureKind, reason: Reason, index: ?usize) Invocation {
    var result = inv;
    result.failure = .{ .kind = kind, .reason = reason, .argument_index = index };
    return result;
}
fn option(value: []const u8) bool {
    return value.len != 0 and value[0] == '-';
}

/// Portable path grammar independent of the source grammar. Openers below must
/// still walk components without symlinks; lexical checks do not authorize IO.
pub fn safePath(path: []const u8, allow_dot: bool) bool {
    if (path.len == 0 or path.len > max_token_bytes or option(path) or !std.unicode.utf8ValidateSlice(path)) return false;
    if (allow_dot and std.mem.eql(u8, path, ".")) return true;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 255 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
        for (part) |c| if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "\\:<>\"|?*", c) != null) return false;
        const base = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| if (std.ascii.eqlIgnoreCase(base, device)) return false;
        if (base.len > 3 and (std.ascii.eqlIgnoreCase(base[0..3], "com") or std.ascii.eqlIgnoreCase(base[0..3], "lpt"))) {
            const suffix = base[3..];
            if (suffix.len == 1 and suffix[0] >= '1' and suffix[0] <= '9') return false;
            for ([_][]const u8{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, suffix, digit)) return false;
        }
    }
    return true;
}

/// Borrows argv. Counts and checks every token before interpreting any value.
pub fn parse(argv: []const []const u8) Invocation {
    var inv: Invocation = .{};
    if (argv.len > max_tokens) return failed(inv, .argument_limit, .extra, null);
    var total: usize = 0;
    for (argv, 0..) |arg, index| {
        total = std.math.add(usize, total, arg.len) catch return failed(inv, .argument_limit, .extra, index);
        if (arg.len > max_token_bytes or total > max_bytes) return failed(inv, .argument_limit, .extra, index);
        if (!std.unicode.utf8ValidateSlice(arg)) return failed(inv, .invalid_text, .unsafe, index);
        for (arg) |byte| if (byte < 0x20 or byte == 0x7f) return failed(inv, .invalid_text, .unsafe, index);
    }
    var i: usize = 0;
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--diagnostics-json")) {
        if (argv.len < 2) return failed(inv, .invalid_arguments, .missing, 0);
        if (!safePath(argv[1], false) or !std.mem.endsWith(u8, argv[1], ".json")) return failed(inv, .invalid_arguments, .unsafe, 1);
        // Ambiguous/duplicated report requests never create a report. The
        // existing new-command ID options consume exactly one value token;
        // core-valid IDs may themselves have the spelling of any option.
        // build --output also owns its next token even when that path is unsafe.
        // This is argument token ownership, not another source/ID validator.
        var scan: usize = 2;
        while (scan < argv.len) {
            // Values belong to their option even when an invalid path or a
            // legal author ID spells --diagnostics-json. This single scan
            // covers both fresh import and preview without conflating modes.
            const owned = if (scan >= 4) optionValueCount(argv[2], argv[scan]) else 0;
            if (owned != 0) {
                scan += owned + 1;
                continue;
            }
            if (std.mem.eql(u8, argv[scan], "--diagnostics-json")) return failed(inv, .invalid_arguments, .duplicate, scan);
            scan += 1;
        }
        inv.report = argv[1];
        i = 2;
    }
    if (i == argv.len) return failed(inv, .invalid_arguments, .missing, null);
    if (std.mem.eql(u8, argv[i], "--help") or std.mem.eql(u8, argv[i], "--version")) {
        inv.command = if (std.mem.eql(u8, argv[i], "--help")) .help else .version;
        if (inv.report != null) {
            inv.report = null;
            return failed(inv, .invalid_arguments, .extra, i);
        }
        if (argv.len != 1) return failed(inv, .invalid_arguments, .extra, 1);
        return inv;
    }
    inline for (std.meta.tags(Command)) |tag| {
        if (tag != .help and tag != .version and std.mem.eql(u8, argv[i], @tagName(tag))) inv.command = tag;
    }
    if (inv.command == null) return failed(inv, .invalid_arguments, if (argv[i].len == 0) .empty else .unknown, i);
    i += 1;
    if (i == argv.len) return failed(inv, .invalid_arguments, .missing, null);
    inv.operand_index = i;
    inv.operand = argv[i];
    const command = inv.command.?;
    if (!safePath(inv.operand, command != .new and command != .inspect) or (command == .new and std.mem.indexOfScalar(u8, inv.operand, '/') != null)) return failed(inv, .invalid_arguments, .unsafe, i);
    i += 1;
    var seen_initial = false;
    var seen_profile = false;
    var seen_directory = false;
    var seen_target = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len == 0) return failed(inv, .invalid_arguments, .empty, i);
        if (command == .@"edit-project" and (std.mem.eql(u8, arg, "--commands") or std.mem.eql(u8, arg, "--into"))) {
            const commands = std.mem.eql(u8, arg, "--commands");
            if ((commands and inv.edit_commands != null) or (!commands and inv.edit_project_output != null)) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!safePath(argv[i], false)) return failed(inv, .invalid_arguments, .unsafe, i);
            if (commands) inv.edit_commands = argv[i] else inv.edit_project_output = argv[i];
        } else if (command == .@"create-scene" and std.mem.eql(u8, arg, "--into")) {
            if (inv.create_scene_output != null) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!safePath(argv[i], false)) return failed(inv, .invalid_arguments, .unsafe, i);
            inv.create_scene_output = argv[i];
        } else if (command == .@"build-scene" and (std.mem.eql(u8, arg, "--scene") or std.mem.eql(u8, arg, "--into"))) {
            const spec = std.mem.eql(u8, arg, "--scene");
            if ((spec and inv.scene_spec != null) or (!spec and inv.scene_output != null)) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!safePath(argv[i], false)) return failed(inv, .invalid_arguments, .unsafe, i);
            if (spec) inv.scene_spec = argv[i] else inv.scene_output = argv[i];
        } else if (command == .validate and std.mem.eql(u8, arg, "--source-only")) {
            if (inv.source_only) return failed(inv, .invalid_arguments, .duplicate, i);
            inv.source_only = true;
        } else if (command == .import and std.mem.eql(u8, arg, "--analyze-only")) {
            if (inv.analyze_only) return failed(inv, .invalid_arguments, .duplicate, i);
            inv.analyze_only = true;
        } else if (command == .import and std.mem.eql(u8, arg, "--pre-arrangement")) {
            if (inv.pre_arrangement) return failed(inv, .invalid_arguments, .duplicate, i);
            inv.pre_arrangement = true;
        } else if (command == .import and std.mem.eql(u8, arg, "--into")) {
            if (inv.import_destination != null) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!safePath(argv[i], false)) return failed(inv, .invalid_arguments, .unsafe, i);
            inv.import_destination = argv[i];
        } else if (command == .import and std.mem.eql(u8, arg, "--asset")) {
            if (argv.len - i < 4) return failed(inv, .invalid_arguments, .missing, i);
            if (inv.import_count == max_import_assets) return failed(inv, .argument_limit, .extra, i);
            if (argv[i + 1].len == 0) return failed(inv, .invalid_arguments, .empty, i + 1);
            if (!safePath(argv[i + 2], false)) return failed(inv, .invalid_arguments, .unsafe, i + 2);
            if (!safePath(argv[i + 3], false)) return failed(inv, .invalid_arguments, .unsafe, i + 3);
            project.validateRelativePath(argv[i + 3], .audio) catch return failed(inv, .invalid_arguments, .unsafe, i + 3);
            inv.import_assets[inv.import_count] = .{ .id = argv[i + 1], .source = argv[i + 2], .destination = argv[i + 3] };
            inv.import_count += 1;
            i += 3;
        } else if (command == .build and std.mem.eql(u8, arg, "--output")) {
            if (inv.bank_output != null) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!safePath(argv[i], false) or !std.mem.endsWith(u8, argv[i], ".smebank")) return failed(inv, .invalid_arguments, .unsafe, i);
            inv.bank_output = argv[i];
        } else if (command == .preview and std.mem.eql(u8, arg, "--runtime")) {
            if (inv.preview_runtime_explicit) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            inv.preview_runtime_explicit = true;
            i += 1;
            if (std.mem.eql(u8, argv[i], "v1")) inv.preview_runtime = .v1 else if (std.mem.eql(u8, argv[i], "compatibility")) inv.preview_runtime = .compatibility else return failed(inv, .invalid_arguments, .unsupported_target, i);
        } else if (command == .preview and std.mem.eql(u8, arg, "--render-only")) {
            if (inv.render_only) return failed(inv, .invalid_arguments, .duplicate, i);
            inv.render_only = true;
        } else if (command == .preview and std.mem.eql(u8, arg, "--parameter-sampling")) {
            if (inv.preview_parameter_sampling_explicit) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            inv.preview_parameter_sampling_explicit = true;
            inv.preview_parameter_sampling_index = i;
            i += 1;
            if (std.mem.eql(u8, argv[i], "accepted-only")) inv.preview_parameter_sampling = .accepted_only else if (std.mem.eql(u8, argv[i], "observed-control-v1")) inv.preview_parameter_sampling = .observed_control_v1 else return failed(inv, .invalid_arguments, .invalid_value, i);
        } else if (command == .preview and (std.mem.eql(u8, arg, "--into") or std.mem.eql(u8, arg, "--frames"))) {
            const destination = std.mem.eql(u8, arg, "--into");
            if ((destination and inv.preview_output != null) or (!destination and inv.preview_frames != null)) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (destination) {
                if (!safePath(argv[i], false)) return failed(inv, .invalid_arguments, .unsafe, i);
                inv.preview_output = argv[i];
            } else {
                inv.preview_frames = parseFrame(argv[i]) orelse return failed(inv, .invalid_arguments, .invalid_value, i);
                if (inv.preview_frames.? == 0) return failed(inv, .invalid_arguments, .invalid_value, i);
            }
        } else if (command == .preview and std.mem.eql(u8, arg, "--crossfade-binding")) {
            if (argv.len - i < 3) return failed(inv, .invalid_arguments, .missing, i);
            if (inv.preview_crossfade_binding_count == inv.preview_crossfade_bindings.len) return failed(inv, .argument_limit, .extra, i);
            if (argv[i + 1].len == 0) return failed(inv, .invalid_arguments, .empty, i + 1);
            if (argv[i + 2].len == 0) return failed(inv, .invalid_arguments, .empty, i + 2);
            for (inv.preview_crossfade_bindings[0..inv.preview_crossfade_binding_count]) |binding| {
                if (std.mem.eql(u8, binding.transition, argv[i + 1])) return failed(inv, .invalid_arguments, .duplicate, i);
            }
            const curve: @FieldType(PreviewCrossfadeBinding, "curve") = if (std.mem.eql(u8, argv[i + 2], "linear")) .linear else if (std.mem.eql(u8, argv[i + 2], "equal-power")) .equal_power else return failed(inv, .invalid_arguments, .invalid_value, i + 2);
            inv.preview_crossfade_bindings[inv.preview_crossfade_binding_count] = .{
                .transition = argv[i + 1],
                .curve = curve,
                .argument_index = i,
            };
            inv.preview_crossfade_binding_count += 1;
            i += 2;
        } else if (command == .preview and (std.mem.eql(u8, arg, "--layer-gain-binding") or std.mem.eql(u8, arg, "--layer-gain-binding-frames"))) {
            const with_frames = std.mem.eql(u8, arg, "--layer-gain-binding-frames");
            const count: usize = if (with_frames) 4 else 2;
            if (argv.len - i <= count) return failed(inv, .invalid_arguments, .missing, i);
            if (inv.preview_layer_gain_binding_count == inv.preview_layer_gain_bindings.len) return failed(inv, .argument_limit, .extra, i);
            if (argv[i + 1].len == 0) return failed(inv, .invalid_arguments, .empty, i + 1);
            if (argv[i + 2].len == 0) return failed(inv, .invalid_arguments, .empty, i + 2);
            for (inv.preview_layer_gain_bindings[0..inv.preview_layer_gain_binding_count]) |binding| {
                if (std.mem.eql(u8, binding.layer, argv[i + 1])) return failed(inv, .invalid_arguments, .duplicate, i);
            }
            const attack = if (with_frames) parseDurationFrames(argv[i + 3]) orelse return failed(inv, .invalid_arguments, .invalid_value, i + 3) else 0;
            const release = if (with_frames) parseDurationFrames(argv[i + 4]) orelse return failed(inv, .invalid_arguments, .invalid_value, i + 4) else 0;
            inv.preview_layer_gain_bindings[inv.preview_layer_gain_binding_count] = .{
                .layer = argv[i + 1],
                .parameter = argv[i + 2],
                .attack_frames = attack,
                .release_frames = release,
                .argument_index = i,
            };
            inv.preview_layer_gain_binding_count += 1;
            i += count;
        } else if (command == .preview and (std.mem.eql(u8, arg, "--state-at") or std.mem.eql(u8, arg, "--parameter-at") or std.mem.eql(u8, arg, "--context-at") or std.mem.eql(u8, arg, "--pause-at") or std.mem.eql(u8, arg, "--resume-at") or std.mem.eql(u8, arg, "--stop-at"))) {
            const state = std.mem.eql(u8, arg, "--state-at");
            const parameter = std.mem.eql(u8, arg, "--parameter-at");
            const context = std.mem.eql(u8, arg, "--context-at");
            const count: usize = if (parameter or context) 3 else if (state) 2 else 1;
            if (i + count >= argv.len) return failed(inv, .invalid_arguments, .missing, i);
            if (inv.preview_request_count == inv.preview_requests.len) return failed(inv, .argument_limit, .extra, i);
            const index = i;
            i += 1;
            const frame = parseFrame(argv[i]) orelse return failed(inv, .invalid_arguments, .invalid_value, i);
            if (context and frame == 0) return failed(inv, .invalid_arguments, .invalid_value, i);
            if (inv.preview_request_count != 0 and frame < inv.preview_requests[inv.preview_request_count - 1].frame) return failed(inv, .invalid_arguments, .invalid_value, i);
            if (state or parameter or context) i += 1;
            if ((state or parameter or context) and argv[i].len == 0) return failed(inv, .invalid_arguments, .empty, i);
            var request: PreviewRequest = .{
                .frame = frame,
                .kind = if (context) .context else if (parameter) .parameter else if (state) .state else if (std.mem.eql(u8, arg, "--pause-at")) .pause else if (std.mem.eql(u8, arg, "--resume-at")) .@"resume" else .stop,
                .state = if (state) argv[i] else "",
                .parameter = if (parameter) argv[i] else "",
                .context = if (context) argv[i] else "",
                .argument_index = index,
            };
            if (parameter) {
                i += 1;
                request.value = std.fmt.parseFloat(f32, argv[i]) catch return failed(inv, .invalid_arguments, .invalid_value, i);
                if (!std.math.isFinite(request.value)) return failed(inv, .invalid_arguments, .invalid_value, i);
            } else if (context) {
                i += 1;
                if (argv[i].len == 0) return failed(inv, .invalid_arguments, .empty, i);
                request.context_value = argv[i];
            }
            inv.preview_requests[inv.preview_request_count] = request;
            inv.preview_request_count += 1;
        } else if (command == .new and std.mem.eql(u8, arg, "--profiles-directory")) {
            if (seen_directory) return failed(inv, .invalid_arguments, .duplicate, i);
            seen_directory = true;
            inv.options.profiles_directory = true;
        } else if (command == .new and (std.mem.eql(u8, arg, "--initial-state") or std.mem.eql(u8, arg, "--profile"))) {
            const initial = std.mem.eql(u8, arg, "--initial-state");
            if ((initial and seen_initial) or (!initial and seen_profile)) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (argv[i].len == 0) return failed(inv, .invalid_arguments, .empty, i);
            if (initial) {
                seen_initial = true;
                inv.options.initial_state = argv[i];
                inv.initial_state_index = i;
            } else {
                seen_profile = true;
                inv.options.profile = argv[i];
                inv.profile_index = i;
            }
        } else if (command == .migrate and std.mem.eql(u8, arg, "--to")) {
            if (seen_target) return failed(inv, .invalid_arguments, .duplicate, i);
            if (i + 1 == argv.len or option(argv[i + 1])) return failed(inv, .invalid_arguments, .missing, i);
            i += 1;
            if (!std.mem.eql(u8, argv[i], project.source_schema)) return failed(inv, .invalid_arguments, .unsupported_target, i);
            seen_target = true;
        } else return failed(inv, .invalid_arguments, if (option(arg)) .unknown else .extra, i);
    }
    if (command == .preview and (inv.preview_output != null or inv.preview_frames != null or inv.preview_request_count != 0 or inv.preview_layer_gain_binding_count != 0 or inv.preview_crossfade_binding_count != 0 or inv.preview_runtime_explicit or inv.preview_parameter_sampling_explicit or inv.render_only)) {
        if (inv.preview_parameter_sampling_explicit) {
            if (!inv.preview_runtime_explicit or inv.preview_runtime != .v1 or !inv.render_only) return failed(inv, .invalid_arguments, .unsupported_target, inv.preview_parameter_sampling_index);
            // Sampling is meaningful only for explicitly supplied bindings.
            // Check after parsing so the option can precede those bindings.
            if (inv.preview_layer_gain_binding_count == 0) return failed(inv, .invalid_arguments, .missing, inv.preview_parameter_sampling_index);
        }
        if (inv.preview_layer_gain_binding_count != 0 and (!inv.preview_runtime_explicit or inv.preview_runtime != .v1 or !inv.render_only)) return failed(inv, .invalid_arguments, .unsupported_target, null);
        if (inv.preview_crossfade_binding_count != 0 and (!inv.preview_runtime_explicit or inv.preview_runtime != .v1 or !inv.render_only)) return failed(inv, .invalid_arguments, .unsupported_target, null);
        for (inv.preview_requests[0..inv.preview_request_count]) |request| {
            if (request.kind == .parameter and (inv.preview_runtime != .v1 or !inv.render_only)) return failed(inv, .invalid_arguments, .unsupported_target, null);
            if (request.kind == .context and (!inv.preview_runtime_explicit or inv.preview_runtime != .v1 or !inv.render_only or inv.preview_crossfade_binding_count != 0)) return failed(inv, .invalid_arguments, .unsupported_target, null);
        }
        if (inv.render_only and inv.preview_runtime != .v1) return failed(inv, .invalid_arguments, .unsupported_target, null);
        if (inv.preview_output == null or inv.preview_frames == null) return failed(inv, .invalid_arguments, .missing, null);
        for (inv.preview_requests[0..inv.preview_request_count]) |request| if (request.frame >= inv.preview_frames.?) return failed(inv, .invalid_arguments, .invalid_value, request.argument_index + 1);
    }
    if (command == .import) {
        if (inv.analyze_only and (inv.import_count != 0 or inv.import_destination != null or inv.pre_arrangement)) return failed(inv, .invalid_arguments, .extra, null);
        if (inv.pre_arrangement and inv.import_destination == null) return failed(inv, .invalid_arguments, .missing, null);
        if ((inv.import_count == 0) != (inv.import_destination == null)) return failed(inv, .invalid_arguments, .missing, null);
    }
    if (command == .@"edit-project" and (inv.edit_commands == null or inv.edit_project_output == null)) return failed(inv, .invalid_arguments, .missing, null);
    if (command == .@"create-scene" and inv.create_scene_output == null) return failed(inv, .invalid_arguments, .missing, null);
    if (command == .@"build-scene" and (inv.scene_spec == null or inv.scene_output == null)) return failed(inv, .invalid_arguments, .missing, null);
    if (command == .migrate and !seen_target) return failed(inv, .invalid_arguments, .missing, null);
    return inv;
}

// Binding durations use the public u64 frame domain, not capture/request
// bounds or quantum alignment. Only unsigned decimal digits are accepted.
fn parseDurationFrames(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    for (value) |byte| if (byte < '0' or byte > '9') return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

fn parseFrame(value: []const u8) ?u32 {
    if (value.len == 0) return null;
    for (value) |byte| if (byte < '0' or byte > '9') return null;
    const number = std.fmt.parseInt(u32, value, 10) catch return null;
    if (number > preview.max_frames or number % preview.quantum_frames != 0) return null;
    return number;
}

fn optionValueCount(command: []const u8, token: []const u8) usize {
    if (std.mem.eql(u8, command, "new")) {
        if (std.mem.eql(u8, token, "--initial-state") or std.mem.eql(u8, token, "--profile")) return 1;
    } else if (std.mem.eql(u8, command, "edit-project")) {
        if (std.mem.eql(u8, token, "--commands") or std.mem.eql(u8, token, "--into")) return 1;
    } else if (std.mem.eql(u8, command, "create-scene")) {
        if (std.mem.eql(u8, token, "--into")) return 1;
    } else if (std.mem.eql(u8, command, "build-scene")) {
        if (std.mem.eql(u8, token, "--scene") or std.mem.eql(u8, token, "--into")) return 1;
    } else if (std.mem.eql(u8, command, "build")) {
        if (std.mem.eql(u8, token, "--output")) return 1;
    } else if (std.mem.eql(u8, command, "import")) {
        if (std.mem.eql(u8, token, "--asset")) return 3;
        if (std.mem.eql(u8, token, "--into")) return 1;
    } else if (std.mem.eql(u8, command, "preview")) {
        if (std.mem.eql(u8, token, "--parameter-at") or std.mem.eql(u8, token, "--context-at")) return 3;
        if (std.mem.eql(u8, token, "--layer-gain-binding")) return 2;
        if (std.mem.eql(u8, token, "--crossfade-binding")) return 2;
        if (std.mem.eql(u8, token, "--layer-gain-binding-frames")) return 4;
        if (std.mem.eql(u8, token, "--state-at")) return 2;
        for ([_][]const u8{ "--into", "--frames", "--pause-at", "--resume-at", "--stop-at", "--runtime", "--parameter-sampling" }) |name| {
            if (std.mem.eql(u8, token, name)) return 1;
        }
    }
    return 0;
}
