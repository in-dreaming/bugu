//! Explicit offline resident stage capacity. ConfigV1 and default admission stay unchanged.
const layer = @import("runtime_layer_contract.zig");
pub const EnvelopeV1 = struct {
    version: u16 = 1,
    max_gain_bindings: u16,
};
pub const KindV1 = enum { plain, optional, graph_resident_stinger };
pub const RequestV1 = union(KindV1) {
    plain,
    optional: layer.ConfigV1,
    graph_resident_stinger,
};
