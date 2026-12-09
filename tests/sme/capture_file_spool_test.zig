//! Explicitly registered real asynchronous RCF3 file transport scenarios.
const spool = @import("sme-capture-file-spool");

test "RCF3 actual asynchronous file round trip has one terminal and joins" {
    try spool.scenario1();
}

test "RCF3 immutable reader rejects corruption and trailer truncation" {
    try spool.scenario2();
}

test "RCF3 terminal acceptance cannot replace explicit handoff or actual join" {
    try spool.scenario3();
}

test "RCF3 parser rejects oversized lengths and exhausted input work before reading" {
    try spool.scenario4();
}

test "RCF3 exhausted writer work is sticky and still joins" {
    try spool.scenario5();
}

test "RCF3 real short writes complete but zero fail and uncertain writes stay incomplete" {
    try spool.scenario6();
}

test "RCF3 held real writer lease exhausts exactly four pages and remains pinned until join" {
    try spool.scenario7();
}
