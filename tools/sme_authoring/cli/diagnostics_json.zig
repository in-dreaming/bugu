//! Bounded, owned results shared by the human and deterministic JSON renderers.
const std = @import("std");
const project = @import("sme-author-project");
const pipeline = @import("sme-author-pipeline");
const ingestion = @import("sme-author-import");
const arguments = @import("arguments.zig");
const preview = @import("sme-author-preview");
const preview_v1 = @import("sme-author-preview-v1");
const create_scene = @import("sme-author-create-scene");
const edit_scene = @import("sme-author-edit-scene");
const scene_bundle = @import("sme-author-scene-bundle");
const directory_publication = @import("sme-author-publication");
pub const PreviewStatus = struct { stage: ?preview.Stage = null, cleanup_pending: bool = false, rejected_request_id: ?u64 = null, rejected_reason: ?preview.music.MusicError = null, publication: directory_publication.PublicationStatus = .{}, operation: ?Operation = null };
pub const PreviewV1Status = struct {
    stage: ?preview_v1.Stage = null,
    cleanup_phase: ?preview_v1.ClosePhase = null,
    cleanup_pending: bool = false,
    first_error: ?anyerror = null,
    first_provider_error: ?preview_v1.source.ProviderError = null,
    cleanup_error: ?anyerror = null,
    load_failure: ?preview_v1.music.MusicRuntimeFailureV1 = null,
    rejected_request_id: ?u64 = null,
    rejected_ticket_id: ?u64 = null,
    rejected_reason: ?preview_v1.music.MusicRuntimeFailureV1 = null,
    publication: directory_publication.PublicationStatus = .{},
    operation: ?Operation = null,
};
pub const Capability = enum { shared_media_build, shared_media_import, compiled_bank_inspect, headless_runtime_preview };
pub const Severity = enum { info, warning, @"error" };
pub const Operation = enum { open, create, write, publish };
pub const Role = enum { input, project, diagnostics, human_output, compiled_bank, preview_bundle };
pub const SceneStatus = struct { failure: scene_bundle.Failure = .{}, publication: directory_publication.PublicationStatus = .{} };
pub const CreateSceneStatus = struct { failure: create_scene.Failure = .{}, operation: Operation = .open, publication: directory_publication.PublicationStatus = .{}, include_preflight_details: bool = false };
pub const EditProjectStatus = struct { failure: edit_scene.Failure = .{}, operation: Operation = .open, publication: directory_publication.PublicationStatus = .{} };
pub const Args = union(enum) {
    edit_project_status: EditProjectStatus,
    create_scene_status: CreateSceneStatus,
    scene_status: SceneStatus,
    none,
    usage: arguments.Failure,
    capability: Capability,
    source_scope,
    pipeline_scope: pipeline.reports.Scope,
    import_summary: struct { selected_assets: usize, published_assets: usize, publication: ingestion.PublicationStatus },
    prearrangement_summary: struct { selected_assets: usize, published_assets: usize, publication: ingestion.PublicationStatus },
    import_publication: ingestion.PublicationStatus,
    pipeline_failure: pipeline.Failure,
    preview_status: PreviewStatus,
    preview_v1_status: PreviewV1Status,
    unsupported_schema,
    migration,
    io: struct { operation: Operation, role: Role },
    pub fn jsonStringify(self: Args, j: anytype) !void {
        try j.beginObject();
        switch (self) {
            .none => {},
            .edit_project_status => |status| {
                try j.objectField("field");
                try j.write(status.failure.detail.path());
                try j.objectField("reason");
                try j.write(status.failure.detail.code);
                try j.objectField("operation");
                try j.write(@tagName(status.operation));
                try j.objectField("stage");
                try j.write(@tagName(status.failure.stage));
                try j.objectField("last_revision");
                try j.write(status.failure.last_revision);
                try j.objectField("before_project_sha256");
                if (status.failure.before_project_sha256) |*value| try j.write(@as([]const u8, value)) else try j.write(null);
                try j.objectField("after_project_sha256");
                if (status.failure.after_project_sha256) |*value| try j.write(@as([]const u8, value)) else try j.write(null);
                try j.objectField("document");
                if (status.failure.document) |document| {
                    try j.write(.{ .document_id = document.document_id, .revision = document.revision, .operation = @tagName(document.operation), .cause = @errorName(document.cause) });
                } else try j.write(null);
                try j.objectField("original_modified");
                try j.write(status.failure.original_modified);
                try j.objectField("draft_saved");
                try j.write(status.failure.draft_saved);
                try j.objectField("project_published");
                try j.write(status.failure.project_published);
                try j.objectField("publication");
                try j.write(status.publication);
            },
            .create_scene_status => |status| {
                try j.objectField("field");
                try j.write(status.failure.detail.path());
                try j.objectField("reason");
                try j.write(status.failure.detail.code);
                try j.objectField("operation");
                try j.write(@tagName(status.operation));
                try j.objectField("publication");
                try j.write(status.publication);
                if (status.include_preflight_details) {
                    if (status.failure.media) |media| {
                        try j.objectField("media");
                        try j.write(media);
                    }
                }
                const compiler_failure = status.failure.compiler;
                if (status.include_preflight_details and (compiler_failure.stage != .registry or compiler_failure.sound_id != null or compiler_failure.quality_report != null or compiler_failure.storage_conflict != null or compiler_failure.source_expectation != null)) {
                    try j.objectField("compiler");
                    try j.beginObject();
                    try j.objectField("stage");
                    try j.write(@tagName(compiler_failure.stage));
                    try j.objectField("sound_id");
                    if (compiler_failure.sound_id) |id| {
                        var buffer: [20]u8 = undefined;
                        try j.write(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
                    } else try j.write(null);
                    try j.objectField("failed_quality_report");
                    try j.write(compiler_failure.quality_report);
                    try j.objectField("storage_conflict");
                    try j.write(compiler_failure.storage_conflict);
                    try j.objectField("source_expectation");
                    try j.write(compiler_failure.source_expectation);
                    try j.endObject();
                }
            },
            .scene_status => |status| {
                try j.objectField("stage");
                try j.write(@tagName(status.failure.stage));
                try j.objectField("field");
                try j.write(status.failure.detail.path());
                try j.objectField("reason");
                try j.write(status.failure.detail.code);
                try j.objectField("publication");
                try j.write(status.publication);
            },
            .usage => |details| {
                try j.objectField("reason");
                try j.write(@tagName(details.reason));
                if (details.argument_index) |index| {
                    try j.objectField("argument_index");
                    try j.write(index);
                }
            },
            .capability => |capability| {
                try j.objectField("capability");
                try j.write(@tagName(capability));
            },
            .source_scope => {
                try j.objectField("scope");
                try j.write("source");
                try j.objectField("media_validated");
                try j.write(false);
                try j.objectField("bank_validated");
                try j.write(false);
                try j.objectField("runtime_previewed");
                try j.write(false);
            },
            .pipeline_scope => |scope| {
                try j.objectField("scope");
                try j.write(@tagName(scope));
                try j.objectField("media_validated");
                try j.write(scope != .inspected);
                try j.objectField("bank_validated");
                try j.write(scope != .media);
                try j.objectField("runtime_previewed");
                try j.write(false);
            },
            .import_summary => |summary| {
                try j.objectField("publication");
                try j.write(summary.publication);
                try j.objectField("selected_assets");
                try j.write(summary.selected_assets);
                try j.objectField("published_assets");
                try j.write(summary.published_assets);
                try j.objectField("media_validated");
                try j.write(true);
                try j.objectField("bank_validated");
                try j.write(false);
            },
            .prearrangement_summary => |summary| {
                try j.objectField("scope");
                try j.write("pre_arrangement");
                try j.objectField("selected_assets");
                try j.write(summary.selected_assets);
                try j.objectField("published_assets");
                try j.write(summary.published_assets);
                try j.objectField("publication");
                try j.write(summary.publication);
                try j.objectField("normalized_source_quality_checked");
                try j.write(true);
                inline for (.{ "segment_alignment_checked", "segment_loop_quality_checked", "storage_decided", "encoded_media_checked", "domain_validated", "bank_validated", "runtime_previewed" }) |field| {
                    try j.objectField(field);
                    try j.write(false);
                }
            },
            .import_publication => |publication| {
                try j.objectField("stage");
                try j.write("publish");
                try j.objectField("operation");
                try j.write("publish");
                try j.objectField("role");
                try j.write("project");
                try j.objectField("publication");
                try j.write(publication);
            },
            .pipeline_failure => |failure| {
                try j.objectField("stage");
                try j.write(@tagName(failure.stage));
                try j.objectField("failed_quality_report");
                try j.write(failure.quality_report);
                try j.objectField("storage_conflict");
                try j.write(failure.storage_conflict);
                try j.objectField("source_expectation");
                try j.write(failure.source_expectation);
            },
            .preview_status => |status| {
                try j.objectField("scope");
                try j.write("compatibility_resident_stereo");
                try j.objectField("stage");
                try j.write(if (status.stage) |stage| @as(?[]const u8, @tagName(stage)) else null);
                try j.objectField("cleanup_pending");
                try j.write(status.cleanup_pending);
                try j.objectField("rejected_request_id");
                try j.write(status.rejected_request_id);
                try j.objectField("rejected_reason");
                try j.write(if (status.rejected_reason) |reason| @as(?[]const u8, @errorName(reason)) else null);
                try j.objectField("publication");
                try j.write(status.publication);
                try j.objectField("operation");
                try j.write(if (status.operation) |operation| @as(?[]const u8, @tagName(operation)) else null);
                try j.objectField("role");
                try j.write("preview_bundle");
            },
            .preview_v1_status => |status| {
                try j.objectField("scope");
                try j.write("v1_integrated_stereo_render_only");
                try j.objectField("complete_recording");
                try j.write(false);
                try j.objectField("fresh_owner_replay_verified");
                try j.write(false);
                try j.objectField("stage");
                try j.write(if (status.stage) |stage| @as(?[]const u8, @tagName(stage)) else null);
                try j.objectField("cleanup_phase");
                try j.write(if (status.cleanup_phase) |phase| @as(?[]const u8, @tagName(phase)) else null);
                try j.objectField("cleanup_pending");
                try j.write(status.cleanup_pending);
                try j.objectField("rejected_ticket_id");
                try j.write(status.rejected_ticket_id);
                try j.objectField("first_provider_error");
                try j.write(if (status.first_provider_error) |err| @as(?[]const u8, @errorName(err)) else null);
                try j.objectField("first_error");
                try j.write(if (status.first_error) |err| @as(?[]const u8, @errorName(err)) else null);
                try j.objectField("cleanup_error");
                try j.write(if (status.cleanup_error) |err| @as(?[]const u8, @errorName(err)) else null);
                try j.objectField("load_failure");
                try j.write(status.load_failure);
                try j.objectField("rejected_request_id");
                try j.write(status.rejected_request_id);
                try j.objectField("rejected_reason");
                try j.write(status.rejected_reason);
                try j.objectField("publication");
                try j.write(status.publication);
                try j.objectField("operation");
                try j.write(if (status.operation) |operation| @as(?[]const u8, @tagName(operation)) else null);
                try j.objectField("role");
                try j.write("preview_bundle");
            },
            .unsupported_schema => {
                try j.objectField("supported_schema");
                try j.write(project.source_schema);
            },
            .migration => {
                try j.objectField("source_schema");
                try j.write(project.source_schema);
                try j.objectField("target_schema");
                try j.write(project.source_schema);
                try j.objectField("supported_paths");
                try j.write(@as(u8, 0));
            },
            .io => |value| {
                try j.objectField("operation");
                try j.write(@tagName(value.operation));
                try j.objectField("role");
                try j.write(@tagName(value.role));
            },
        }
        try j.endObject();
    }
};
pub const Diagnostic = struct {
    code: []const u8,
    severity: Severity = .@"error",
    file_manifest: bool = false,
    context: project.ProjectDiagnostic = .{},
    message_key: []const u8,
    args: Args = .none,
    // Static catalogue prose, never raw user/source/OS values.
    message: []const u8,
};
pub const Output = struct { kind: enum { project_source, project_ignore, compiled_bank, preview_bundle, scene_bundle, scene_project }, hash: [64]u8 };
pub const Result = struct {
    command: ?arguments.Command = null,
    exit_code: u8 = 0,
    project_hash: ?[64]u8 = null,
    primary: ?Diagnostic = null,
    secondary: ?Diagnostic = null,
    outputs: [2]Output = undefined,
    output_count: usize = 0,
    /// Not serialized. In-process callers own this handle on an exceptional
    /// drain failure, and must retain their allocator until retry succeeds.
    preview_failure: preview.Failure = .{},
    preview_v1_failure: preview_v1.Failure = .{},
    preview_publication: directory_publication.PublicationStatus = .{},
    pub fn retryPreviewV1Cleanup(self: *Result) !preview_v1.ShutdownReport {
        const report = try self.preview_v1_failure.retryCleanup();
        if (self.primary) |*diagnostic| switch (diagnostic.args) {
            .preview_v1_status => |*status| {
                status.cleanup_pending = false;
                status.cleanup_phase = null;
                status.cleanup_error = null;
            },
            else => {},
        };
        return report;
    }
    pub fn retryPreviewCleanup(self: *Result) !preview.ShutdownReport {
        const report = try self.preview_failure.retryCleanup();
        if (self.primary) |*diagnostic| switch (diagnostic.args) {
            .preview_status => |*status| status.cleanup_pending = false,
            else => {},
        };
        return report;
    }
};
pub fn hash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
pub fn usage(failure: arguments.Failure) Diagnostic {
    return .{
        .code = switch (failure.kind) {
            .invalid_arguments => "cli.InvalidArguments",
            .argument_limit => "cli.ArgumentLimit",
            .invalid_text => "cli.InvalidText",
        },
        .message_key = switch (failure.kind) {
            .invalid_arguments => "cli.invalid_arguments",
            .argument_limit => "cli.argument_limit",
            .invalid_text => "cli.invalid_text",
        },
        .args = .{ .usage = failure },
        .message = "Invalid command arguments; use --help for the supported grammar.",
    };
}
pub fn ioFailure(code: enum { input, output, exists, report }, operation: Operation, role: Role) Diagnostic {
    return .{
        .code = switch (code) {
            .input => "io.InputUnavailable",
            .output => "io.OutputUnavailable",
            .exists => "io.OutputExists",
            .report => "io.DiagnosticsOutputFailed",
        },
        .message_key = switch (code) {
            .input => "io.input_unavailable",
            .output => "io.output_unavailable",
            .exists => "io.output_exists",
            .report => "io.diagnostics_output_failed",
        },
        .message = switch (code) {
            .input => "The requested input could not be opened safely.",
            .output => "A required output could not be written.",
            .exists => "The output already exists; no existing entry was overwritten.",
            .report => "The requested diagnostics report could not be committed.",
        },
        .args = .{ .io = .{ .operation = operation, .role = role } },
    };
}
pub fn internal(err: anyerror) Diagnostic {
    return if (err == error.OutOfMemory) .{ .code = "internal.OutOfMemory", .message_key = "internal.out_of_memory", .message = "Insufficient memory to complete the operation." } else .{ .code = "internal.UnexpectedFailure", .message_key = "internal.unexpected_failure", .message = "An unexpected internal failure prevented completion." };
}
const Entry = struct { err: anyerror, code: []const u8, key: []const u8 };
const catalogue = [_]Entry{
    .{ .err = error.UnsupportedSourceImportVersion, .code = "source.UnsupportedSourceImportVersion", .key = "source.unsupported_source_import_version" },
    .{ .err = error.InvalidSource, .code = "source.InvalidSource", .key = "source.invalid_source" },
    .{ .err = error.UnknownField, .code = "source.UnknownField", .key = "source.unknown_field" },
    .{ .err = error.DuplicateField, .code = "source.DuplicateField", .key = "source.duplicate_field" },
    .{ .err = error.MissingField, .code = "source.MissingField", .key = "source.missing_field" },
    .{ .err = error.IdCollision, .code = "source.IdCollision", .key = "source.id_collision" },
    .{ .err = error.InvalidReference, .code = "source.InvalidReference", .key = "source.invalid_reference" },
    .{ .err = error.InvalidFieldType, .code = "source.InvalidFieldType", .key = "source.invalid_field_type" },
    .{ .err = error.FieldOutOfRange, .code = "source.FieldOutOfRange", .key = "source.field_out_of_range" },
    .{ .err = error.InvalidGeneration, .code = "source.InvalidGeneration", .key = "source.invalid_generation" },
    .{ .err = error.InvalidCapabilityDeclaration, .code = "source.InvalidCapabilityDeclaration", .key = "source.invalid_capability_declaration" },
    .{ .err = error.UnsupportedCapability, .code = "source.UnsupportedCapability", .key = "source.unsupported_capability" },
    .{ .err = error.InvalidUtf8, .code = "source.InvalidUtf8", .key = "source.invalid_utf8" },
    .{ .err = error.ResourceLimitExceeded, .code = "source.ResourceLimitExceeded", .key = "source.resource_limit_exceeded" },
    .{ .err = error.InvalidAuthorMetadata, .code = "project.InvalidAuthorMetadata", .key = "project.invalid_author_metadata" },
    .{ .err = error.RequiredAuthorMetadata, .code = "project.RequiredAuthorMetadata", .key = "project.required_author_metadata" },
    .{ .err = error.InvalidProjectPath, .code = "project.InvalidProjectPath", .key = "project.invalid_project_path" },
    .{ .err = error.NonCanonicalAssetPath, .code = "project.NonCanonicalAssetPath", .key = "project.non_canonical_asset_path" },
    .{ .err = error.MissingProject, .code = "project.MissingProject", .key = "project.missing_project" },
    .{ .err = error.MissingProjectDirectory, .code = "project.MissingProjectDirectory", .key = "project.missing_project_directory" },
    .{ .err = error.MissingSourceFile, .code = "project.MissingSourceFile", .key = "project.missing_source_file" },
    .{ .err = error.UnsafeProjectEntry, .code = "project.UnsafeProjectEntry", .key = "project.unsafe_project_entry" },
};
pub fn domainFailure(err: anyerror, context: project.ProjectDiagnostic) ?Diagnostic {
    if (err == error.InvalidBankVersion) return .{ .code = "source.UnsupportedSchema", .message_key = "source.unsupported_schema", .message = "The source schema is unsupported.", .args = .unsupported_schema, .context = context, .file_manifest = true };
    for (catalogue) |entry| if (entry.err == err) return .{ .code = entry.code, .message_key = entry.key, .message = "The project does not satisfy the source or project contract.", .context = context, .file_manifest = context.file_manifest };
    return null;
}
pub fn isIoError(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.AccessDenied,
        error.PermissionDenied,
        error.PathAlreadyExists,
        error.NotDir,
        error.IsDir,
        error.SymLinkLoop,
        error.NameTooLong,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.ReadOnlyFileSystem,
        error.InputOutput,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.FileTooBig,
        error.DeviceBusy,
        error.FileBusy,
        error.NoDevice,
        error.Unseekable,
        error.WriteFailed,
        error.ReadFailed,
        error.OperationUnsupported,
        error.Canceled,
        => true,
        else => false,
    };
}
pub fn unavailable(capability: Capability) Diagnostic {
    return .{ .code = "cli.CapabilityUnavailable", .message_key = "cli.capability_unavailable", .message = "The requested capability is not available in this CLI.", .args = .{ .capability = capability } };
}
pub fn success(created: bool) Diagnostic {
    return .{
        .code = if (created) "author.SourceProjectCreated" else "author.SourceOnlyValidated",
        .message_key = if (created) "author.source_project_created" else "author.source_only_validated",
        .message = if (created) "Created project.toml and .gitignore. This is an editable source-valid project; media, quality, domain, bank and runtime validation did not run." else "Source syntax, types, references, author metadata, project layout and referenced ordinary-file existence checked. Media, quality, domain, bank and runtime validation did not run.",
        .severity = .info,
        .args = .source_scope,
    };
}
pub fn importSuccess(selected: usize, published: usize, publication: ingestion.PublicationStatus) Diagnostic {
    return .{ .code = "author.ProjectImported", .severity = .info, .message_key = "author.project_imported", .message = "Original assets and edited source were committed in the new project. An empty private staging container is retained.", .args = .{ .import_summary = .{ .selected_assets = selected, .published_assets = published, .publication = publication } } };
}
pub fn preArrangementImportSuccess(selected: usize, published: usize, publication: ingestion.PublicationStatus) Diagnostic {
    return .{ .code = "author.SourceAssetsImported", .severity = .info, .message_key = "author.source_assets_imported", .message = "Original assets were imported into the new project and preliminary source quality was checked. Arrangement, storage, encoding and bank validation did not run. An empty private staging container is retained.", .args = .{ .prearrangement_summary = .{ .selected_assets = selected, .published_assets = published, .publication = publication } } };
}
pub fn importPublicationFailure(err: anyerror, publication: ingestion.PublicationStatus) Diagnostic {
    var result = if (err == error.OutOfMemory) internal(err) else ioFailure(if (err == error.PathAlreadyExists) .exists else .output, .publish, .project);
    result.args = .{ .import_publication = publication };
    return result;
}
pub fn pipelineSuccess(scope: pipeline.reports.Scope, published: bool) Diagnostic {
    return .{
        .code = if (scope == .media) "author.MediaAnalyzed" else if (scope == .inspected) "author.BankInspected" else if (published) "author.BankBuilt" else "author.ProjectValidated",
        .message_key = if (scope == .media) "author.media_analyzed" else if (scope == .inspected) "author.bank_inspected" else if (published) "author.bank_built" else "author.project_validated",
        .message = if (scope == .media) "Declared media was imported and measured in memory. No assets were added to the project; domain/bank validation and runtime preview did not run." else if (scope == .inspected) "Loaded the compiled bank through the existing loader. The report contains its stored media provenance; runtime preview did not run." else if (published) "Created the requested compiled bank using shared media and required domain producers. Runtime preview did not run." else "Shared media, all required domain producers, bank validation and serialization succeeded. No bank was written; runtime preview did not run.",
        .severity = .info,
        .args = .{ .pipeline_scope = scope },
    };
}
fn withPipelineFailure(diagnostic: Diagnostic, failure: pipeline.Failure) Diagnostic {
    var result = diagnostic;
    result.args = .{ .pipeline_failure = failure };
    result.context = .{ .context = .{ .object_id = failure.sound_id } };
    if (failure.source_expectation) |expectation| {
        result.context.file_manifest = true;
        result.file_manifest = true;
        result.context.context.table = .sounds;
        result.context.context.setField(switch (expectation.field) {
            .source_hash => "source_import.source_hash",
            .source_rate_hz => "source_import.source_rate_hz",
            .source_layout => "source_import.source_layout",
            .source_channel_mask => "source_import.source_channel_mask",
        });
    }
    return result;
}
pub fn pipelineFailure(err: anyerror, failure: pipeline.Failure) Diagnostic {
    // Already-owned metadata survives exhaustion. No allocation, borrowed
    // source text or error-path formatting is needed to retain the real stage.
    if (err == error.OutOfMemory) return withPipelineFailure(internal(err), failure);
    // Error-set member names are static implementation-owned labels, never OS
    // messages or source strings. Preserve the exact first producer error tag.
    inline for (@typeInfo(pipeline.BuildError).error_set.?) |member| {
        if (err == @field(anyerror, member.name)) return withPipelineFailure(.{
            .code = "pipeline." ++ member.name,
            .message_key = "pipeline." ++ member.name,
            .message = "The shared producer or compiled-bank operation failed.",
        }, failure);
    }
    return withPipelineFailure(internal(err), failure);
}
const JsonDiagnostic = struct {
    code: []const u8,
    severity: []const u8,
    file: ?[]const u8,
    line: ?usize,
    column: ?usize,
    location_kind: ?[]const u8,
    table: ?[]const u8,
    record_index: ?u32,
    object_id: ?[]const u8,
    field: ?[]const u8,
    message_key: []const u8,
    args: Args,
};
const JsonOutput = struct { kind: []const u8, file: ?[]const u8, hash: []const u8 };
const JsonHash = struct { algorithm: []const u8 = "sha256", scope: []const u8 = "canonical_source", value: []const u8 };
/// Stack-backed and allocation-free, including OOM reporting. Caller keeps the
/// returned slice only as long as buffer lives. No serialization exceeds 64 KiB.
pub fn renderJson(result: *const Result, buffer: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer[0..@min(buffer.len, 64 * 1024)]);
    var diagnostics: [2]JsonDiagnostic = undefined;
    var ids: [2][20]u8 = undefined;
    var count: usize = 0;
    for ([_]?*const Diagnostic{ if (result.primary) |*d| d else null, if (result.secondary) |*d| d else null }) |maybe| if (maybe) |d| {
        const c = &d.context.context;
        diagnostics[count] = .{
            .code = d.code,
            .severity = @tagName(d.severity),
            .file = if (d.file_manifest) "project.toml" else null,
            .line = c.line,
            .column = c.column,
            .location_kind = if (c.location_kind) |kind| @tagName(kind) else null,
            .table = if (d.context.author_metadata) "author_metadata" else if (c.table) |table| @tagName(table) else null,
            .record_index = c.record_index,
            .object_id = if (c.object_id) |id| try std.fmt.bufPrint(&ids[count], "{d}", .{id}) else null,
            .field = c.field(),
            .message_key = d.message_key,
            .args = d.args,
        };
        count += 1;
    };
    var outputs: [2]JsonOutput = undefined;
    for (result.outputs[0..result.output_count], 0..) |*output, index| outputs[index] = .{
        .kind = @tagName(output.kind),
        .file = switch (output.kind) {
            .project_source => "project.toml",
            .project_ignore => ".gitignore",
            .compiled_bank, .preview_bundle, .scene_bundle, .scene_project => null,
        },
        .hash = &output.hash,
    };
    try std.json.Stringify.value(.{
        .schema_version = @as(u8, 1),
        .command = if (result.command) |command| @tagName(command) else @as(?[]const u8, null),
        .success = result.exit_code == 0,
        .project_id = @as(?[]const u8, null),
        .project_hash = if (result.project_hash) |*value| @as(?JsonHash, .{ .value = value }) else null,
        .diagnostics = diagnostics[0..count],
        .outputs = outputs[0..result.output_count],
    }, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    return writer.buffered();
}
pub fn renderHuman(result: *const Result, writer: *std.Io.Writer) !void {
    for ([_]?Diagnostic{ result.primary, result.secondary }) |maybe| if (maybe) |d| {
        try writer.print("{s}: {s}", .{ d.code, d.message });
        if (d.file_manifest) {
            try writer.writeAll(" [project.toml");
            if (d.context.context.line) |line| if (d.context.context.column) |column| try writer.print(":{d}:{d}", .{ line, column });
            try writer.writeByte(']');
        }
        const c = &d.context.context;
        if (d.context.author_metadata) try writer.writeAll(" table=author_metadata") else if (c.table) |table| try writer.print(" table={s}", .{@tagName(table)});
        if (c.record_index) |index| try writer.print(" record={d}", .{index});
        if (c.object_id) |id| try writer.print(" object_id={d}", .{id});
        if (c.field()) |field| try writer.print(" field={s}", .{field});
        switch (d.args) {
            .edit_project_status => |status| {
                try writer.print(" original_modified={} draft_saved={} project_published={} stage={s} revision={d} field={s} reason={s}", .{ status.failure.original_modified, status.failure.draft_saved, status.failure.project_published, @tagName(status.failure.stage), status.failure.last_revision, status.failure.detail.path(), status.failure.detail.code });
            },
            .usage => |failure| {
                try writer.print(" reason={s}", .{@tagName(failure.reason)});
                if (failure.argument_index) |index| try writer.print(" argument={d}", .{index});
            },
            .capability => |capability| try writer.print(" capability={s}", .{@tagName(capability)}),
            .import_publication => |publication| try writer.print(" container_retained={} payload_cleanup={s} payload_published={}", .{ publication.container_retained, @tagName(publication.payload_cleanup), publication.payload_published }),
            .preview_v1_status => |status| if (d.severity != .info) {
                if (status.stage) |stage| try writer.print(" stage={s}", .{@tagName(stage)});
                if (status.first_error) |err| {
                    if (v1DiagnosticErrorName(err)) |name| try writer.print(" first_error={s}", .{name}) else try writer.writeAll(" first_error_present=true");
                }
                if (status.rejected_request_id) |id| try writer.print(" rejected_request_id={d}", .{id});
                if (status.rejected_ticket_id) |id| try writer.print(" rejected_ticket_id={d}", .{id});
                if (status.rejected_reason) |reason| try writer.print(" rejected_reason={s}", .{@tagName(reason)});
                if (status.load_failure) |reason| try writer.print(" load_failure={s}", .{@tagName(reason)});
                try writer.print(" cleanup_pending={}", .{status.cleanup_pending});
                if (status.cleanup_error) |err| {
                    if (v1DiagnosticErrorName(err)) |name| try writer.print(" cleanup_error={s}", .{name}) else try writer.writeAll(" cleanup_error_present=true");
                }
                if (status.cleanup_phase) |phase| try writer.print(" cleanup_phase={s}", .{@tagName(phase)});
            },
            else => {},
        }
        try writer.writeByte('\n');
    };
}

fn previewStatus(failure: preview.Failure) PreviewStatus {
    return .{ .stage = failure.stage, .cleanup_pending = failure.cleanup_failed or failure.retained_session != null, .rejected_request_id = if (failure.rejected_request) |value| value.id else null, .rejected_reason = if (failure.rejected_request) |value| value.reason else null };
}
pub fn previewFailure(err: anyerror, failure: preview.Failure) Diagnostic {
    var result = internal(err);
    const PublicErrors = preview.music.MusicError || preview.trace.Error || error{ InvalidArgument, ResourceLimitExceeded, ReplayMismatch, DrainPending, MissingCompiledArtifact, ArtifactIdentityMismatch };
    if (err != error.OutOfMemory) inline for (@typeInfo(PublicErrors).error_set.?) |member| {
        if (err == @field(anyerror, member.name)) {
            result = .{ .code = "preview." ++ member.name, .message_key = "preview." ++ member.name, .message = "The bounded public runtime preview or verified replay failed." };
            break;
        }
    };
    result.args = .{ .preview_status = previewStatus(failure) };
    return result;
}
pub fn previewSuccess(status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "author.PreviewRendered", .severity = .info, .message_key = "author.preview_rendered", .message = "The finite compatibility preview and fresh-owner replay completed; the preview group was published.", .args = .{ .preview_status = .{ .publication = status } } };
}
pub fn previewOutputFailure(err: anyerror, operation: Operation, status: directory_publication.PublicationStatus) Diagnostic {
    var result = ioFailure(if (err == error.PathAlreadyExists) .exists else .output, operation, .preview_bundle);
    result.args = .{ .preview_status = .{ .operation = operation, .publication = status } };
    return result;
}

fn previewV1Status(failure: preview_v1.Failure) PreviewV1Status {
    return .{ .stage = failure.stage, .cleanup_phase = failure.cleanup_phase, .cleanup_pending = failure.retained_session != null, .first_error = failure.first_error, .first_provider_error = failure.first_provider_error, .cleanup_error = failure.cleanup_error, .load_failure = failure.load_failure, .rejected_request_id = failure.rejected_request_id, .rejected_ticket_id = failure.rejected_ticket_id, .rejected_reason = failure.rejected_reason };
}
const V1PublicErrors = preview_v1.music.MusicError || error{ IncompleteContextRequest, UnboundPreviewParameter, InvalidArgument, ResourceLimitExceeded, DrainPending, MissingCompiledArtifact, ArtifactIdentityMismatch, LoadFailed, LoadPending, RequestRejected, SourceUnavailable, SourceReadFailed, SourceCloseFailed, InvalidSource };

/// Closed, static names only: unknown internal/provider details are never
/// expanded into human prose. Existing structured failure fields are preserved.
fn v1DiagnosticErrorName(err: anyerror) ?[]const u8 {
    if (err == error.UnsafeFrameRange) return "UnsafeFrameRange";
    if (err == error.OutOfMemory) return "OutOfMemory";
    inline for (@typeInfo(V1PublicErrors).error_set.?) |member| {
        if (err == @field(anyerror, member.name)) return member.name;
    }
    return null;
}

/// Classify only a real, fully cleaned capture refusal. The error name alone
/// cannot identify a binding field: other checked runtime arithmetic uses it.
/// Dispatch shares this predicate to preserve the historical exit-6 contract.
pub fn isUnsafeFrameRequestRejection(err: anyerror, failure: preview_v1.Failure) bool {
    return err == error.UnsafeFrameRange and failure.first_error != null and failure.first_error.? == error.UnsafeFrameRange and
        failure.stage == .capture and failure.rejected_reason == .resource_limit and
        failure.rejected_request_id != null and failure.rejected_ticket_id != null and
        failure.first_provider_error == null and failure.load_failure == null and
        failure.retained_session == null and failure.cleanup_error == null and failure.cleanup_phase == null;
}

pub fn previewV1Failure(err: anyerror, failure: preview_v1.Failure) Diagnostic {
    var result = internal(err);
    const PublicErrors = V1PublicErrors;
    if (err != error.OutOfMemory) inline for (@typeInfo(PublicErrors).error_set.?) |member| {
        if (err == @field(anyerror, member.name)) {
            result = .{ .code = "preview.V1" ++ member.name, .message_key = "preview.v1." ++ member.name, .message = "The explicit V1 render-only preview failed. No complete replay is claimed." };
            break;
        }
    };
    if (isUnsafeFrameRequestRejection(err, failure)) result = .{
        .code = "preview.V1UnsafeFrameRange",
        .message_key = "preview.v1.UnsafeFrameRange",
        .message = "The preview request exceeds a safe runtime frame range. Check binding frame durations and request timing; reduce the requested range. No preview bundle was published.",
    };
    result.args = .{ .preview_v1_status = previewV1Status(failure) };
    return result;
}
pub fn previewV1ReplayUnavailable() Diagnostic {
    return .{ .code = "preview.V1ReplayUnavailable", .message_key = "preview.v1.replay_unavailable", .message = "V1 replay is not implemented. Explicit --runtime v1 --render-only enables only the supported V1 rendering path.", .args = .{ .preview_v1_status = .{ .stage = .input } } };
}
pub fn previewV1Success(status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "author.PreviewV1Rendered", .severity = .info, .message_key = "author.preview_v1_rendered", .message = "The finite V1 render-only capture and actual runtime shutdown completed; the preview group was published. Complete replay is unavailable.", .args = .{ .preview_v1_status = .{ .publication = status } } };
}
pub fn previewV1OutputFailure(err: anyerror, operation: Operation, status: directory_publication.PublicationStatus) Diagnostic {
    var result = ioFailure(if (err == error.PathAlreadyExists) .exists else .output, operation, .preview_bundle);
    result.args = .{ .preview_v1_status = .{ .operation = operation, .publication = status } };
    return result;
}

pub fn sceneFailure(err: anyerror, failure: scene_bundle.Failure, status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "scene.BundleRejected", .message_key = "scene.bundle_rejected", .message = @errorName(err), .args = .{ .scene_status = .{ .failure = failure, .publication = status } } };
}
pub fn sceneSuccess(published: bool, status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = if (published) "scene.BundlePublished" else "scene.BundleInspected", .severity = .info, .message_key = "scene.bundle_verified", .message = "Scene bundle integrity and bounded graph/script contract checked; runtime admission and playback are not claimed.", .args = .{ .scene_status = .{ .failure = .{ .stage = if (published) .publish else .inspect }, .publication = status } } };
}

pub fn createSceneFailure(err: anyerror, failure: create_scene.Failure, operation: Operation, status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "scene.ProjectCreationRejected", .message_key = "scene.project_creation_rejected", .message = if (err == error.RecipeNeedsSeparateInputDirectory) "Place the recipe and source assets under inputs/: create-scene inputs/recipe.json --into project. The new project and diagnostics must be outside that input directory." else @errorName(err), .args = .{ .create_scene_status = .{ .failure = failure, .operation = operation, .publication = status } } };
}
pub fn createSceneSuccess(status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "scene.ProjectCreated", .severity = .info, .message_key = "scene.project_created", .message = "A fresh editable fixed-profile scene project was created through the shared media importer; no bank or runtime playback is claimed. Empty private staging containers may remain.", .args = .{ .create_scene_status = .{ .operation = .publish, .publication = status } } };
}

pub fn editProjectFailure(err: anyerror, failure: edit_scene.Failure, operation: Operation, status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "scene.ProjectEditRejected", .message_key = "scene.project_edit_rejected", .message = @errorName(err), .args = .{ .edit_project_status = .{ .failure = failure, .operation = operation, .publication = status } } };
}
pub fn editProjectSuccess(failure: edit_scene.Failure, status: directory_publication.PublicationStatus) Diagnostic {
    return .{ .code = "scene.EditedProjectPublished", .severity = .info, .message_key = "scene.edited_project_published", .message = "A fresh edited project branch was published; the original project was not modified. No runtime or PCM qualification is claimed.", .args = .{ .edit_project_status = .{ .failure = failure, .operation = .publish, .publication = status } } };
}

/// Retains the owned compiler facts and exact source location from create-scene.
/// A generic preparation-stage label must not hide the actual producer error.
/// No publication state can be acquired by this command.
pub fn checkSceneFailure(err: anyerror, failure: create_scene.Failure, operation: Operation) Diagnostic {
    var reported = failure;
    if (std.mem.eql(u8, reported.detail.code, "official_media_import")) reported.detail.code = @errorName(err);
    return .{ .code = "scene.StemPreflightRejected", .message_key = "scene.stem_preflight_rejected", .message = if (err == error.RecipeNeedsSeparateInputDirectory) "Place the recipe and source assets under inputs/: check-scene inputs/recipe.json. Diagnostics must be outside that input directory." else @errorName(err), .args = .{ .create_scene_status = .{ .failure = reported, .operation = operation, .include_preflight_details = true } } };
}
pub fn checkSceneSuccess() Diagnostic {
    return .{ .code = "scene.StemsChecked", .severity = .info, .message_key = "scene.stems_checked", .message = "All 16 fixed-profile sources passed the shared media importer and quality gates. No project, staging directory, bank or runtime playback was created.", .args = .{ .create_scene_status = .{} } };
}
