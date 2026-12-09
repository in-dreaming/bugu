const audio = @import("bugu_audio");
const checks = audio.runtime.OptionalLayerChangeTests;
test "optional tracked change schedule failure discards with exact retained slot receipt" {
    try checks.unsubmitted();
}
test "optional tracked change waits for real post-frame release before return" {
    try checks.postframe();
}
test "optional tracked change group release returns exact original identity" {
    try checks.groupReleased();
}
test "optional layer wrappers reject absent real Tick authority" {
    try checks.noTickAuthority();
}
test "optional returned slot credits exhaust deterministically and untracked reuse stays unchanged" {
    try checks.slotExhaustion();
}
test "optional scoped budget preserves exact foreign real and virtual reservations" {
    try checks.foreignReservations();
}
test "optional Control destroy retains produced return receipt until exact acknowledgement" {
    try checks.destroyUnacked();
}
test "optional deferral retains actual real state and refuses unknown group state" {
    try checks.deferralState();
}
test "optional scoped real capacity records global planned demand without reserving foreign capacity" {
    try checks.scopedRealPlanningCount();
}
