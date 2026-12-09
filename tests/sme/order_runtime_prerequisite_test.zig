//! Partial Runtime checkpoint mapping and real completion queue methods.
const rt = @import("bugu_audio").runtime;

test "runtime prerequisite order exhaustively maps source sites and preserves zero presence" {
    try rt.PrerequisiteOrderTests.mapping();
}

test "runtime prerequisite completion order keeps actual Render and Control full empty outcomes" {
    try rt.PrerequisiteOrderTests.completionOutcomes();
}

test "runtime prerequisite completion failure never changes queue results" {
    try rt.PrerequisiteOrderTests.completionFailure();
}
