#!/usr/bin/env python3
"""Structural/source-hash binding only. Never execute artifacts or qualify release.

A matched check still requires independent execution review. Retained runner
output may be only a tail; finding all three records does not prove full stdout.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
from pathlib import Path
from typing import Any

MARKER = b"SME_ADMISSION_FAULT_REPORT_V1 "
MAX_JSON = 2 * 1024 * 1024
MAX_RAW = 16 * 1024 * 1024
MAX_SOURCE = 16 * 1024 * 1024
MAX_ELF = 512 * 1024 * 1024
MAX_RECORD = 4096
CASES = {
    "retained_receipt_capacity": "fixed command block and terminal receipt saturation are lossless and bounded",
    "normal_and_emergency_admission": "bounded emergency lane remains usable under full normal ingress",
    "accepted_journal_retention": "full immediate journal retains accepted play ticket and owner through bounded shutdown drain",
}
REQUIRED_BLOCKERS = {
    "nominal_metric_windows": "open", "same_owner_phase_route": "open",
    "unified_run_evidence": "open", "profiling_cost": "failed_diagnostic",
    "rt_bounded_audit": "open", "native_physical": "blocked",
    "distinct_eight_hour_runs": "not_run",
}


class InvalidEvidence(ValueError):
    pass


def require(condition: bool, reason: str) -> None:
    if not condition:
        raise InvalidEvidence(reason)


def unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        require(key not in result, "duplicate_json_key")
        result[key] = value
    return result


def bounded_int(value: str) -> int:
    # Report identities/counts fit u64; reject giant decimal parsing before
    # depending on interpreter-specific integer digit limits.
    require(len(value.lstrip("-")) <= 20, "integer_too_large")
    return int(value)


def decode_json(data: bytes) -> Any:
    require(len(data) <= MAX_JSON, "json_too_large")
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object, parse_int=bounded_int,
                          parse_constant=lambda _: (_ for _ in ()).throw(InvalidEvidence("nonfinite_json")))
    except InvalidEvidence:
        raise
    except (UnicodeError, ValueError, RecursionError) as exc:
        raise InvalidEvidence("invalid_json") from exc


def confined(root: Path, relative: str) -> Path:
    require(isinstance(relative, str) and relative != "", "invalid_relative_path")
    part = Path(relative)
    require(not part.is_absolute() and ".." not in part.parts and "\\" not in relative,
            "path_escape")
    try:
        base = root.resolve(strict=True)
        resolved = (base / part).resolve(strict=True)
    except RuntimeError as exc:
        # pathlib uses RuntimeError for symlink loops on supported Python.
        # Convert this precise path-resolution failure, not arbitrary bugs.
        raise InvalidEvidence("path_resolution_failed") from exc
    require(resolved != base and resolved.is_relative_to(base), "path_escape")
    require(resolved.is_file(), "not_regular_file")
    return resolved


def bounded_read(path: Path, limit: int) -> bytes:
    require(path.stat().st_size <= limit, "file_too_large")
    with path.open("rb") as stream:
        result = stream.read(limit + 1)
    require(len(result) <= limit, "file_too_large")
    return result


def check_file(root: Path, description: dict[str, Any], limit: int) -> tuple[Path, bytes | None]:
    require(isinstance(description, dict), "invalid_file_binding")
    path = confined(root, description.get("path"))
    expected_bytes = description.get("bytes")
    expected_hash = description.get("sha256")
    require(type(expected_bytes) is int and 0 <= expected_bytes <= limit, "invalid_file_size")
    require(isinstance(expected_hash, str) and re.fullmatch(r"[0-9a-f]{64}", expected_hash) is not None,
            "invalid_file_hash")
    require(path.stat().st_size == expected_bytes, "file_size_mismatch")
    digest = hashlib.sha256()
    total = 0
    retained = bytearray() if limit <= MAX_RAW else None
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            total += len(chunk)
            require(total <= limit, "file_too_large")
            digest.update(chunk)
            if retained is not None:
                retained.extend(chunk)
    require(total == expected_bytes and digest.hexdigest() == expected_hash, "file_hash_mismatch")
    return path, bytes(retained) if retained is not None else None


def identity(value: Any) -> dict[str, str]:
    require(isinstance(value, dict) and set(value) == {"commit", "tree"}, "invalid_source_identity")
    require(all(isinstance(v, str) and re.fullmatch(r"[0-9a-f]{40}", v) for v in value.values()),
            "invalid_source_identity")
    return value


def check_inventory(source_root: Path, inventory: dict[str, Any]) -> dict[str, Any]:
    require(isinstance(inventory, dict) and inventory.get("schema_version") == 1 and type(inventory.get("schema_version")) is int, "inventory_schema")
    require(inventory.get("overall_release") == "blocked", "inventory_cannot_qualify")
    blockers = inventory.get("blockers")
    require(isinstance(blockers, list) and len(blockers) == len(REQUIRED_BLOCKERS), "missing_release_blocker")
    require({row.get("id"): row.get("status") for row in blockers if isinstance(row, dict)} == REQUIRED_BLOCKERS,
            "missing_release_blocker")
    cost = next(row for row in blockers if row["id"] == "profiling_cost")
    require(isinstance(cost.get("detail"), str) and "9/16" in cost["detail"], "missing_cost_failure")
    sources = inventory.get("source_files")
    require(isinstance(sources, list) and sources, "missing_source_bindings")
    bound: dict[str, bytes] = {}
    for source in sources:
        name = source.get("path") if isinstance(source, dict) else None
        require(name not in bound, "duplicate_source_binding")
        _, data = check_file(source_root, source, MAX_SOURCE)
        assert data is not None
        bound[name] = data
    descriptor = "src/music/trace_metrics.zig"
    require(descriptor in bound, "missing_metric_descriptor")
    match = re.search(rb"pub const Metric = enum\(u8\)\s*\{([^}]+)\}", bound[descriptor])
    require(match is not None, "metric_descriptor_unrecognized")
    try:
        actual_names = [part.strip().decode("ascii") for part in match.group(1).split(b",") if part.strip()]
    except UnicodeError as exc:
        raise InvalidEvidence("metric_descriptor_unrecognized") from exc
    require(len(actual_names) == 23 and len(set(actual_names)) == 23, "metric_set_changed")
    require(inventory.get("metric_descriptor_schema") == 2 and inventory.get("coverage_schema") == 4,
            "inventory_schema_versions")
    require(re.search(rb"pub const descriptor_schema_version: u32 = 2;", bound[descriptor]) is not None,
            "metric_descriptor_schema_changed")
    coverage_path = "tools/sme_stress/metric_coverage.zig"
    require(coverage_path in bound and re.search(rb"pub const schema_version: u32 = 4;", bound[coverage_path]) is not None,
            "coverage_schema_changed")
    rows = inventory.get("metrics")
    require(isinstance(rows, list) and len(rows) == len(actual_names), "missing_metric")
    names = [row.get("metric") for row in rows if isinstance(row, dict)]
    require(len(names) == len(rows) and len(set(names)) == len(names) and set(names) == set(actual_names),
            "metric_set_mismatch")
    cases_checked = 0
    for row in rows:
        require(row.get("overall") == "blocked", "metric_cannot_qualify")
        require(row.get("coverage_schema") == 4, "metric_coverage_schema_mismatch")
        require(row.get("unit") in {"events", "frames", "nanoseconds"}, "invalid_metric_unit")
        require(isinstance(row.get("identity_window"), str) and row["identity_window"], "missing_window")
        require(isinstance(row.get("missing"), list) and row["missing"], "missing_metric_gap")
        for reference in row.get("producer_sources", []):
            require(reference.get("path") in bound, "unbound_source_reference")
        for key in ("fault_cases", "related_behavior_cases"):
            for case in row.get(key, []):
                path, name = case.get("path"), case.get("name")
                require(path in bound and isinstance(name, str), "unbound_test_reference")
                literal = ('test "' + name.replace('\\', '\\\\').replace('"', '\\"') + '"').encode()
                require(bound[path].count(literal) == 1, "test_name_missing_or_ambiguous")
                # Source presence is not current execution qualification.
                require(case.get("current_base_execution") == "not_verified", "unsupported_execution_claim")
                cases_checked += 1
        require(row.get("execution", {}).get("current_base") == "not_verified", "unsupported_execution_claim")
        for prior in row.get("execution", {}).get("documented_prior", []):
            require(prior.get("document") in bound, "unbound_prior_document")
    fault_cases = inventory.get("fault_report_cases")
    require(isinstance(fault_cases, list) and len(fault_cases) == len(CASES), "missing_fault_report_case")
    require({row.get("case_id"): row.get("name") for row in fault_cases if isinstance(row, dict)} == CASES,
            "fault_report_case_mismatch")
    for case in fault_cases:
        expected = "retained_and_drained" if case["case_id"] == "accepted_journal_retention" else "expected_degraded"
        require(case.get("path") == "tests/sme/scheduler_test.zig" and case.get("expected_case") == expected
                and case.get("nominal_producer_status") == "incomplete" and case.get("execution") == "not_run",
                "unsupported_fault_qualification")
        require(case["path"] in bound and bound[case["path"]].count(('test "' + case["name"] + '"').encode()) == 1,
                "test_name_missing_or_ambiguous")
    return {"metric_count": len(rows), "source_files_checked": len(bound),
            "test_references_checked": cases_checked, "structural_status": "valid",
            "execution_evidence": "not_verified", "overall_release": "blocked"}


def expected_report(record: dict[str, Any]) -> None:
    require(isinstance(record, dict), "invalid_marker_record")
    require(type(record.get("schema_version")) is int and record["schema_version"] == 1, "marker_schema")
    require(set(record) == {"schema_version", "case_id", "fault_case", "scope", "source_binding",
                            "nominal_qualification", "overall_release", "refusal_unit", "receipt_unit",
                            "release_unit", "evidence"}, "unexpected_report_fields")
    case = record.get("case_id")
    require(case in CASES, "wrong_case")
    required = {
        "scope": "source_bound_test_case", "source_binding": "external_run_manifest_required",
        "nominal_qualification": "not_established", "overall_release": "blocked",
        "refusal_unit": "refused_admission_attempts", "receipt_unit": "actual_validated_receipts",
        "release_unit": "actual_successful_releases",
    }
    for key, value in required.items():
        require(record.get(key) == value, "invalid_report_scope")
    expected_class = "retained_and_drained" if case == "accepted_journal_retention" else "expected_degraded"
    require(record.get("fault_case") == expected_class, "unexpected_fault_class")
    evidence = record.get("evidence")
    require(isinstance(evidence, dict) and set(evidence) == {case}, "invalid_evidence_variant")
    facts = evidence[case]
    require(isinstance(facts, dict), "invalid_facts")
    cleanup = facts.get("cleanup")
    require(isinstance(cleanup, dict) and set(cleanup) == {"live_instances", "snapshot_pins", "render_pins"},
            "invalid_cleanup")
    require(all(type(value) is int and value == 0 for value in cleanup.values()), "incomplete_cleanup")
    if case == "retained_receipt_capacity":
        expected = {"prepared": 64, "submitted": 64, "refused": 2, "validated_receipts": 2048,
                    "released": 64, "legacy_overflow": 2, "legacy_receipt_backpressure": 2,
                    "legacy_blocks_high_water": 64, "legacy_commands_high_water": 2048}
    elif case == "normal_and_emergency_admission":
        expected = {"normal_accepted": 3968, "normal_refused": 1, "emergency_refused": 1,
                    "accepted_intents": 32, "cancelled": 1, "too_late": 31, "released": 1}
    else:
        expected = {"accepted_plays": 1, "blocked_drained": 0, "drain_pending_errors": 1,
                    "validated_completions": 1, "final_owner_references": 0}
        a, b = facts.get("retained_sequence_before"), facts.get("retained_sequence_after")
        references = facts.get("retained_owner_references")
        require(type(a) is int and 0 <= a <= 2**64 - 1 and type(b) is int and a == b,
                "retained_sequence_mismatch")
        require(type(references) is int and 0 < references <= 2**64 - 1, "missing_owner_retention")
    allowed = set(expected) | {"cleanup"}
    if case == "accepted_journal_retention":
        allowed |= {"retained_sequence_before", "retained_sequence_after", "retained_owner_references"}
    require(set(facts) == allowed, "unexpected_fact_fields")
    for key, value in expected.items():
        require(type(facts.get(key)) is int and facts[key] == value, "fact_mismatch")


def parse_reports(raw: bytes) -> list[dict[str, Any]]:
    require(len(raw) <= MAX_RAW, "raw_too_large")
    result: dict[str, dict[str, Any]] = {}
    for line in raw.splitlines(keepends=True):
        if MARKER not in line:
            continue
        require(line.count(MARKER) == 1, "duplicate_marker_line")
        require(line.endswith(b"\n"), "truncated_marker")
        # Zig test runner may prefix its progress on the same stderr line.
        payload = line.split(MARKER, 1)[1].rstrip(b"\r\n")
        require(len(payload) <= MAX_RECORD, "marker_too_large")
        record = decode_json(payload)
        expected_report(record)
        case = record["case_id"]
        require(case not in result, "duplicate_case")
        result[case] = record
    require(set(result) == set(CASES), "missing_case")
    return [result[case] for case in CASES]


def check_artifacts(source_root: Path, artifact_root: Path, binding: dict[str, Any]) -> dict[str, Any]:
    require(isinstance(binding, dict) and type(binding.get("schema_version")) is int and binding["schema_version"] == 1, "binding_schema")
    source_identity = identity(binding.get("source_identity"))
    _, inventory_data = check_file(source_root, binding.get("inventory"), MAX_JSON)
    inventory_result = check_inventory(source_root, decode_json(inventory_data))
    test_source, test_data = check_file(source_root, binding.get("test_source"), MAX_SOURCE)
    require(binding["test_source"]["path"] == "tests/sme/scheduler_test.zig", "wrong_test_source")
    selection = binding.get("selection")
    require(isinstance(selection, list) and len(selection) == len(CASES), "invalid_selection")
    require({x.get("case_id"): x.get("test_name") for x in selection if isinstance(x, dict)} == CASES,
            "wrong_selection")
    for name in CASES.values():
        require(test_data.count(('test "' + name + '"').encode()) == 1, "test_name_missing_or_ambiguous")
    _, runner_data = check_file(artifact_root, binding.get("runner_report"), MAX_JSON)
    runner = decode_json(runner_data)
    require(runner.get("current_source_identity") == source_identity and runner.get("source_unchanged") is True,
            "source_identity_mismatch")
    require(isinstance(binding.get("target"), str) and binding["target"], "missing_target")
    require(binding.get("mode") in {"Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"}, "invalid_mode")
    checks = runner.get("checks")
    require(isinstance(checks, list), "missing_run_checks")
    matched = [row for row in checks if row.get("target") == binding["target"] and row.get("mode") == binding["mode"]]
    require(len(matched) == 1, "ambiguous_run_check")
    row = matched[0]
    require(row.get("status") == "passed" and type(row.get("exit_code")) is int and row["exit_code"] == 0,
            "run_not_successful")
    for name in ("timeout", "output_limit", "output_incomplete", "custody_unknown"):
        require(row.get(name) is False, "run_incomplete_or_unknown")
    for name in ("child_reaped", "reader_joined"):
        require(row.get(name) is True, "run_custody_unconfirmed")
    for name in ("termination_errors", "reader_errors"):
        require(row.get(name) == [], "run_cleanup_error")
    summary = row.get("summary", {})
    require(type(summary.get("steps_passed")) is int and summary["steps_passed"] > 0
            and summary["steps_passed"] == summary.get("steps_total"), "build_summary_incomplete")
    _, raw = check_file(artifact_root, binding.get("raw_output"), MAX_RAW)
    reports = parse_reports(raw)
    check_file(artifact_root, binding.get("executable"), MAX_ELF)
    return {"schema_version": 1, "artifact_binding": "matched", "inventory": inventory_result,
            "source_identity_claim": source_identity, "case_reports": reports,
            "capture_scope": "retained_runner_output_not_full_stream",
            "external_execution_review": "required", "nominal_qualification": "not_established",
            "overall_release": "blocked", "release_blockers": sorted(REQUIRED_BLOCKERS)}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--artifact-root", type=Path, required=True)
    parser.add_argument("--binding", required=True, help="relative binding JSON under artifact root")
    parser.add_argument("--check-structure", action="store_true", help="exit0 only for matched structure; never release PASS")
    args = parser.parse_args(argv)
    try:
        binding = decode_json(bounded_read(confined(args.artifact_root, args.binding), MAX_JSON))
        result = check_artifacts(args.source_root, args.artifact_root, binding)
    except (InvalidEvidence, OSError, TypeError, KeyError, AttributeError, RecursionError) as exc:
        result = {"schema_version": 1, "artifact_binding": "invalid", "reason": str(exc) if isinstance(exc, InvalidEvidence) else type(exc).__name__,
                  "external_execution_review": "required", "overall_release": "blocked"}
        print(json.dumps(result, sort_keys=True))
        return 2
    print(json.dumps(result, sort_keys=True))
    return 0 if args.check_structure else 1


if __name__ == "__main__":
    raise SystemExit(main())
