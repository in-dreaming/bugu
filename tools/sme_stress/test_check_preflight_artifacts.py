"""Synthetic file/record fixtures only; never claim these are actual run evidence."""
import contextlib
import copy
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest

import check_preflight_artifacts as c

METRICS = "callback_duration callback_deadline_miss render_duration control_duration planner_duration rendered_frames submitted_frames pending_frames flushed_frames delivered_observation stream_starvation backend_reported_underrun physical_glitch command_overflow receipt_overflow completion_overflow trace_overflow cancellation stale_epoch acquire_retry lease_pin_retry lease_retired lease_reclaimed".split()


def descriptor(path, root):
    data = path.read_bytes()
    return {"path": path.relative_to(root).as_posix(), "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def report(case):
    cleanup = {"live_instances": 0, "snapshot_pins": 0, "render_pins": 0}
    facts = {
        "retained_receipt_capacity": {"prepared": 64, "submitted": 64, "refused": 2, "validated_receipts": 2048,
            "released": 64, "legacy_overflow": 2, "legacy_receipt_backpressure": 2,
            "legacy_blocks_high_water": 64, "legacy_commands_high_water": 2048, "cleanup": cleanup},
        "normal_and_emergency_admission": {"normal_accepted": 3968, "normal_refused": 1, "emergency_refused": 1,
            "accepted_intents": 32, "cancelled": 1, "too_late": 31, "released": 1, "cleanup": cleanup},
        "accepted_journal_retention": {"accepted_plays": 1, "blocked_drained": 0,
            "retained_sequence_before": 4129, "retained_sequence_after": 4129, "retained_owner_references": 2,
            "drain_pending_errors": 1, "validated_completions": 1, "final_owner_references": 0, "cleanup": cleanup},
    }[case]
    return {"schema_version": 1, "case_id": case,
        "fault_case": "retained_and_drained" if case == "accepted_journal_retention" else "expected_degraded",
        "scope": "source_bound_test_case", "source_binding": "external_run_manifest_required",
        "nominal_qualification": "not_established", "overall_release": "blocked",
        "refusal_unit": "refused_admission_attempts", "receipt_unit": "actual_validated_receipts",
        "release_unit": "actual_successful_releases", "evidence": {case: facts}}


def raw_bytes(records=None):
    if records is None:
        records = [report(case) for case in c.CASES]
    return b"".join(b"1/3 source.test..." + c.MARKER + json.dumps(item).encode() + b"\n" for item in records)


class SyntheticArtifacts(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.source = self.base / "source"
        self.artifacts = self.base / "artifacts"
        self.source.mkdir()
        self.artifacts.mkdir()
        self.identity = {"commit": "1" * 40, "tree": "2" * 40}
        metric = self.source / "src/music/trace_metrics.zig"
        metric.parent.mkdir(parents=True)
        metric.write_text("pub const Metric = enum(u8) { " + ", ".join(METRICS) + " };\npub const descriptor_schema_version: u32 = 2;\n")
        test = self.source / "tests/sme/scheduler_test.zig"
        test.parent.mkdir(parents=True)
        test.write_text("\n".join('test "' + name + '" {}' for name in c.CASES.values()))
        coverage = self.source / "tools/sme_stress/metric_coverage.zig"
        coverage.parent.mkdir(parents=True)
        coverage.write_text("pub const schema_version: u32 = 4;\n")
        self.inventory = {
            "schema_version": 1, "metric_descriptor_schema": 2, "coverage_schema": 4, "overall_release": "blocked", "blockers": [{"id": key, "status": value, "detail": "9/16 fixed diagnostic remains failed" if key == "profiling_cost" else "synthetic required blocker"} for key, value in c.REQUIRED_BLOCKERS.items()],
            "fault_report_cases": [{"case_id": case, "path": "tests/sme/scheduler_test.zig", "name": name,
                "expected_case": "retained_and_drained" if case == "accepted_journal_retention" else "expected_degraded",
                "nominal_producer_status": "incomplete", "execution": "not_run"} for case, name in c.CASES.items()],
            "source_files": [descriptor(metric, self.source), descriptor(test, self.source), descriptor(coverage, self.source)],
            "metrics": [{"metric": name, "coverage_schema": 4, "overall": "blocked", "unit": "events", "identity_window": "synthetic not measured",
                "missing": ["actual execution"], "producer_sources": [{"path": "src/music/trace_metrics.zig"}],
                "fault_cases": [{"path": "tests/sme/scheduler_test.zig", "name": next(iter(c.CASES.values())),
                    "current_base_execution": "not_verified"}],
                "related_behavior_cases": [], "execution": {"current_base": "not_verified"}} for name in METRICS],
        }
        self.inventory_path = self.source / "inventory.json"
        self.inventory_path.write_text(json.dumps(self.inventory))
        self.runner = {"current_source_identity": self.identity, "source_unchanged": True, "checks": [{
            "target": "synthetic-selection", "mode": "Debug", "status": "passed", "exit_code": 0,
            "timeout": False, "output_limit": False, "output_incomplete": False, "child_reaped": True,
            "reader_joined": True, "custody_unknown": False, "termination_errors": [], "reader_errors": [],
            "summary": {"steps_passed": 6, "steps_total": 6}}]}
        self.runner_path = self.artifacts / "runner.json"
        self.runner_path.write_text(json.dumps(self.runner))
        self.raw_path = self.artifacts / "raw.log"
        self.raw_path.write_bytes(raw_bytes())
        self.exe_path = self.artifacts / "not-an-executable.fixture"
        self.exe_path.write_bytes(b"synthetic bytes; checker MUST NOT EXECUTE")
        self.binding = {"schema_version": 1, "source_identity": self.identity,
            "inventory": descriptor(self.inventory_path, self.source), "test_source": descriptor(test, self.source),
            "runner_report": descriptor(self.runner_path, self.artifacts), "raw_output": descriptor(self.raw_path, self.artifacts),
            "executable": descriptor(self.exe_path, self.artifacts), "target": "synthetic-selection", "mode": "Debug",
            "selection": [{"case_id": case, "test_name": name} for case, name in c.CASES.items()]}

    def check(self):
        return c.check_artifacts(self.source, self.artifacts, self.binding)

    def write_runner(self):
        self.runner_path.write_text(json.dumps(self.runner))
        self.binding["runner_report"] = descriptor(self.runner_path, self.artifacts)

    def write_raw(self, data):
        self.raw_path.write_bytes(data)
        self.binding["raw_output"] = descriptor(self.raw_path, self.artifacts)

    def test_matched_is_blocked_and_external_review_remains(self):
        result = self.check()
        self.assertEqual("matched", result["artifact_binding"])
        self.assertEqual("blocked", result["overall_release"])
        self.assertEqual("required", result["external_execution_review"])
        self.assertEqual("retained_runner_output_not_full_stream", result["capture_scope"])
        self.assertEqual(23, result["inventory"]["metric_count"])

    def test_missing_marker_is_not_suite_pass(self):
        self.write_raw(raw_bytes([report(case) for case in list(c.CASES)[:2]]))
        with self.assertRaisesRegex(c.InvalidEvidence, "missing_case"):
            self.check()

    def test_duplicate_marker_rejected(self):
        records = [report(case) for case in c.CASES]
        self.write_raw(raw_bytes(records + [records[0]]))
        with self.assertRaisesRegex(c.InvalidEvidence, "duplicate_case"):
            self.check()

    def test_partial_last_record_rejected(self):
        self.write_raw(raw_bytes().rstrip(b"\n"))
        with self.assertRaisesRegex(c.InvalidEvidence, "truncated_marker"):
            self.check()

    def test_duplicate_json_key_rejected(self):
        self.write_raw(raw_bytes().replace(b'"schema_version": 1', b'"schema_version": 1, "schema_version": 1', 1))
        with self.assertRaisesRegex(c.InvalidEvidence, "duplicate_json_key"):
            self.check()

    def test_huge_integer_and_nonfinite_json_are_typed_invalid(self):
        with self.assertRaisesRegex(c.InvalidEvidence, "integer_too_large"):
            c.decode_json(b'{"value":' + b"9" * 5000 + b"}")
        with self.assertRaisesRegex(c.InvalidEvidence, "nonfinite_json"):
            c.decode_json(b'{"value":NaN}')

    def test_wrong_case_and_nominal_claim_rejected(self):
        for field, value in (("case_id", "unknown"), ("nominal_qualification", "passed"), ("overall_release", "passed")):
            with self.subTest(field=field):
                records = [report(case) for case in c.CASES]
                records[0][field] = value
                self.write_raw(raw_bytes(records))
                with self.assertRaises(c.InvalidEvidence):
                    self.check()

    def test_mismatch_or_boolean_observation_rejected(self):
        for key, value in (("validated_receipts", 2047), ("refused", True)):
            with self.subTest(key=key):
                records = [report(case) for case in c.CASES]
                records[0]["evidence"]["retained_receipt_capacity"][key] = value
                self.write_raw(raw_bytes(records))
                with self.assertRaisesRegex(c.InvalidEvidence, "fact_mismatch"):
                    self.check()

    def test_cleanup_not_complete_rejected(self):
        records = [report(case) for case in c.CASES]
        records[2]["evidence"]["accepted_journal_retention"]["cleanup"]["snapshot_pins"] = 1
        self.write_raw(raw_bytes(records))
        with self.assertRaisesRegex(c.InvalidEvidence, "incomplete_cleanup"):
            self.check()

    def test_source_hash_change_rejected(self):
        path = self.source / "tests/sme/scheduler_test.zig"
        path.write_bytes(path.read_bytes().replace(b"test", b"TEST", 1))
        with self.assertRaisesRegex(c.InvalidEvidence, "file_hash_mismatch"):
            self.check()

    def test_raw_and_elf_hash_change_rejected(self):
        for key in ("raw_output", "executable"):
            with self.subTest(key=key):
                original = self.binding[key]["sha256"]
                self.binding[key]["sha256"] = "0" * 64
                with self.assertRaisesRegex(c.InvalidEvidence, "file_hash_mismatch"):
                    self.check()
                self.binding[key]["sha256"] = original

    def test_claimed_source_mismatch_rejected(self):
        self.runner["current_source_identity"] = {"commit": "3" * 40, "tree": "2" * 40}
        self.write_runner()
        with self.assertRaisesRegex(c.InvalidEvidence, "source_identity_mismatch"):
            self.check()

    def test_custody_and_output_flags_all_failclosed(self):
        row = self.runner["checks"][0]
        for field, bad in (("custody_unknown", True), ("output_incomplete", True), ("output_limit", True),
                           ("timeout", True), ("child_reaped", False), ("reader_joined", False),
                           ("termination_errors", ["failed"]), ("reader_errors", ["failed"])):
            with self.subTest(field=field):
                original = row[field]
                row[field] = bad
                self.write_runner()
                with self.assertRaises(c.InvalidEvidence):
                    self.check()
                row[field] = original

    def test_missing_blocker_and_metric_cannot_go_green(self):
        self.inventory["blockers"] = [row for row in self.inventory["blockers"] if row["id"] != "profiling_cost"]
        with self.assertRaisesRegex(c.InvalidEvidence, "missing_release_blocker"):
            c.check_inventory(self.source, self.inventory)
        self.inventory["blockers"] = [{"id": key, "status": value, "detail": "9/16 fixed diagnostic remains failed" if key == "profiling_cost" else "synthetic required blocker"} for key, value in c.REQUIRED_BLOCKERS.items()]
        self.inventory["metrics"].pop()
        with self.assertRaisesRegex(c.InvalidEvidence, "missing_metric"):
            c.check_inventory(self.source, self.inventory)

    def test_source_presence_never_upgrades_execution(self):
        self.inventory["metrics"][0]["execution"]["current_base"] = "passed"
        with self.assertRaisesRegex(c.InvalidEvidence, "unsupported_execution_claim"):
            c.check_inventory(self.source, self.inventory)

    def test_test_name_must_be_exact_unique(self):
        self.inventory["metrics"][0]["fault_cases"][0]["name"] = "invented testcase"
        with self.assertRaisesRegex(c.InvalidEvidence, "test_name_missing_or_ambiguous"):
            c.check_inventory(self.source, self.inventory)

    def test_path_traversal_and_symlink_escape_rejected(self):
        original = self.binding["executable"]["path"]
        self.binding["executable"]["path"] = "../outside"
        with self.assertRaisesRegex(c.InvalidEvidence, "path_escape"):
            self.check()
        outside = self.base / "outside"
        outside.write_bytes(self.exe_path.read_bytes())
        link = self.artifacts / "escaped"
        link.symlink_to(outside)
        self.binding["executable"]["path"] = "escaped"
        with self.assertRaisesRegex(c.InvalidEvidence, "path_escape"):
            self.check()
        self.binding["executable"]["path"] = original

    def test_nonascii_descriptor_is_typed_invalid_exit2(self):
        path = self.source / "src/music/trace_metrics.zig"
        path.write_bytes(path.read_bytes().replace(b"callback_duration", b"callback_\xffduration", 1))
        self.inventory["source_files"][0] = descriptor(path, self.source)
        self.inventory_path.write_text(json.dumps(self.inventory))
        self.binding["inventory"] = descriptor(self.inventory_path, self.source)
        binding_path = self.artifacts / "binding.json"
        binding_path.write_text(json.dumps(self.binding))
        args = ["--source-root", str(self.source), "--artifact-root", str(self.artifacts), "--binding", "binding.json"]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(2, c.main(args))
        result = json.loads(output.getvalue())
        self.assertEqual("invalid", result["artifact_binding"])
        self.assertEqual("metric_descriptor_unrecognized", result["reason"])

    def test_symlink_loop_is_typed_invalid_exit2(self):
        (self.artifacts / "loop").symlink_to("loop")
        args = ["--source-root", str(self.source), "--artifact-root", str(self.artifacts), "--binding", "loop"]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(2, c.main(args))
        result = json.loads(output.getvalue())
        self.assertEqual("invalid", result["artifact_binding"])
        # Python versions may expose pathlib's loop as RuntimeError or OSError.
        self.assertIn(result["reason"], ("path_resolution_failed", "OSError"))

    def test_default_exit_is_blocked_and_structure_only_exit0(self):
        binding_path = self.artifacts / "binding.json"
        binding_path.write_text(json.dumps(self.binding))
        args = ["--source-root", str(self.source), "--artifact-root", str(self.artifacts), "--binding", "binding.json"]
        for extra, status in (([], 1), (["--check-structure"], 0)):
            with self.subTest(extra=extra), contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(status, c.main(args + extra))
                self.assertEqual("blocked", json.loads(output.getvalue())["overall_release"])
        self.binding["raw_output"]["sha256"] = "0" * 64
        binding_path.write_text(json.dumps(self.binding))
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(2, c.main(args))
        self.assertEqual("invalid", json.loads(output.getvalue())["artifact_binding"])


if __name__ == "__main__":
    unittest.main()
