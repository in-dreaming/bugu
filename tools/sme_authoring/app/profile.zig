//! Explicit session-local preview profile controls over actual selected source IDs.
//! No binding is inferred from record names, bank capabilities or schema defaults.
const std = @import("std");
const work = @import("sme-author-workspace");
const inspector = @import("inspector.zig");
const preview = @import("preview.zig");
const runtime = preview.runtime;
pub const Selection = struct {
    document_id: u64 = 0,
    revision: u64 = 0,
    layer: ?runtime.music.LayerId = null,
    parameter: ?runtime.music.MusicParameterId = null,
    fn current(self: *const Selection, doc: *const work.Document) bool {
        return self.document_id == doc.id and self.revision == doc.revision;
    }
    pub fn pick(self: *Selection, doc: *const work.Document, model: *inspector.Model, layer: bool) !void {
        model.refresh(doc);
        const parsed = if (model.parsed) |*value| value else return error.InvalidDraft;
        const authors = parsed.sourceAST().authors;
        if (model.selected >= authors.len) return error.NoSelectedRecord;
        const selected = authors[model.selected];
        if (layer and selected.table != .layers) return error.SelectLayerForBinding;
        if (!layer and selected.table != .parameters) return error.SelectParameterForBinding;
        var next: Selection = if (self.current(doc)) self.* else .{ .document_id = doc.id, .revision = doc.revision };
        if (layer) next.layer = try runtime.music.LayerId.fromName(selected.id)
        else next.parameter = try runtime.music.MusicParameterId.fromName(selected.id);
        self.* = next;
    }
    pub fn bind(self: *const Selection, doc: *const work.Document, model: *preview.Model) !void {
        if (!self.current(doc)) return error.StaleProfileSelection;
        const layer = self.layer orelse return error.SelectLayerForBinding;
        const parameter = self.parameter orelse return error.SelectParameterForBinding;
        var value = config(model);
        var bindings: std.ArrayList(runtime.configuration.Binding) = .empty;
        defer bindings.deinit(model.owner.allocator);
        try bindings.appendSlice(model.owner.allocator, value.layer_gain.bindings);
        var found = false;
        for (bindings.items) |*binding| if (binding.layer == layer) {
            binding.parameter = parameter;
            found = true;
            break;
        };
        if (!found) {
            // An explicit bounded UI list, not a claim about runtime capacity.
            if (bindings.items.len >= 64) return error.ProfileBindingCapacity;
            try bindings.append(model.owner.allocator, .{ .layer = layer, .parameter = parameter });
        }
        value.layer_gain.bindings = bindings.items;
        try model.setRuntimeConfig(value); // Deep copy before temporary storage ends.
    }
};
pub fn config(model: *const preview.Model) runtime.music.MusicRuntimeConfigV1 {
    if (model.runtime_config) |owned| return owned.value;
    return .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = runtime.quantum_frames };
}
pub fn toggleSampling(model: *preview.Model) !void {
    var value = config(model);
    value.layer_gain.parameter_sampling = if (value.layer_gain.parameter_sampling == .accepted_only) .observed_control_v1 else .accepted_only;
    try model.setRuntimeConfig(value);
}
pub fn toggleSfx(model: *preview.Model) !void {
    var value = config(model);
    value.sfx_generation_custody = if (value.sfx_generation_custody == .untracked) .bounded_v1 else .untracked;
    try model.setRuntimeConfig(value);
}
pub fn label(model: *const preview.Model, selection: *const Selection, doc: *const work.Document, row: usize, buffer: []u8) ![]const u8 {
    const value = config(model);
    return switch (row) {
        0 => std.fmt.bufPrint(buffer, "Bindings {d}; SFX {s}", .{ value.layer_gain.bindings.len, @tagName(value.sfx_generation_custody) }),
        1 => std.fmt.bufPrint(buffer, "{s}; picks {s}/{s}", .{ @tagName(value.layer_gain.parameter_sampling), if (selection.current(doc) and selection.layer != null) "L" else "-", if (selection.current(doc) and selection.parameter != null) "P" else "-" }),
        else => "",
    };
}
