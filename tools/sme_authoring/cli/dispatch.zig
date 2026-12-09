//! Headless authoring frontend over shared project/media/compiler consumers.
const std = @import("std");
const project = @import("sme-author-project");
pub const create_scene = @import("sme-author-create-scene");
pub const edit_scene = @import("sme-author-edit-scene");
pub const scene_bundle = @import("sme-author-scene-bundle");
pub const pipeline = @import("sme-author-pipeline");
pub const preview = @import("sme-author-preview");
pub const preview_bundle = @import("sme-author-preview-bundle");
pub const preview_v1 = @import("sme-author-preview-v1");
pub const preview_v1_bundle = @import("sme-author-preview-v1-bundle");
pub const ingestion = @import("sme-author-import");
pub const arguments = @import("arguments.zig");
pub const diagnostics = @import("diagnostics_json.zig");
pub const output = @import("output.zig");
pub const version = "sme-compiler cli=1 source=bugu.music.source/v1 diagnostics=1\n";
pub const help =
    \\Usage:
    \\  sme-compiler --help
    \\  sme-compiler --version
    \\  sme-compiler [--diagnostics-json REPORT] new NAME [--initial-state ID] [--profile ID] [--profiles-directory]
    \\  sme-compiler [--diagnostics-json REPORT] validate PROJECT [--source-only]
    \\  sme-compiler [--diagnostics-json REPORT] import PROJECT [--analyze-only]
    \\  sme-compiler [--diagnostics-json REPORT] import PROJECT --into FRESH_PROJECT --asset SOUND SOURCE audio/DEST [--asset ...]
    \\  sme-compiler [--diagnostics-json REPORT] import PROJECT --pre-arrangement --into FRESH_PROJECT --asset SOUND SOURCE audio/DEST [--asset ...]
    \\  sme-compiler [--diagnostics-json REPORT] build PROJECT [--output BANK.smebank]
    \\  sme-compiler [--diagnostics-json REPORT] edit-project PROJECT --commands PLAN --into NEW_PROJECT
    \\  sme-compiler [--diagnostics-json REPORT] check-scene inputs/recipe.json
    \\  sme-compiler [--diagnostics-json REPORT] create-scene inputs/recipe.json --into FRESH_PROJECT
    \\  sme-compiler [--diagnostics-json REPORT] build-scene PROJECT --scene SPEC --into FRESH_BUNDLE
    \\  sme-compiler [--diagnostics-json REPORT] inspect-scene BUNDLE
    \\  sme-compiler [--diagnostics-json REPORT] inspect BANK
    \\  sme-compiler [--diagnostics-json REPORT] preview PROJECT --into FRESH_DIRECTORY --frames N [--state-at FRAME STATE] [--pause-at FRAME] [--resume-at FRAME] [--stop-at FRAME]
    \\  sme-compiler [--diagnostics-json REPORT] preview PROJECT --runtime v1 --render-only --into FRESH_DIRECTORY --frames N [request options]
    \\    [--layer-gain-binding LAYER PARAMETER] [--parameter-at FRAME PARAMETER VALUE] (V1 render-only)
    \\    [--context-at FRAME CONTEXT VALUE] (V1 render-only)
    \\    [--layer-gain-binding-frames LAYER PARAMETER ATTACK_FRAMES RELEASE_FRAMES] (V1 render-only)
    \\    [--crossfade-binding TRANSITION linear|equal-power] (V1 render-only)
    \\  sme-compiler [--diagnostics-json REPORT] migrate PROJECT --to bugu.music.source/v1
    \\
    \\Source-only validate checks syntax, types, references, metadata, layout and files.
    \\Plain validate runs the real shared build gate without writing a bank.
    \\import --analyze-only measures declared media without importing files into the project.
    \\import --into captures selected original files into arranged source slots and publishes a fresh project.
    \\Fresh import requires trusted reservation and private internal staging authority; empty private containers remain.
    \\Its publication currently requires POSIX private-directory permission support.
    \\--pre-arrangement explicitly imports source assets and preliminary quality without storage or build qualification.
    \\Unarranged sounds retain the real InvalidStorageDecision gate. No marker-file grammar is invented.
    \\build --output requires a fresh .smebank path with existing parents.
    \\inspect uses the existing compiled-bank loader. These commands print JSON reports.
    \\build-scene reads SPEC relative to PROJECT, runs the ordinary compiler, and publishes a fresh three-file bundle.
    \\Scene files are bank.smebank, scene-script.json, manifest.json; inspect-scene verifies this exact inventory.
    \\edit-project creates a fresh non-destructive branch; commands and reports must be outside PROJECT.
    \\check-scene runs the same real media import and quality gates without project publication or staging.
    \\Its JSON identities describe exactly the checked recipe and original source bytes; no runtime is run.
    \\create-scene imports 16 sources under the recipe parent into a fresh editable fixed-profile project.
    \\Recipe must be below an input subdirectory; project/report outputs must be outside that directory.
    \\Legacy recipes require actual RIFF/WAVE 48000Hz mono 384000-frame sources, with no Opus or implicit SRC.
    \\Explicit scene-recipe/constant-tempo-v1 requires canonical PCM16 mono48k sources at its exact four-bar length.
    \\Its immutable BPM is 120,125,128,144 or150; initialize the source staging with constant-tempo-author.json.
    \\It requires explicit fixed timing; no automatic cues, arbitrary graph/timing, bank build or playback.
    \\Scene integrity inspection is not runtime admission/playback, replay, or a complete product qualification.
    \\Fresh scene publication retains empty private staging containers, reporting their location as unverified.
    \\Default preview performs a real build, resident/stereo public-runtime capture and fresh-owner replay.
    \\Explicit --runtime v1 --render-only uses the actual integrated V1 stereo owner and supports its admitted streaming banks.
    \\V1 replay, authored graph/policy playback and matching-layout V1 output remain unavailable; no fallback is used.
    \\N is 256..524288, aligned to 256 frames. Requests preserve argv order and precede N.
    \\The initial state is submitted at frame zero; extra requests start at ID two.
    \\Context VALUE follows its declared type: true/false, signed decimal i64, Q16-range f32, or nonzero decimal u64 ID.
    \\Integers allow one optional + or - sign; integers/IDs reject hex, separators and floating-point forms.
    \\Context requires FRAME > 0 and no crossfade bindings; FRAME is submission, not application or audible time.
    \\Applied context can affect later state selection; it does not initialize the first selector, force reselection or resume.
    \\Every context must apply within the finite capture; Busy/errors and unfinished context requests fail without retry.
    \\V1 parameter preview requires explicit session-owned layer-gain bindings; values must be finite.
    \\--parameter-sampling accepted-only|observed-control-v1 selects actual Control sampling.
    \\Explicit sampling requires a binding; sampling remains Control-rate, not sample-continuous smoothing.
    \\Bindings use authored gain curves and reject out-of-range outputs; no project or bank format is changed.
    \\--layer-gain-binding uses zero attack/release; --layer-gain-binding-frames supplies both durations.
    \\Durations are unsigned decimal u64 frames (0..18446744073709551615), with no quantum alignment.
    \\Both binding forms require explicit --runtime v1 --render-only and share the seven-binding, unique-layer limit.
    \\--crossfade-binding selects a session-owned host curve by authored transition name and release-profile streaming.
    \\It does not author fade length or bypass actual DIRECT/tail/ownership admission; unbound fades remain rejected.
    \\Required missing producers fail closed. Bare import/build/preview are unavailable.
    \\No historical source migration paths are implemented; migrate makes no changes.
    \\Paths are safe forward-slash relative paths beneath the invocation directory.
    \\REPORT must be a fresh .json file with existing parents. PROJECT may be '.'.
    \\Bank/report outputs cannot use a selected project's audio/, markers/, profiles/, .sme-recovery/
    \\or project.toml namespace. Use an existing reports/ directory or an outside path.
    \\No aliases, --key=value, -- delimiter, stdin, implicit project, or environment expansion.
    \\Exit codes: 0 success; 2 usage; 3 invalid source/project; 4 IO/output; 5 unavailable; 6 internal/resource.
    \\
;
pub const Options = struct { edit_scene_fault: edit_scene.Fault = .none, create_scene_fault: create_scene.Fault = .none, scene_fault: scene_bundle.Fault = .none, report_fault: output.Fault = .none, bank_fault: output.Fault = .none, import_fault: ingestion.Fault = .none, human_output_failure: bool = false, preview_fault: preview_bundle.Fault = .none };

fn capture(result: *diagnostics.Result, err: anyerror, context: project.ProjectDiagnostic, writing: bool) void {
    if (context.synthetic) {
        result.primary = diagnostics.internal(err);
        result.exit_code = 6;
    } else if (diagnostics.domainFailure(err, context)) |d| {
        result.primary = d;
        result.exit_code = 3;
    } else if (err == error.PathAlreadyExists) {
        result.primary = diagnostics.ioFailure(.exists, .create, .project);
        result.exit_code = 4;
    } else if (diagnostics.isIoError(err)) {
        result.primary = diagnostics.ioFailure(if (writing) .output else .input, if (writing) .create else .open, if (writing) .project else .input);
        result.exit_code = 4;
    } else {
        result.primary = diagnostics.internal(err);
        result.exit_code = 6;
    }
}
fn validateNewOptions(allocator: std.mem.Allocator, inv: arguments.Invocation, result: *diagnostics.Result) bool {
    // Core is the only ID validator. Isolate each explicit option to attribute
    // an argument error accurately, without parsing or inventing another grammar.
    for ([_]struct { index: ?usize, options: project.NewOptions }{
        .{ .index = inv.initial_state_index, .options = .{ .initial_state = inv.options.initial_state } },
        .{ .index = inv.profile_index, .options = .{ .profile = inv.options.profile } },
    }) |item| if (item.index) |index| {
        var probe = project.new(allocator, item.options) catch |err| {
            if (err == error.OutOfMemory) {
                result.primary = diagnostics.internal(err);
                result.exit_code = 6;
            } else if (diagnostics.domainFailure(err, .{}) != null) {
                result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = index });
                result.exit_code = 2;
            } else {
                result.primary = diagnostics.internal(err);
                result.exit_code = 6;
            }
            return false;
        };
        probe.deinit();
    };
    return true;
}
fn execute(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    const command = inv.command.?;
    if (command == .@"edit-project") {
        executeEditProject(allocator, io, root, inv, result, stdout, options);
        return;
    }
    if (command == .@"check-scene") {
        executeCheckScene(allocator, io, root, inv, result, stdout, options);
        return;
    }
    if (command == .@"create-scene") {
        executeCreateScene(allocator, io, root, inv, result, stdout, options);
        return;
    }
    if (command == .preview and inv.preview_runtime == .v1 and !inv.render_only) {
        result.exit_code = 5;
        result.primary = diagnostics.previewV1ReplayUnavailable();
        return;
    }
    if (command == .@"build-scene" or command == .@"inspect-scene") {
        executeScene(allocator, io, root, inv, result, stdout, options);
        return;
    }
    if (command == .new) {
        if (!validateNewOptions(allocator, inv, result)) return;
        var created = project.create(allocator, io, root, inv.operand, inv.options) catch |err| {
            if (err == error.InvalidProjectPath) {
                result.exit_code = 2;
                result.primary = diagnostics.usage(.{ .reason = .unsafe, .argument_index = inv.operand_index });
            } else capture(result, err, .{}, true);
            return;
        };
        defer created.deinit();
        const hash = diagnostics.hash(created.canonicalSource());
        result.project_hash = hash;
        result.outputs = .{ .{ .kind = .project_source, .hash = hash }, .{ .kind = .project_ignore, .hash = diagnostics.hash("/.sme-recovery/\n") } };
        result.output_count = 2;
        result.primary = diagnostics.success(true);
        return;
    }
    if (command == .import and inv.import_destination != null) {
        importProject(allocator, io, root, inv, result, stdout, options);
        return;
    }
    if ((command == .preview and inv.preview_output == null) or (command == .import and !inv.analyze_only) or (command == .build and inv.bank_output == null)) {
        result.exit_code = 5;
        result.primary = diagnostics.unavailable(switch (command) {
            .import => .shared_media_import,
            .build => .shared_media_build,
            else => .headless_runtime_preview,
        });
        return;
    }
    if (command == .inspect) {
        inspect(allocator, io, root, inv.operand, result, stdout, options);
        return;
    }
    var bank_sink: ?output.Sink = null;
    defer if (bank_sink) |*value| value.deinit(io);
    if (inv.bank_output) |path| {
        if (reportConflictsWithInput(inv, path) or (inv.report != null and std.ascii.eqlIgnoreCase(path, inv.report.?))) {
            result.exit_code = 4;
            result.primary = diagnostics.ioFailure(.output, .create, .compiled_bank);
            return;
        }
        bank_sink = output.Sink.reserveBank(io, root, path, pipeline.compiler.schema.Limits.bank_bytes, options.bank_fault) catch |err| {
            result.exit_code = 4;
            result.primary = diagnostics.ioFailure(if (err == error.PathAlreadyExists) .exists else .output, .create, .compiled_bank);
            return;
        };
    }
    var opened = output.openRoot(io, root, inv.operand) catch |err| {
        if (diagnostics.isIoError(err)) {
            result.exit_code = 4;
            result.primary = diagnostics.ioFailure(.input, .open, .input);
        } else {
            result.exit_code = 6;
            result.primary = diagnostics.internal(err);
        }
        return;
    };
    defer opened.deinit(io);
    var context: project.ProjectDiagnostic = .{};
    var read = project.readDiagnosed(allocator, io, opened.dir, &context) catch |err| {
        capture(result, err, context, false);
        return;
    };
    defer read.deinit();
    result.project_hash = diagnostics.hash(read.canonicalSource());
    if (command == .preview) {
        executePreview(allocator, io, root, opened.dir, &read, inv, result, stdout, options);
        return;
    }
    if (command == .migrate) {
        result.exit_code = 5;
        result.primary = .{ .code = "migration.NoHistoricalPath", .message_key = "migration.no_historical_path", .args = .migration, .message = "No supported historical source migration path is available. No project files were changed." };
    } else if (command == .validate and inv.source_only) {
        result.primary = diagnostics.success(false);
    } else {
        var resolver: pipeline.media.DirectoryResolver = .{ .io = io, .dir = opened.dir };
        var failure: pipeline.Failure = .{};
        var product = (if (command == .import)
            pipeline.importMedia(allocator, &read, resolver.resolver(), .{}, &failure)
        else
            pipeline.build(allocator, &read, resolver.resolver(), .{}, &failure)) catch |err| {
            capturePipeline(result, err, failure);
            return;
        };
        defer product.deinit();
        if (!writeDetails(allocator, product.report(), stdout, options, result)) return;
        if (bank_sink) |*value| {
            value.commit(io, product.bytes.?, options.bank_fault) catch |err| {
                result.exit_code = 4;
                result.primary = diagnostics.ioFailure(if (err == error.PathAlreadyExists) .exists else .output, .publish, .compiled_bank);
                return;
            };
            result.outputs[0] = .{ .kind = .compiled_bank, .hash = diagnostics.hash(product.bytes.?) };
            result.output_count = 1;
        }
        result.primary = diagnostics.pipelineSuccess(if (command == .import) .media else .compiled, bank_sink != null);
    }
}
fn importProject(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    const destination = inv.import_destination.?;
    if (protectedProjectPath(inv.operand, destination)) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .create, .project);
        return;
    }
    const slash = std.mem.lastIndexOfScalar(u8, destination, '/');
    var parent = output.openRoot(io, root, if (slash) |i| destination[0..i] else ".") catch |err| {
        capture(result, err, .{}, true);
        return;
    };
    defer parent.deinit(io);
    const leaf = if (slash) |i| destination[i + 1 ..] else destination;
    if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.exists, .create, .project);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            capture(result, err, .{}, true);
            return;
        },
    }
    var opened = output.openRoot(io, root, inv.operand) catch |err| {
        capture(result, err, .{}, false);
        return;
    };
    defer opened.deinit(io);
    var context: project.ProjectDiagnostic = .{};
    var input = project.readSourceDiagnosed(allocator, io, opened.dir, &context) catch |err| {
        capture(result, err, context, false);
        return;
    };
    defer input.deinit();
    result.project_hash = diagnostics.hash(input.canonicalSource());
    var original: pipeline.media.DirectoryResolver = .{ .io = io, .dir = opened.dir };
    var incoming: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    var assets: [arguments.max_import_assets]ingestion.AssetInput = undefined;
    for (inv.import_assets[0..inv.import_count], assets[0..inv.import_count]) |asset, *value| value.* = .{
        .id = asset.id,
        .source = asset.source,
        .destination = asset.destination,
    };
    if (inv.pre_arrangement)
        completeImport(true, allocator, io, &input, original.resolver(), incoming.resolver(), assets[0..inv.import_count], parent.dir, leaf, result, stdout, options)
    else
        completeImport(false, allocator, io, &input, original.resolver(), incoming.resolver(), assets[0..inv.import_count], parent.dir, leaf, result, stdout, options);
}
fn completeImport(comptime pre_arrangement: bool, allocator: std.mem.Allocator, io: std.Io, input: *const project.Project, original: pipeline.media.SourceResolver, incoming: pipeline.media.SourceResolver, assets: []const ingestion.AssetInput, parent: std.Io.Dir, leaf: []const u8, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var failure: pipeline.Failure = .{};
    var prepared = (if (pre_arrangement)
        ingestion.preparePreArrangement(allocator, input, original, incoming, assets, .{}, &failure)
    else
        ingestion.prepare(allocator, input, original, incoming, assets, .{}, &failure)) catch |err| {
        if (failure.stage == .source_edit) {
            if (diagnostics.domainFailure(err, .{})) |diagnostic| {
                result.exit_code = 3;
                result.primary = diagnostic;
                result.primary.?.args = .{ .pipeline_failure = failure };
                return;
            }
        }
        capturePipeline(result, err, failure);
        return;
    };
    defer prepared.deinit();
    const source_hash = diagnostics.hash(prepared.document.canonicalSource());
    result.project_hash = source_hash;
    if (pre_arrangement) {
        if (!writePreArrangementDetails(allocator, &prepared, stdout, options, result)) return;
    } else if (!writeDetails(allocator, prepared.analysis.report(), stdout, options, result)) return;
    var publication: ingestion.PublicationStatus = .{};
    prepared.publish(io, parent, leaf, options.import_fault, &publication) catch |err| {
        result.exit_code = if (err == error.OutOfMemory) 6 else 4;
        result.primary = diagnostics.importPublicationFailure(err, publication);
        return;
    };
    result.outputs = .{ .{ .kind = .project_source, .hash = source_hash }, .{ .kind = .project_ignore, .hash = diagnostics.hash("/.sme-recovery/\n") } };
    result.output_count = 2;
    result.primary = if (pre_arrangement) diagnostics.preArrangementImportSuccess(assets.len, prepared.assets.len, publication) else diagnostics.importSuccess(assets.len, prepared.assets.len, publication);
}
fn capturePipeline(result: *diagnostics.Result, err: anyerror, failure: pipeline.Failure) void {
    result.primary = diagnostics.pipelineFailure(err, failure);
    result.exit_code = if (std.mem.startsWith(u8, result.primary.?.code, "internal.")) 6 else if (err == error.MissingRequiredPass or err == error.UnsupportedOperation) 5 else if (err == error.SourceReadFailed) 4 else 3;
}
fn writeDetails(allocator: std.mem.Allocator, view: pipeline.reports.View, stdout: *std.Io.Writer, options: Options, result: *diagnostics.Result) bool {
    const buffer = allocator.alloc(u8, pipeline.reports.max_bytes) catch |err| {
        result.exit_code = 6;
        result.primary = diagnostics.internal(err);
        return false;
    };
    defer allocator.free(buffer);
    const bytes = pipeline.reports.render(view, buffer) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    if (options.human_output_failure) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    }
    stdout.writeAll(bytes) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    stdout.flush() catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    return true;
}
fn writePreArrangementDetails(allocator: std.mem.Allocator, prepared: *const ingestion.PreparedPreArrangement, stdout: *std.Io.Writer, options: Options, result: *diagnostics.Result) bool {
    const buffer = allocator.alloc(u8, pipeline.reports.max_bytes) catch |err| {
        result.exit_code = 6;
        result.primary = diagnostics.internal(err);
        return false;
    };
    defer allocator.free(buffer);
    const bytes = prepared.renderReport(buffer) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    if (options.human_output_failure) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    }
    stdout.writeAll(bytes) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    stdout.flush() catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    return true;
}

fn inspect(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    // Reuse the existing nonblocking, no-follow ordinary-file reader. This is
    // byte input only; parsing/admission belongs to the normal bank loader.
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = root };
    const resolver = directory.resolver();
    const bytes = resolver.read(resolver.context, allocator, .{ .sound = 0, .path = path }, pipeline.compiler.schema.Limits.bank_bytes) catch |err| {
        if (err == error.SourceReadFailed) {
            result.exit_code = 4;
            result.primary = diagnostics.ioFailure(.input, .open, .input);
        } else capturePipeline(result, err, .{ .stage = .inspect });
        return;
    };
    defer allocator.free(bytes);
    var loaded = pipeline.inspect(allocator, bytes) catch |err| {
        capturePipeline(result, err, .{ .stage = .inspect });
        return;
    };
    defer loaded.deinit();
    if (!writeDetails(allocator, pipeline.inspectReport(&loaded, bytes), stdout, options, result)) return;
    result.primary = diagnostics.pipelineSuccess(.inspected, false);
}
fn reportFailure(result: *diagnostics.Result, stderr: *std.Io.Writer) void {
    result.exit_code = 4;
    result.secondary = diagnostics.ioFailure(.report, .publish, .diagnostics);
    // Fixed, allocation-free fallback. Committed artifacts are never rolled
    // back to pretend the project and report were one transaction.
    stderr.writeAll("io.DiagnosticsOutputFailed: The requested diagnostics report could not be committed.\n") catch {};
    if (result.output_count != 0) stderr.writeAll(if (result.command == .import) "The imported project remains committed.\n" else switch (result.outputs[0].kind) {
        .compiled_bank => "The requested compiled bank remains committed.\n",
        .preview_bundle => "The requested preview group remains committed.\n",
        .scene_bundle => "The requested scene bundle remains committed.\n",
        .scene_project => "The requested editable scene project remains committed.\n",
        else => "project.toml and .gitignore remain committed in the created project.\n",
    }) catch {};
    stderr.flush() catch {};
}
// Reserved source/recovery namespaces cannot hold a requested report. This
// preflight also protects later/malformed source records that the sole parser
// has not reached yet; no second parser or source re-read is needed.
fn reportConflictsWithInput(inv: arguments.Invocation, report: []const u8) bool {
    const command = inv.command orelse return false;
    if (command == .@"edit-project") {
        if (!arguments.safePath(inv.operand, true) or std.mem.eql(u8, inv.operand, ".") or atOrBelow(report, inv.operand)) return true;
        const commands = inv.edit_commands orelse return true;
        if (pathsOverlap(report, commands)) return true;
        if (inv.edit_project_output) |destination| if (pathsOverlap(destination, report)) return true;
    }
    if (command == .@"create-scene" or command == .@"check-scene") {
        const slash = std.mem.lastIndexOfScalar(u8, inv.operand, '/') orelse return true;
        if (atOrBelow(report, inv.operand[0..slash])) return true;
        if (inv.create_scene_output) |destination| if (pathsOverlap(destination, report)) return true;
    }
    if (command == .@"inspect-scene" and (std.mem.eql(u8, inv.operand, ".") or atOrBelow(report, inv.operand))) return true;
    if (command == .@"build-scene") {
        if (inv.scene_output) |destination| if (pathsOverlap(destination, report)) return true;
    }
    if (command == .import) {
        for (inv.import_assets[0..inv.import_count]) |asset| if (std.ascii.eqlIgnoreCase(asset.source, report)) return true;
        if (inv.import_destination) |destination| {
            if (std.ascii.eqlIgnoreCase(report, destination) or (report.len > destination.len and std.ascii.eqlIgnoreCase(report[0..destination.len], destination) and report[destination.len] == '/')) return true;
        }
    }
    if (std.ascii.eqlIgnoreCase(report, inv.operand)) return true;
    if (command == .inspect or command == .help or command == .version) return false;
    return protectedProjectPath(inv.operand, report);
}
fn protectedProjectPath(project_path: []const u8, report: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(project_path, report)) return true;
    const relative = if (std.mem.eql(u8, project_path, ".")) report else blk: {
        if (report.len <= project_path.len or !std.ascii.eqlIgnoreCase(report[0..project_path.len], project_path) or report[project_path.len] != '/') return false;
        break :blk report[project_path.len + 1 ..];
    };
    const first = relative[0 .. std.mem.indexOfScalar(u8, relative, '/') orelse relative.len];
    // Conservatively case-fold the portable ASCII reserved names so a
    // case-insensitive filesystem cannot create an input alias.
    for ([_][]const u8{ "audio", "markers", "profiles", ".sme-recovery", "project.toml" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(first, reserved)) return true;
    }
    return false;
}
/// Human output is finished before the last required report publication. Tests
/// can inject failures without modifying permissions on environment paths.
pub fn run(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, argv: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer, options: Options) diagnostics.Result {
    const inv = arguments.parse(argv);
    var result: diagnostics.Result = .{ .command = inv.command };
    if (inv.failure) |failure| {
        result.exit_code = 2;
        if (inv.command == .@"edit-project") {
            result.primary = diagnostics.editProjectFailure(error.InvalidArguments, .{}, .open, .{});
            result.secondary = diagnostics.usage(failure);
        } else result.primary = diagnostics.usage(failure);
    }
    if (inv.failure == null and (inv.command == .@"create-scene" or inv.command == .@"check-scene") and std.mem.lastIndexOfScalar(u8, inv.operand, '/') == null) {
        var failure: create_scene.Failure = .{};
        createField(&failure, "recipe", "separate_input_directory_required");
        createSceneError(&result, error.RecipeNeedsSeparateInputDirectory, failure, .open, .{});
        diagnostics.renderHuman(&result, stderr) catch {};
        stderr.flush() catch {};
        return result;
    }
    var sink: ?output.Sink = null;
    defer if (sink) |*value| value.deinit(io);
    if (inv.report) |path| {
        if (reportConflictsWithInput(inv, path) or (inv.preview_output != null and pathsOverlap(path, inv.preview_output.?))) {
            result.exit_code = 4;
            const d = if (inv.command == .@"edit-project") diagnostics.editProjectFailure(error.EditReportInputConflict, .{}, .create, .{}) else diagnostics.ioFailure(.output, .create, .diagnostics);
            if (result.primary == null) result.primary = d else result.secondary = d;
            diagnostics.renderHuman(&result, stderr) catch {};
            stderr.flush() catch {};
            return result;
        }
        if (inv.command == .@"create-scene" or inv.command == .@"check-scene") {
            checkCreateReportRoot(io, root, inv, path) catch |err| {
                result.exit_code = 4;
                var failure: create_scene.Failure = .{};
                createField(&failure, "--diagnostics-json", "report_outside_input_directory_required");
                const diagnostic = if (inv.command == .@"check-scene") diagnostics.checkSceneFailure(err, failure, .create) else diagnostics.createSceneFailure(err, failure, .create, .{});
                if (result.primary == null) result.primary = diagnostic else result.secondary = diagnostic;
                diagnostics.renderHuman(&result, stderr) catch {};
                stderr.flush() catch {};
                return result;
            };
        }
        if (inv.command == .@"edit-project") {
            checkEditReportRoot(io, root, inv, path) catch |err| {
                result.exit_code = 4;
                var failure: edit_scene.Failure = .{};
                editField(&failure, "--diagnostics-json", "report_must_not_alias_inputs");
                result.primary = diagnostics.editProjectFailure(err, failure, .create, .{});
                diagnostics.renderHuman(&result, stderr) catch {};
                stderr.flush() catch {};
                return result;
            };
        }
        sink = output.Sink.reserve(io, root, path, options.report_fault) catch |err| {
            result.exit_code = 4;
            const d = if (inv.command == .@"edit-project") diagnostics.editProjectFailure(err, .{}, .create, .{}) else diagnostics.ioFailure(if (err == error.PathAlreadyExists) .exists else .output, .create, .diagnostics);
            if (result.primary == null) result.primary = d else result.secondary = d;
            diagnostics.renderHuman(&result, stderr) catch {};
            stderr.flush() catch {};
            return result;
        };
    }
    if (inv.failure == null) {
        if (inv.command == .help or inv.command == .version) {
            stdout.writeAll(if (inv.command == .help) help else version) catch {
                result.exit_code = 4;
                result.primary = diagnostics.ioFailure(.output, .write, .human_output);
            };
        } else execute(allocator, io, root, inv, &result, stdout, options);
    }
    // Keep stdout a standalone JSON document for detailed operations. Status
    // prose remains on stderr and the requested diagnostic sink is still last.
    const detailed = inv.command == .@"check-scene" or inv.command == .@"edit-project" or inv.command == .@"create-scene" or inv.command == .@"build-scene" or inv.command == .@"inspect-scene" or (inv.command == .preview and inv.preview_output != null) or inv.command == .inspect or (inv.command == .validate and !inv.source_only) or (inv.command == .import and (inv.analyze_only or inv.import_destination != null)) or (inv.command == .build and inv.bank_output != null);
    const human = if (result.exit_code == 0 and !detailed) stdout else stderr;
    var human_failed = options.human_output_failure;
    diagnostics.renderHuman(&result, human) catch {
        human_failed = true;
    };
    human.flush() catch {
        human_failed = true;
    };
    if (human_failed) {
        result.exit_code = 4;
        const d = diagnostics.ioFailure(.output, .write, .human_output);
        // Keep the primary result, including real committed artifact status.
        if (result.primary == null) result.primary = d else result.secondary = d;
        stderr.writeAll("io.OutputUnavailable: A required human-output write failed.\n") catch {};
        stderr.flush() catch {};
    }
    if (sink) |*value| {
        var buffer: [64 * 1024]u8 = undefined;
        const bytes = diagnostics.renderJson(&result, &buffer) catch {
            reportFailure(&result, stderr);
            return result;
        };
        value.commit(io, bytes, options.report_fault) catch {
            reportFailure(&result, stderr);
            return result;
        };
    }
    return result;
}

fn atOrBelow(path: []const u8, parent: []const u8) bool {
    return std.ascii.eqlIgnoreCase(path, parent) or (path.len > parent.len and path[parent.len] == '/' and std.ascii.eqlIgnoreCase(path[0..parent.len], parent));
}
fn pathsOverlap(first: []const u8, second: []const u8) bool {
    return atOrBelow(first, second) or atOrBelow(second, first);
}
fn capturePreview(result: *diagnostics.Result, err: anyerror) void {
    result.primary = diagnostics.previewFailure(err, result.preview_failure);
    result.exit_code = if (std.mem.startsWith(u8, result.primary.?.code, "internal.") or err == error.DrainPending or result.preview_failure.cleanup_failed) 6 else if (err == error.UnsupportedCapability or err == error.UnsupportedOperation) 5 else 3;
}
fn decimalDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |digit| if (!std.ascii.isDigit(digit)) return false;
    return true;
}
fn parseContextValue(kind: pipeline.compiler.schema.ContextKind, text: []const u8) ?preview_v1.music.MusicContextValue {
    switch (kind) {
        .boolean => {
            if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
            return null;
        },
        .integer => {
            if (text.len == 0) return null;
            const digits = if (text[0] == '-' or text[0] == '+') text[1..] else text;
            if (!decimalDigits(digits)) return null;
            return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return null };
        },
        .scalar => {
            const value = std.fmt.parseFloat(f32, text) catch return null;
            // Use the exact runtime trace domain after conversion to the public
            // f32 payload. Integers and IDs never pass through floating point.
            _ = preview_v1.music.trace.schema.scalar(@as(f64, value)) catch return null;
            return .{ .scalar = value };
        },
        .id => {
            if (!decimalDigits(text)) return null;
            const value = std.fmt.parseInt(u64, text, 10) catch return null;
            if (value == 0) return null;
            return .{ .id = @enumFromInt(value) };
        },
    }
}
fn executePreview(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, input: std.Io.Dir, read: *const project.Project, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    const path = inv.preview_output.?;
    if (reportConflictsWithInput(inv, path) or (inv.report != null and pathsOverlap(path, inv.report.?)) or (!std.mem.eql(u8, inv.operand, ".") and atOrBelow(inv.operand, path))) {
        result.exit_code = 4;
        result.primary = previewOutputFailureFor(inv, error.InvalidCliPath, .create, .{});
        return;
    }
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const leaf = if (slash) |index| path[index + 1 ..] else path;
    var parent = output.openRoot(io, root, if (slash) |index| path[0..index] else ".") catch |err| {
        result.exit_code = 4;
        result.primary = previewOutputFailureFor(inv, err, .create, .{});
        return;
    };
    defer parent.deinit(io);
    if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
        result.exit_code = 4;
        result.primary = previewOutputFailureFor(inv, error.PathAlreadyExists, .create, .{});
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            result.exit_code = 4;
            result.primary = previewOutputFailureFor(inv, err, .create, .{});
            return;
        },
    }
    const ast = read.sourceAST();
    var requests: [preview.max_requests]preview.Request = undefined;
    requests[0] = .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(ast.tables.states[ast.metadata.initial_state].key.id) } } } };
    for (inv.preview_requests[0..inv.preview_request_count], 0..) |request, index| {
        requests[index + 1] = .{ .frame = request.frame, .request = .{ .request_id = index + 2, .payload = switch (request.kind) {
            .state => blk: {
                const state = ast.lookup(.states, request.state) orelse {
                    result.exit_code = 2;
                    result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = request.argument_index + 2 });
                    return;
                };
                break :blk .{ .set_state = .{ .state = @enumFromInt(ast.tables.states[state].key.id) } };
            },
            .parameter => blk: {
                const parameter = ast.lookup(.parameters, request.parameter) orelse {
                    result.exit_code = 2;
                    result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = request.argument_index + 2 });
                    return;
                };
                break :blk .{ .set_parameter = .{ .parameter = @enumFromInt(ast.tables.parameters[parameter].key.id), .value = request.value } };
            },
            .context => blk: {
                const context = ast.lookup(.contexts, request.context) orelse {
                    result.exit_code = 2;
                    result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = request.argument_index + 2 });
                    return;
                };
                const declaration = ast.tables.contexts[context];
                const value = parseContextValue(declaration.kind, request.context_value) orelse {
                    result.exit_code = 2;
                    result.primary = diagnostics.usage(.{ .reason = .invalid_value, .argument_index = request.argument_index + 3 });
                    return;
                };
                break :blk .{ .set_context = .{ .key = @enumFromInt(declaration.key.id), .value = value } };
            },
            .pause => .pause,
            .@"resume" => .@"resume",
            .stop => .{ .stop = .emergency_ramp },
        } } };
    }
    var bindings: [arguments.max_preview_layer_gain_bindings]preview_v1.music.MusicLayerGainBindingV1 = undefined;
    for (inv.preview_layer_gain_bindings[0..inv.preview_layer_gain_binding_count], 0..) |binding, index| {
        const layer = ast.lookup(.layers, binding.layer) orelse {
            result.exit_code = 2;
            result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = binding.argument_index + 1 });
            return;
        };
        const parameter = ast.lookup(.parameters, binding.parameter) orelse {
            result.exit_code = 2;
            result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = binding.argument_index + 2 });
            return;
        };
        bindings[index] = .{
            .layer = @enumFromInt(ast.tables.layers[layer].key.id),
            .parameter = @enumFromInt(ast.tables.parameters[parameter].key.id),
            .ramps = .{ .attack = .{ .frames = binding.attack_frames }, .release = .{ .frames = binding.release_frames } },
        };
    }
    const CrossfadeBinding = std.meta.Child(@FieldType(@FieldType(preview_v1.music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
    var crossfade_bindings: [arguments.max_preview_crossfade_bindings]CrossfadeBinding = undefined;
    for (inv.preview_crossfade_bindings[0..inv.preview_crossfade_binding_count], 0..) |binding, index| {
        const transition = ast.lookup(.transitions, binding.transition) orelse {
            result.exit_code = 2;
            result.primary = diagnostics.usage(.{ .reason = .invalid_id, .argument_index = binding.argument_index + 1 });
            return;
        };
        crossfade_bindings[index] = .{ .transition_id = ast.tables.transitions[transition].key.id, .curve = binding.curve };
    }
    // This stack view is call-bounded. preview_v1 synchronously creates its
    // independent owned backing before Session/Capture can retain any slice.
    const runtime_config: ?preview_v1.music.MusicRuntimeConfigV1 = if (inv.preview_layer_gain_binding_count == 0 and inv.preview_crossfade_binding_count == 0) null else .{
        .context = 1,
        .seed = 1,
        .kind = .offline,
        .control_driver = .integrated,
        .quantum_frames = preview_v1.quantum_frames,
        .streaming_reservation = if (inv.preview_crossfade_binding_count == 0) .initial_bank_only else .release_profile,
        .crossfade = .{ .bindings = crossfade_bindings[0..inv.preview_crossfade_binding_count] },
        .layer_gain = .{ .bindings = bindings[0..inv.preview_layer_gain_binding_count], .parameter_sampling = switch (inv.preview_parameter_sampling) {
            .accepted_only => .accepted_only,
            .observed_control_v1 => .observed_control_v1,
        } },
    };
    var resolver: pipeline.media.DirectoryResolver = .{ .io = io, .dir = input };
    var failure: pipeline.Failure = .{};
    var built = pipeline.build(allocator, read, resolver.resolver(), .{}, &failure) catch |err| {
        capturePipeline(result, err, failure);
        return;
    };
    defer built.deinit();
    if (inv.preview_runtime == .v1) {
        executePreviewV1(allocator, io, parent.dir, leaf, &built, inv, requests[0 .. inv.preview_request_count + 1], runtime_config, result, stdout, options);
        return;
    }
    var rendered = preview.render(allocator, built.bytes.?, .{ .frame_count = inv.preview_frames.? }, requests[0 .. inv.preview_request_count + 1], &result.preview_failure) catch |err| {
        capturePreview(result, err);
        return;
    };
    defer rendered.deinit();
    result.preview_failure.stage = .package;
    var bundle = preview_bundle.prepare(allocator, &built, &rendered) catch |err| {
        capturePreview(result, err);
        return;
    };
    defer bundle.deinit();
    // These writes precede publication; stdout never claims a directory commit.
    if (options.human_output_failure) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    }
    stdout.writeAll(bundle.manifest) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    };
    stdout.flush() catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    };
    bundle.publish(io, parent.dir, leaf, options.preview_fault, &result.preview_publication) catch |err| {
        result.exit_code = 4;
        result.primary = previewOutputFailureFor(inv, err, .publish, result.preview_publication);
        return;
    };
    result.outputs[0] = .{ .kind = .preview_bundle, .hash = std.fmt.bytesToHex(bundle.manifest_sha256, .lower) };
    result.output_count = 1;
    result.primary = diagnostics.previewSuccess(result.preview_publication);
}

fn capturePreviewV1(result: *diagnostics.Result, err: anyerror) void {
    result.primary = diagnostics.previewV1Failure(err, result.preview_v1_failure);
    const failure = result.preview_v1_failure;
    result.exit_code = if (diagnostics.isUnsafeFrameRequestRejection(err, failure) or std.mem.startsWith(u8, result.primary.?.code, "internal.") or err == error.DrainPending or failure.retained_session != null or failure.load_failure == .out_of_memory or failure.load_failure == .resource_limit) 6 else if (err == error.UnsupportedCapability or err == error.UnsupportedOperation or failure.load_failure == .unsupported_capability or failure.rejected_reason == .unsupported_capability) 5 else 3;
}
fn executePreviewV1(allocator: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, leaf: []const u8, built: *const pipeline.Product, inv: arguments.Invocation, compatibility_requests: []const preview.Request, runtime_config: ?preview_v1.music.MusicRuntimeConfigV1, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var requests: [preview_v1.max_requests]preview_v1.Request = undefined;
    for (compatibility_requests, requests[0..compatibility_requests.len]) |input, *request| request.* = .{ .frame = input.frame, .request = input.request };
    var rendered = preview_v1.render(allocator, built.bytes.?, .{ .frame_count = inv.preview_frames.?, .runtime_config = runtime_config }, requests[0..compatibility_requests.len], &result.preview_v1_failure) catch |err| {
        capturePreviewV1(result, err);
        return;
    };
    defer rendered.deinit();
    result.preview_v1_failure.stage = .package;
    var bundle = preview_v1_bundle.prepare(allocator, built, &rendered) catch |err| {
        result.preview_v1_failure.first_error = err;
        capturePreviewV1(result, err);
        return;
    };
    defer bundle.deinit();
    if (options.human_output_failure) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    }
    stdout.writeAll(bundle.manifest) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    };
    stdout.flush() catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return;
    };
    bundle.publish(io, parent, leaf, options.preview_fault, &result.preview_publication) catch |err| {
        result.exit_code = 4;
        result.primary = diagnostics.previewV1OutputFailure(err, .publish, result.preview_publication);
        return;
    };
    result.outputs[0] = .{ .kind = .preview_bundle, .hash = std.fmt.bytesToHex(bundle.manifest_sha256, .lower) };
    result.output_count = 1;
    result.primary = diagnostics.previewV1Success(result.preview_publication);
}

fn previewOutputFailureFor(inv: arguments.Invocation, err: anyerror, operation: diagnostics.Operation, status: preview_bundle.publication.PublicationStatus) diagnostics.Diagnostic {
    return if (inv.preview_runtime == .v1) diagnostics.previewV1OutputFailure(err, operation, status) else diagnostics.previewOutputFailure(err, operation, status);
}

fn sceneError(result: *diagnostics.Result, err: anyerror, failure: scene_bundle.Failure, status: scene_bundle.publication.PublicationStatus) void {
    if (failure.stage == .compile) {
        capturePipeline(result, err, failure.compiler);
        return;
    }
    result.exit_code = if (err == error.OutOfMemory) 6 else if (failure.stage == .publish or err == error.SourceReadFailed or diagnostics.isIoError(err)) 4 else 3;
    result.primary = diagnostics.sceneFailure(err, failure, status);
}
fn writeSceneSummary(allocator: std.mem.Allocator, summary: scene_bundle.Summary, stdout: *std.Io.Writer, options: Options, result: *diagnostics.Result) bool {
    const bytes = std.json.Stringify.valueAlloc(allocator, summary, .{ .whitespace = .indent_2 }) catch |err| {
        result.exit_code = 6;
        result.primary = diagnostics.internal(err);
        return false;
    };
    defer allocator.free(bytes);
    if (options.human_output_failure) {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    }
    stdout.writeAll(bytes) catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    stdout.writeByte('\n') catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    stdout.flush() catch {
        result.exit_code = 4;
        result.primary = diagnostics.ioFailure(.output, .write, .human_output);
        return false;
    };
    return true;
}
fn executeScene(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var failure: scene_bundle.Failure = .{};
    var status: scene_bundle.publication.PublicationStatus = .{};
    var opened = output.openRoot(io, root, inv.operand) catch |err| {
        sceneError(result, err, failure, status);
        return;
    };
    defer opened.deinit(io);
    if (inv.command == .@"inspect-scene") {
        const summary = scene_bundle.inspect(allocator, io, opened.dir, &failure) catch |err| {
            sceneError(result, err, failure, status);
            return;
        };
        if (!writeSceneSummary(allocator, summary, stdout, options, result)) return;
        result.primary = diagnostics.sceneSuccess(false, status);
        return;
    }
    const destination = inv.scene_output.?;
    if (protectedProjectPath(inv.operand, destination) or (inv.report != null and pathsOverlap(destination, inv.report.?))) {
        failure.stage = .publish;
        sceneError(result, error.InvalidCliPath, failure, status);
        return;
    }
    const slash = std.mem.lastIndexOfScalar(u8, destination, '/');
    const leaf = if (slash) |i| destination[i + 1 ..] else destination;
    var parent = output.openRoot(io, root, if (slash) |i| destination[0..i] else ".") catch |err| {
        failure.stage = .publish;
        sceneError(result, err, failure, status);
        return;
    };
    defer parent.deinit(io);
    if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
        failure.stage = .publish;
        sceneError(result, error.PathAlreadyExists, failure, status);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            failure.stage = .publish;
            sceneError(result, err, failure, status);
            return;
        },
    }
    var context: project.ProjectDiagnostic = .{};
    var input = project.readDiagnosed(allocator, io, opened.dir, &context) catch |err| {
        capture(result, err, context, false);
        return;
    };
    defer input.deinit();
    result.project_hash = diagnostics.hash(input.canonicalSource());
    var bundle = scene_bundle.prepare(allocator, io, opened.dir, &input, inv.scene_spec.?, &failure) catch |err| {
        sceneError(result, err, failure, status);
        return;
    };
    defer bundle.deinit();
    // Human details are emitted before publication, so known output failure
    // cannot leave a successful bundle while reporting no committed outputs.
    if (!writeSceneSummary(allocator, bundle.summary(), stdout, options, result)) return;
    failure.stage = .publish;
    bundle.publish(io, parent.dir, leaf, options.scene_fault, &status) catch |err| {
        sceneError(result, err, failure, status);
        return;
    };
    result.outputs[0] = .{ .kind = .scene_bundle, .hash = bundle.summary().manifest_sha256 };
    result.output_count = 1;
    result.primary = diagnostics.sceneSuccess(true, status);
}

fn recipeParent(inv: arguments.Invocation) ![]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, inv.operand, '/') orelse return error.RecipeNeedsSeparateInputDirectory;
    return inv.operand[0..slash];
}
/// Uses acquired directory handles, not a mutable caller-supplied path as an
/// ownership token. Same conservative alias guard as the bounded scene consumer.
fn requireOutsideInput(io: std.Io, source: std.Io.Dir, parent: std.Io.Dir) !void {
    var source_buffer: [4096]u8 = undefined;
    var parent_buffer: [4096]u8 = undefined;
    const source_path = source_buffer[0..try source.realPath(io, &source_buffer)];
    const parent_path = parent_buffer[0..try parent.realPath(io, &parent_buffer)];
    if (std.mem.eql(u8, source_path, parent_path) or (parent_path.len > source_path.len and std.mem.startsWith(u8, parent_path, source_path) and parent_path[source_path.len] == '/')) return error.OutputInsideRecipeDirectory;
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    const input_stat = try source.stat(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == input_stat.inode) return error.OutputInsideRecipeDirectory;
        var buffer: [4096]u8 = undefined;
        const path = buffer[0..try current.realPath(io, &buffer)];
        if (std.mem.eql(u8, path, "/")) return;
        const next = try current.openDir(io, "..", .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return error.OutputParentDepthExceeded;
}
/// create-scene needs real held handles for realPath/stat alias checks. The
/// shared openRoot may borrow cwd's sentinel for "."; acquire that directory
/// here without changing the ownership contract of any existing CLI route.
fn openCreateOwnedRoot(io: std.Io, root: std.Io.Dir, path: []const u8) !output.Opened {
    var opened = try output.openRoot(io, root, path);
    errdefer opened.deinit(io);
    if (!opened.owned) {
        const held = try opened.dir.openDir(io, ".", .{ .follow_symlinks = false });
        opened = .{ .dir = held, .owned = true };
    }
    return opened;
}
fn checkCreateReportRoot(io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, report: []const u8) !void {
    if (!arguments.safePath(inv.operand, false)) return error.InvalidCliPath;
    var input = try openCreateOwnedRoot(io, root, try recipeParent(inv));
    defer input.deinit(io);
    const slash = std.mem.lastIndexOfScalar(u8, report, '/');
    var parent = try openCreateOwnedRoot(io, root, if (slash) |i| report[0..i] else ".");
    defer parent.deinit(io);
    try requireOutsideInput(io, input.dir, parent.dir);
}
fn createField(failure: *create_scene.Failure, field: []const u8, code: []const u8) void {
    failure.detail = .{};
    failure.detail.len = @min(field.len, failure.detail.field.len);
    @memcpy(failure.detail.field[0..failure.detail.len], field[0..failure.detail.len]);
    failure.detail.code = code;
}
fn createSceneError(result: *diagnostics.Result, err: anyerror, failure: create_scene.Failure, operation: diagnostics.Operation, status: create_scene.PublicationStatus) void {
    result.exit_code = if (err == error.RecipeNeedsSeparateInputDirectory) 2 else if (err == error.OutOfMemory) 6 else if (operation == .publish or operation == .create or operation == .write or err == error.SourceReadFailed or diagnostics.isIoError(err)) 4 else 3;
    result.primary = if (result.command == .@"check-scene") diagnostics.checkSceneFailure(err, failure, operation) else diagnostics.createSceneFailure(err, failure, operation, status);
}
/// Read-only preparation: no destination is accepted, no publisher is acquired,
/// and no bank or runtime path is entered. Only an explicitly requested, guarded
/// diagnostic file may be written by run().
fn executeCheckScene(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var failure: create_scene.Failure = .{};
    createField(&failure, "recipe", "separate_input_directory_required");
    const input_path = recipeParent(inv) catch |err| {
        createSceneError(result, err, failure, .open, .{});
        return;
    };
    createField(&failure, "recipe", "recipe_parent_open");
    var input = openCreateOwnedRoot(io, root, input_path) catch |err| {
        createSceneError(result, err, failure, .open, .{});
        return;
    };
    defer input.deinit(io);
    createField(&failure, "recipe", "recipe_read");
    const recipe = scene_bundle.readFile(allocator, io, input.dir, inv.operand[input_path.len + 1 ..], create_scene.max_recipe_bytes) catch |err| {
        createSceneError(result, err, failure, .open, .{});
        return;
    };
    defer allocator.free(recipe);
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = input.dir };
    var prepared = create_scene.prepare(allocator, recipe, directory.resolver(), &failure) catch |err| {
        createSceneError(result, err, failure, .open, .{});
        return;
    };
    defer prepared.deinit();
    result.project_hash = prepared.summary.project_sha256;
    const text = std.json.Stringify.valueAlloc(allocator, prepared.preflight(), .{ .whitespace = .indent_2, .emit_null_optional_fields = false }) catch |err| {
        createSceneError(result, err, failure, .write, .{});
        return;
    };
    defer allocator.free(text);
    if (options.human_output_failure) {
        createSceneError(result, error.InjectedOutputFailure, failure, .write, .{});
        return;
    }
    stdout.writeAll(text) catch |err| {
        createSceneError(result, err, failure, .write, .{});
        return;
    };
    stdout.writeByte('\n') catch |err| {
        createSceneError(result, err, failure, .write, .{});
        return;
    };
    stdout.flush() catch |err| {
        createSceneError(result, err, failure, .write, .{});
        return;
    };
    result.primary = diagnostics.checkSceneSuccess();
}
fn executeCreateScene(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var failure: create_scene.Failure = .{};
    var status: create_scene.PublicationStatus = .{};
    createField(&failure, "recipe", "separate_input_directory_required");
    const input_path = recipeParent(inv) catch |err| {
        createSceneError(result, err, failure, .open, status);
        return;
    };
    const destination = inv.create_scene_output.?;
    createField(&failure, "--into", "output_must_be_outside_inputs_and_reports");
    if (pathsOverlap(destination, input_path) or (inv.report != null and pathsOverlap(destination, inv.report.?))) {
        createSceneError(result, error.OutputInsideRecipeDirectory, failure, .create, status);
        return;
    }
    createField(&failure, "recipe", "recipe_parent_open");
    var input = openCreateOwnedRoot(io, root, input_path) catch |err| {
        createSceneError(result, err, failure, .open, status);
        return;
    };
    defer input.deinit(io);
    const slash = std.mem.lastIndexOfScalar(u8, destination, '/');
    const leaf = if (slash) |i| destination[i + 1 ..] else destination;
    createField(&failure, "--into", "fresh_project_parent");
    var parent = openCreateOwnedRoot(io, root, if (slash) |i| destination[0..i] else ".") catch |err| {
        createSceneError(result, err, failure, .create, status);
        return;
    };
    defer parent.deinit(io);
    requireOutsideInput(io, input.dir, parent.dir) catch |err| {
        createSceneError(result, err, failure, .create, status);
        return;
    };
    if (inv.report) |report| {
        const rs = std.mem.lastIndexOfScalar(u8, report, '/');
        const report_leaf = if (rs) |i| report[i + 1 ..] else report;
        var report_parent = openCreateOwnedRoot(io, root, if (rs) |i| report[0..i] else ".") catch |err| {
            createSceneError(result, err, failure, .create, status);
            return;
        };
        defer report_parent.deinit(io);
        const report_stat = report_parent.dir.stat(io) catch |err| {
            createSceneError(result, err, failure, .create, status);
            return;
        };
        const output_stat = parent.dir.stat(io) catch |err| {
            createSceneError(result, err, failure, .create, status);
            return;
        };
        if (report_stat.inode == output_stat.inode and std.ascii.eqlIgnoreCase(report_leaf, leaf)) {
            createSceneError(result, error.OutputReportAlias, failure, .create, status);
            return;
        }
    }
    if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
        createSceneError(result, error.PathAlreadyExists, failure, .create, status);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            createSceneError(result, err, failure, .create, status);
            return;
        },
    }
    createField(&failure, "recipe", "recipe_read");
    const recipe = scene_bundle.readFile(allocator, io, input.dir, inv.operand[input_path.len + 1 ..], create_scene.max_recipe_bytes) catch |err| {
        createSceneError(result, err, failure, .open, status);
        return;
    };
    defer allocator.free(recipe);
    var directory: pipeline.media.DirectoryResolver = .{ .io = io, .dir = input.dir };
    var prepared = create_scene.prepare(allocator, recipe, directory.resolver(), &failure) catch |err| {
        createSceneError(result, err, failure, .open, status);
        return;
    };
    defer prepared.deinit();
    const view = prepared.summary;
    result.project_hash = view.project_sha256;
    const text = std.json.Stringify.valueAlloc(allocator, .{
        .schema = view.schema,
        .constant_tempo = view.constant_tempo, .fixed_meter = view.fixed_meter,
        .scope = view.scope,
        .source_count = view.source_count,
        .source_bytes = view.source_bytes,
        .recipe_sha256 = @as([]const u8, &view.recipe_sha256),
        .project_sha256 = @as([]const u8, &view.project_sha256),
        .spec_sha256 = @as([]const u8, &view.spec_sha256),
        .script_sha256 = @as([]const u8, &view.script_sha256),
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }) catch |err| {
        createSceneError(result, err, failure, .write, status);
        return;
    };
    defer allocator.free(text);
    if (options.human_output_failure) {
        createSceneError(result, error.InjectedOutputFailure, failure, .write, status);
        return;
    }
    stdout.writeAll(text) catch |err| {
        createSceneError(result, err, failure, .write, status);
        return;
    };
    stdout.writeByte('\n') catch |err| {
        createSceneError(result, err, failure, .write, status);
        return;
    };
    stdout.flush() catch |err| {
        createSceneError(result, err, failure, .write, status);
        return;
    };
    createField(&failure, "--into", "project_publication");
    prepared.publish(io, parent.dir, leaf, options.create_scene_fault, &status) catch |err| {
        createSceneError(result, err, failure, .publish, status);
        return;
    };
    result.outputs[0] = .{ .kind = .scene_project, .hash = view.project_sha256 };
    result.output_count = 1;
    result.primary = diagnostics.createSceneSuccess(status);
}

// edit-project is a new non-destructive consumer. These guards do not change
// the path/ownership contract of existing commands or the shared openRoot.
fn editField(failure: *edit_scene.Failure, field: []const u8, code: []const u8) void {
    failure.detail = .{};
    failure.detail.len = @min(field.len, failure.detail.field.len);
    @memcpy(failure.detail.field[0..failure.detail.len], field[0..failure.detail.len]);
    failure.detail.code = code;
}
fn editProjectError(result: *diagnostics.Result, err: anyerror, failure: edit_scene.Failure, operation: diagnostics.Operation, status: edit_scene.PublicationStatus) void {
    const cause = if (failure.document) |document| document.cause else err;
    // publish executes the private Workspace too: a domain validation failure
    // is not automatically an output IO error just because it happened there.
    result.exit_code = if (err == error.OutOfMemory or cause == error.OutOfMemory) 6 else if (operation == .create or operation == .write or failure.stage == .write or failure.stage == .publish or err == error.SourceReadFailed or diagnostics.isIoError(err) or diagnostics.isIoError(cause)) 4 else 3;
    result.primary = diagnostics.editProjectFailure(err, failure, operation, status);
}
fn editParent(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else ".";
}
fn editLeaf(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
}
fn editOutsideSource(io: std.Io, source: std.Io.Dir, parent: std.Io.Dir) !void {
    requireOutsideInput(io, source, parent) catch |err| {
        if (err == error.OutputInsideRecipeDirectory) return error.EditPathInsideSourceProject;
        return err;
    };
}
fn checkEditReportRoot(io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, report: []const u8) !void {
    // Malformed operands must not acquire a report sink by guessing an input root.
    if (!arguments.safePath(inv.operand, true) or !arguments.safePath(report, false)) return error.InvalidArguments;
    const commands = inv.edit_commands orelse return error.InvalidArguments;
    if (!arguments.safePath(commands, false) or pathsOverlap(report, commands)) return error.EditReportInputConflict;
    var source = try openCreateOwnedRoot(io, root, inv.operand);
    defer source.deinit(io);
    var plans = try openCreateOwnedRoot(io, root, editParent(commands));
    defer plans.deinit(io);
    try editOutsideSource(io, source.dir, plans.dir);
    var reports = try openCreateOwnedRoot(io, root, editParent(report));
    defer reports.deinit(io);
    try editOutsideSource(io, source.dir, reports.dir);
    const plan_parent_stat = try plans.dir.stat(io);
    const report_parent_stat = try reports.dir.stat(io);
    if (plan_parent_stat.inode == report_parent_stat.inode and std.ascii.eqlIgnoreCase(editLeaf(commands), editLeaf(report))) return error.EditReportInputConflict;
    // Existing report paths are never overwritten; additionally identify a hard
    // alias of the command file before reserving any report output.
    const plan_stat = try plans.dir.statFile(io, editLeaf(commands), .{ .follow_symlinks = false });
    if (plan_stat.kind != .file) return error.UnsafeEditPlan;
    if (reports.dir.statFile(io, editLeaf(report), .{ .follow_symlinks = false })) |report_stat| {
        if (plan_stat.inode == report_stat.inode) return error.EditReportInputConflict;
    } else |err| if (err != error.FileNotFound) return err;
    if (inv.edit_project_output) |destination| {
        if (!arguments.safePath(destination, false) or pathsOverlap(destination, report) or pathsOverlap(destination, commands)) return error.EditOutputInputConflict;
        var outputs = try openCreateOwnedRoot(io, root, editParent(destination));
        defer outputs.deinit(io);
        try editOutsideSource(io, source.dir, outputs.dir);
        if ((try outputs.dir.stat(io)).inode == report_parent_stat.inode and std.ascii.eqlIgnoreCase(editLeaf(destination), editLeaf(report))) return error.EditOutputReportAlias;
    }
}
fn executeEditProject(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, inv: arguments.Invocation, result: *diagnostics.Result, stdout: *std.Io.Writer, options: Options) void {
    var failure: edit_scene.Failure = .{};
    var status: edit_scene.PublicationStatus = .{};
    const commands = inv.edit_commands.?;
    const destination = inv.edit_project_output.?;
    editField(&failure, "--into", "fresh_project_must_not_overlap_inputs");
    if (pathsOverlap(destination, inv.operand) or pathsOverlap(destination, commands) or (inv.report != null and pathsOverlap(destination, inv.report.?))) {
        editProjectError(result, error.EditOutputInputConflict, failure, .create, status);
        return;
    }
    editField(&failure, "project", "source_project_open");
    var source = openCreateOwnedRoot(io, root, inv.operand) catch |err| {
        editProjectError(result, err, failure, .open, status);
        return;
    };
    defer source.deinit(io);
    editField(&failure, "--commands", "commands_outside_source_project_required");
    var plans = openCreateOwnedRoot(io, root, editParent(commands)) catch |err| {
        editProjectError(result, err, failure, .open, status);
        return;
    };
    defer plans.deinit(io);
    editOutsideSource(io, source.dir, plans.dir) catch |err| {
        editProjectError(result, err, failure, .open, status);
        return;
    };
    editField(&failure, "--into", "fresh_project_parent_open");
    var parent = openCreateOwnedRoot(io, root, editParent(destination)) catch |err| {
        editProjectError(result, err, failure, .create, status);
        return;
    };
    defer parent.deinit(io);
    editOutsideSource(io, source.dir, parent.dir) catch |err| {
        editProjectError(result, err, failure, .create, status);
        return;
    };
    const leaf = editLeaf(destination);
    const output_stat = parent.dir.stat(io) catch |err| {
        editProjectError(result, err, failure, .create, status);
        return;
    };
    const plan_parent_stat = plans.dir.stat(io) catch |err| {
        editProjectError(result, err, failure, .create, status);
        return;
    };
    if (output_stat.inode == plan_parent_stat.inode and std.ascii.eqlIgnoreCase(leaf, editLeaf(commands))) {
        editProjectError(result, error.EditOutputInputConflict, failure, .create, status);
        return;
    }
    if (inv.report) |report| {
        var reports = openCreateOwnedRoot(io, root, editParent(report)) catch |err| {
            editProjectError(result, err, failure, .create, status);
            return;
        };
        defer reports.deinit(io);
        editOutsideSource(io, source.dir, reports.dir) catch |err| {
            editProjectError(result, err, failure, .create, status);
            return;
        };
        const report_stat = reports.dir.stat(io) catch |err| {
            editProjectError(result, err, failure, .create, status);
            return;
        };
        if (report_stat.inode == output_stat.inode and std.ascii.eqlIgnoreCase(editLeaf(report), leaf)) {
            editProjectError(result, error.EditOutputReportAlias, failure, .create, status);
            return;
        }
    }
    if (parent.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |_| {
        editProjectError(result, error.PathAlreadyExists, failure, .create, status);
        return;
    } else |err| if (err != error.FileNotFound) {
        editProjectError(result, err, failure, .create, status);
        return;
    }
    editField(&failure, "--commands", "bounded_plan_read");
    const plan = scene_bundle.readFile(allocator, io, plans.dir, editLeaf(commands), edit_scene.max_plan_bytes) catch |err| {
        editProjectError(result, err, failure, .open, status);
        return;
    };
    defer allocator.free(plan);
    var prepared = edit_scene.prepare(allocator, io, source.dir, plan, &failure) catch |err| {
        editProjectError(result, err, failure, .open, status);
        return;
    };
    defer prepared.deinit();
    // The original is read-only. Real edit/validate/save occurs only in the
    // publisher's private draft; failures retain draft_saved separately.
    prepared.publish(io, parent.dir, leaf, options.edit_scene_fault, &status, &failure) catch |err| {
        editProjectError(result, err, failure, .publish, status);
        return;
    };
    result.project_hash = prepared.summary.after_project_sha256;
    result.outputs[0] = .{ .kind = .scene_project, .hash = prepared.summary.after_project_sha256 };
    result.output_count = 1;
    result.primary = diagnostics.editProjectSuccess(failure, status);
    // Publication has already happened. Human/report output errors must report
    // project_published=true, never claim rollback or clear the output identity.
    const text = std.json.Stringify.valueAlloc(allocator, prepared.summary, .{ .whitespace = .indent_2 }) catch |err| {
        editProjectError(result, err, failure, .write, status);
        return;
    };
    defer allocator.free(text);
    if (options.human_output_failure) {
        editProjectError(result, error.InjectedOutputFailure, failure, .write, status);
        return;
    }
    stdout.writeAll(text) catch |err| {
        editProjectError(result, err, failure, .write, status);
        return;
    };
    stdout.writeByte('\n') catch |err| {
        editProjectError(result, err, failure, .write, status);
        return;
    };
    stdout.flush() catch |err| {
        editProjectError(result, err, failure, .write, status);
        return;
    };
}
