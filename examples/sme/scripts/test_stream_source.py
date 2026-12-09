#!/usr/bin/env python3
"""Source-contract tests only. These do not execute the Bugu runtime."""
import copy
import gzip
import hashlib
import json
from pathlib import Path
import unittest
import os
import tempfile
from unittest import mock
import verify_stream as verify
import verify_resident

ROOT = Path(__file__).resolve().parent
SCRIPT = json.loads((ROOT / "stream-v1.json").read_text())


class ScriptTests(unittest.TestCase):
    def reject(self, mutate):
        value = copy.deepcopy(SCRIPT)
        mutate(value)
        with self.assertRaises((ValueError, KeyError, TypeError)):
            verify.validate_script(value)

    def test_authored_state_sequence(self):
        project = verify.tomllib.loads((verify.EXAMPLE / "project.toml").read_text())
        verify.validate_script(SCRIPT, project)

    def test_unknown_action(self):
        self.reject(lambda s: s["actions"][1].update(operation="device"))

    def test_unknown_field(self):
        self.reject(lambda s: s.update(skip_admission=True))

    def test_frame_alignment(self):
        self.reject(lambda s: s["actions"][1].update(at_frame=65537))

    def test_request_sequence(self):
        self.reject(lambda s: s["actions"][1]["expected"].update(request_id=500))

    def test_capture_is_not_a_request_receipt(self):
        self.reject(lambda s: s["actions"][4]["expected"].update(request_id=5))

    def test_restore_requires_capture(self):
        self.reject(lambda s: s["actions"][4].update(operation="restore"))

    def test_total_bound(self):
        self.reject(lambda s: s.update(total_frames=3_000_064))

    def test_deadline_overlap(self):
        self.reject(lambda s: s["actions"][1].update(at_frame=4096))

    def test_wrong_profile(self):
        self.reject(lambda s: s.update(quantum_frames=32))

    def test_missing_initial_start(self):
        self.reject(lambda s: s["actions"][0].update(operation="set_state"))

    def test_frozen_resident_inventory(self):
        manifest_path = verify.EXAMPLE / "resident-source-package-v1.json"
        manifest = json.loads(manifest_path.read_text())
        root = verify.EXAMPLE.parent.parent
        total = manifest_path.stat().st_size
        for item in manifest["files"]:
            data = (root / item["path"]).read_bytes()
            self.assertEqual(len(data), item["bytes"])
            self.assertEqual(hashlib.sha256(data).hexdigest(), item["sha256"])
            total += len(data)
        self.assertEqual(total, manifest["package_bytes"])
        self.assertLessEqual(total, manifest["budget_bytes"])

    def test_existing_foundation_payload_unchanged(self):
        manifest = json.loads((verify.EXAMPLE / "package-manifest.json").read_text())
        root = verify.EXAMPLE.parent.parent
        for item in manifest["files"]:
            data = (root / item["path"]).read_bytes()
            self.assertEqual(len(data), item["bytes"])
            self.assertEqual(hashlib.sha256(data).hexdigest(), item["sha256"])
        self.assertTrue((verify.EXAMPLE / "markers").is_dir())
        self.assertFalse((verify.EXAMPLE / "markers").is_symlink())

    def test_schema_json_parses(self):
        for name in ("stream-script-schema-v1.json", "stream-report-schema-v2.json", "stream-artifacts-schema-v2.json"):
            self.assertEqual(json.loads((ROOT / name).read_text())["$schema"], "https://json-schema.org/draft/2020-12/schema")

    def test_resident_defaults_remain_separate(self):
        resident = json.loads((ROOT / "resident-v1.json").read_text())
        self.assertEqual(resident["control_block_frames"], 4096)
        verify_resident.validate_script(resident)
        with self.assertRaises(ValueError):
            verify.validate_script(resident)
        with self.assertRaises(ValueError):
            verify_resident.validate_script(SCRIPT)

    def test_eight_actions_and_cancel_then_restore(self):
        self.assertEqual(len(SCRIPT["actions"]), 8)
        cancelled, restored = SCRIPT["actions"][-2:]
        self.assertEqual((cancelled["operation"], cancelled["at_frame"], cancelled["deadline_frame"]), ("cancel_restore", 1900544, 1933312))
        self.assertEqual(cancelled["expected"], {"request_id": 6, "terminal": "rejected_cancelled", "committed_state": "explore"})
        self.assertEqual((restored["operation"], restored["at_frame"], restored["deadline_frame"]), ("restore", 1966080, 1998848))
        self.assertEqual(restored["expected"], {"request_id": 7, "terminal": "executed", "committed_state": "dialogue"})

    def test_cancel_requires_capture(self):
        self.reject(lambda s: s["actions"][0].update(operation="cancel_restore", state=None))

    def test_cancel_is_not_executed(self):
        self.reject(lambda s: s["actions"][-2]["expected"].update(terminal="executed"))

    def test_cancel_preserves_previous_state(self):
        self.reject(lambda s: s["actions"][-2]["expected"].update(committed_state="dialogue"))

    def test_restore_matches_captured_state(self):
        self.reject(lambda s: s["actions"][-1]["expected"].update(committed_state="explore"))

    def test_cancel_has_no_state_argument(self):
        self.reject(lambda s: s["actions"][-2].update(state="explore"))

    def test_stream_control_cadence(self):
        self.reject(lambda s: s.update(control_block_frames=4096))

    def test_boolean_is_not_integer(self):
        self.reject(lambda s: s.update(seed=True))

    def test_requested_state_matches_expectation(self):
        self.reject(lambda s: s["actions"][1]["expected"].update(committed_state="combat"))

    def test_new_report_fields_required(self):
        schema = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        required = {"full_streaming", "full_save_restore", "full_replay", "snapshot_profile", "snapshot_wire_version", "snapshot_semantic_profile_version", "snapshot_header", "restore_pcm", "provider_stream_count", "provider_counts", "provider_retained_bytes", "provider_destroyed", "provider_fail_open_call", "worker_pumps"}
        self.assertTrue(required <= set(schema["required"]))
        fields = schema["properties"]
        for flag in ("full_streaming", "full_save_restore", "full_replay", "full_task020_complete", "complete_replay_recording", "fresh_owner_replay_verified", "device_verified"):
            self.assertEqual(fields[flag], {"const": False})
        self.assertEqual(fields["snapshot_wire_version"], {"const": 1})
        self.assertEqual(fields["snapshot_semantic_profile_version"], {"const": 2})
        self.assertEqual(fields["expected"]["$ref"], "stream-script-schema-v1.json")

    def test_cancel_drain_schema_preserves_public_fields(self):
        schema = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        action = schema["properties"]["observed_actions"]["items"]
        for field in ("cancel_requested_render_frame", "drain_before_cancel", "drain_after_ack"):
            self.assertIn(field, action["required"])
        drain = action["properties"]["drain_before_cancel"]["anyOf"][0]
        self.assertTrue({"resident_state_transactions", "prepared_stream_windows", "provider_sources", "source_close_pending", "worker_active", "sample_leases", "control_drained"} <= set(drain["required"]))

    def test_nonfinite_schema_number(self):
        for value in (float("inf"), float("nan"), True):
            with self.assertRaises(ValueError):
                verify.check_schema(value, {"type": "number"})

    def final_facts(self):
        # Synthetic scalar validator input only, never runtime/bundle evidence.
        state = {"render_frame": SCRIPT["total_frames"], "state": "playing", "committed_state": verify.name_hash("dialogue"), "committed_segment": 23, "rendering_segment": 23, "transport_epoch": 7, "pending": False, "observation_complete": True, "diagnostics_complete": True, "replay_unsupported": False, "trace_inputs_dropped": 0, "trace_schedule_dropped": 0, "trace_counter_exhausted": False, "dropped_observations": 0, "stream_fault_count": 0}
        return {"final_validation_passed": True, "final_state": state, "observed_actions": [{"deadline_state": copy.deepcopy(state)}], "tail_pcm": {"begin_frame": SCRIPT["actions"][-1]["deadline_frame"], "end_frame": SCRIPT["total_frames"], "metrics": {"sample_count": 2 * (SCRIPT["total_frames"] - SCRIPT["actions"][-1]["deadline_frame"]), "finite": True, "peak": 0.2, "rms": 0.02, "non_silent": True, "clipped_samples": 0, "nonzero_samples": 1}}}

    def test_final_snapshot_health_rejections(self):
        verify.check_final_state(self.final_facts(), SCRIPT)
        for field, value in (("render_frame", SCRIPT["total_frames"] - 256), ("state", "stopped"), ("committed_state", 0), ("committed_segment", 0), ("rendering_segment", 24), ("transport_epoch", 8), ("pending", True), ("diagnostics_complete", False), ("trace_inputs_dropped", 1), ("trace_schedule_dropped", 1), ("trace_counter_exhausted", True), ("dropped_observations", 1), ("stream_fault_count", 1)):
            with self.subTest(field=field):
                report = self.final_facts()
                report["final_state"][field] = value
                with self.assertRaisesRegex(ValueError, "final state"):
                    verify.check_final_state(report, SCRIPT)

    def test_final_snapshot_and_validation_required(self):
        for field, value in (("final_state", None), ("tail_pcm", None), ("final_validation_passed", False)):
            with self.subTest(field=field):
                report = self.final_facts()
                report[field] = value
                with self.assertRaises(ValueError):
                    verify.check_final_state(report, SCRIPT)

    def test_tail_frame_and_metrics_rejections(self):
        for field, value in (("sample_count", 1), ("finite", False), ("clipped_samples", 1), ("non_silent", False)):
            with self.subTest(field=field):
                report = self.final_facts()
                report["tail_pcm"]["metrics"][field] = value
                with self.assertRaisesRegex(ValueError, "tail PCM"):
                    verify.check_final_state(report, SCRIPT)
        for field in ("begin_frame", "end_frame"):
            report = self.final_facts()
            report["tail_pcm"][field] -= 256
            with self.assertRaisesRegex(ValueError, "tail PCM frame binding"):
                verify.check_final_state(report, SCRIPT)

    def test_success_schema_requires_final_observation(self):
        schema = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        self.assertTrue({"tail_pcm", "final_validation_passed", "final_state"} <= set(schema["required"]))
        guard = schema["allOf"][-1]
        for field in ("final_state", "tail_pcm"):
            report = {"stream_execution_passed": True, "final_validation_passed": True, "final_state": {}, "tail_pcm": {}}
            report[field] = None
            with self.assertRaises(ValueError):
                verify.check_schema(report, guard)

    def test_regular_reader_rejects_fifo_without_read(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            os.mkfifo(root / "pipe")
            with verify.bundle_directory(root) as fd, mock.patch.object(verify.os, "read", side_effect=AssertionError("must reject before reading")):
                with self.assertRaisesRegex(ValueError, "regular"):
                    verify.read_regular_at(fd, "pipe", 8)

    def test_regular_reader_rejects_oversize_before_read(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "large").write_bytes(b"012345678")
            with verify.bundle_directory(root) as fd, mock.patch.object(verify.os, "read", side_effect=AssertionError("must reject before reading")):
                with self.assertRaisesRegex(ValueError, "byte limit"):
                    verify.read_regular_at(fd, "large", 8)

    def test_bundle_parent_symlink_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "real").mkdir()
            (root / "real" / "child").mkdir()
            (root / "alias").symlink_to(root / "real", target_is_directory=True)
            with self.assertRaises(OSError):
                with verify.bundle_directory(root / "alias" / "child"):
                    self.fail("followed parent symlink")

    def test_regular_reader_rejects_symlink_and_directory(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "file").write_bytes(b"ok")
            (root / "link").symlink_to(root / "file")
            (root / "directory").mkdir()
            with verify.bundle_directory(root) as fd:
                self.assertEqual(verify.read_regular_at(fd, "file", 8), b"ok")
                for name in ("link", "directory"):
                    with self.subTest(name=name), self.assertRaises((ValueError, OSError)):
                        verify.read_regular_at(fd, name, 8)

    def test_complete_memory_schema_requires_native_ledger(self):
        document = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        schema = document["properties"]["runtime_memory_after_load"]["anyOf"][0]
        fields = schema["properties"]
        ledger = {key: 1 if key == "version" else False if field.get("type") == "boolean" else 0 for key, field in fields.items()}
        verify.check_schema(ledger, schema, root=document)
        for key in ("stream_service_bytes", "stream_native_bytes", "owner_storage_bytes"):
            changed = dict(ledger)
            del changed[key]
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify.check_schema(changed, schema, root=document)
        for value in (-1, True, "1"):
            changed = dict(ledger)
            changed["stream_native_bytes"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                verify.check_schema(changed, schema, root=document)

    def test_schedule_subset_needs_every_terminal_phase(self):
        # Synthetic scalar schedule guard only; not a produced runtime trace.
        def event(phase, kind):
            return dict(context=1, command_id=1, kind=kind, request_id=0, plan_id=phase, phase_id=1, transport_epoch=1, asset_generation=20, planned_frame=phase * 256, executed_frame=phase * 256, observed_render_frame=phase * 256, effective_frame=phase * 256, target_segment=0, result="success", reason="none")
        terminals = [dict(event="terminal", terminal="executed", phase=dict(context=1, asset_generation=20, transport_epoch=1, plan_id=i, phase_id=1, effective_frame=i * 256)) for i in (1, 2)]
        report = dict(observed_schedule=[event(1, "planned"), event(1, "executed")], observed_receipts=terminals, stream_execution_passed=True, successful_terminal_phases=2, terminal_phases_with_executed_events=2, terminal_phases_with_paired_events=2, planned_execution_pairs=1, schedule_frame_mismatches=0, schedule_duplicate_identities=0, observed_planned_commands=1, observed_executed_commands=1, executed_command_frame_mismatches=0, schedule_coverage_complete=True, schedule_coverage="paired_events_complete", all_requested_gates_verified=True, result="passed")
        with self.assertRaisesRegex(ValueError, "schedule summary disagrees"):
            verify.check_schedule(report)
        report.update(terminal_phases_with_executed_events=1, terminal_phases_with_paired_events=1, schedule_coverage_complete=False, schedule_coverage="paired_events_incomplete", all_requested_gates_verified=False, result="partial")
        self.assertFalse(verify.check_schedule(report)["schedule_coverage_complete"])

    def test_memory_peak_and_pcm_capacity_use_observed_ledger(self):
        document = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        schema = document["properties"]["runtime_memory_after_load"]["anyOf"][0]
        ledger = {key: 1 if key == "version" else False if field.get("type") == "boolean" else 0 for key, field in schema["properties"].items()}
        ledger.update(owner_storage_bytes=10, stream_service_bytes=100, stream_native_bytes=7)
        frames = [0] + [a["at_frame"] for a in SCRIPT["actions"]] + [SCRIPT["total_frames"]]
        pcm_bytes = SCRIPT["total_frames"] * 8
        report = dict(runtime_memory_after_load=ledger, runtime_memory_observations=[dict(render_frame=f, usage=dict(ledger)) for f in frames], runtime_peak_observed_retained_bytes=117, host_allocator_reservation_bytes=268435456, host_allocator_consumed_at_report_bytes=pcm_bytes + 4096, caller_pcm_capacity_bytes=pcm_bytes)
        verify.check_memory(report, SCRIPT)
        for field, value in (("runtime_peak_observed_retained_bytes", 116), ("caller_pcm_capacity_bytes", pcm_bytes - 8)):
            changed = copy.deepcopy(report)
            changed[field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                verify.check_memory(changed, SCRIPT)

    def test_truncated_snapshot_rejected(self):
        with self.assertRaisesRegex(ValueError, "snapshot byte bound"):
            verify.decode_snapshot_header(b"not a runtime snapshot")

    def test_legacy_incomplete_is_separate_from_diagnostics(self):
        report = self.final_facts()
        report["final_state"].update(observation_complete=False, replay_unsupported=True)
        verify.check_final_state(report, SCRIPT)  # Scalar guard only, no bundle.
        report["final_state"]["diagnostics_complete"] = False
        with self.assertRaisesRegex(ValueError, "final state health"):
            verify.check_final_state(report, SCRIPT)

    def test_trace_schema_is_versioned_and_bounded(self):
        schema = json.loads((ROOT / "stream-report-schema-v2.json").read_text())
        self.assertEqual(schema["properties"]["schema"]["const"], "bugu.sme.stream-report/v2")
        trace = schema["properties"]["trace"]
        self.assertIn("trace", schema["required"])
        self.assertEqual(set(trace["required"]), set("input_records schedule_records drain_calls max_input_batch max_schedule_batch copy_buffer_bytes serialized_bytes inputs_dropped schedule_dropped counter_exhausted input_record_bytes schedule_record_bytes buffer_capacity_bytes compressed_bytes compressor_bytes compressor_history_bytes serialization_scratch_bytes".split()))
        self.assertEqual(trace["properties"]["serialized_bytes"]["maximum"], 48 * 1024 * 1024)
        for key in ("max_input_batch", "max_schedule_batch"):
            with self.assertRaises(ValueError):
                verify.check_schema(4097, trace["properties"][key])
        state = schema["properties"]["final_state"]["anyOf"][0]
        self.assertTrue(set("diagnostics_complete replay_unsupported trace_inputs_dropped trace_schedule_dropped trace_counter_exhausted observation_complete".split()) <= set(state["required"]))

    def test_shared_schema_reference_keeps_validation(self):
        schema = {"type": "object", "properties": {"a": {"type": "integer", "minimum": 1}, "b": {"$ref": "#/properties/a"}}}
        verify.check_schema({"a": 1, "b": 2}, schema)
        for value in (0, True, "2"):
            with self.assertRaises(ValueError):
                verify.check_schema({"a": 1, "b": value}, schema)

    def typed_value(self, kind):
        # Source-only type fixtures, deliberately not runtime/resource evidence.
        if kind.startswith("?"): return None
        if kind == "hash": return [0] * 32
        if kind == "bool": return False
        if kind == "void": return {}
        if verify.re.fullmatch(r"[ui][0-9]+", kind): return 0
        description = verify.TRACE_TYPES[kind]
        if description.startswith("!"): return description[1:].split()[0]
        fields = [(x.split(":", 1) + ["u64"])[:2] for x in description.lstrip("|").split()]
        if description.startswith("|"): fields = fields[:1]
        return {k: self.typed_value(t) for k, t in fields}

    def test_recursive_public_types_reject_null(self):
        for kind in verify.TRACE_TYPES:
            with self.subTest(kind=kind):
                verify.check_trace_value(self.typed_value(kind), kind)
                with self.assertRaises(ValueError): verify.check_trace_value(None, kind)

    def test_recursive_payload_scalar_mutations(self):
        for kind, path, bad in (("Worker", ["job"], "string"), ("Worker", ["channel_count"], 65536), ("Worker", ["operation"], "unknown"), ("RObservation", ["facts"], None), ("RObservation", ["expected", "ready"], 0), ("LLifecycle", ["payload", "initialize", "profile_hash"], [0] * 31)):
            value = self.typed_value(kind)
            target = value
            for key in path[:-1]: target = target[key]
            target[path[-1]] = bad
            with self.subTest(kind=kind, path=path), self.assertRaises(ValueError):
                verify.check_trace_value(value, kind)

    def test_hash_representation_and_integer_widths(self):
        for value in ([0] * 32, "a" * 32, "é" * 16): verify.check_trace_value(value, "hash")
        for value in ([True] * 32, [256] * 32, [0] * 31, "é" * 32, "\ud800" * 32, None):
            with self.subTest(value=repr(value)), self.assertRaises(ValueError): verify.check_trace_value(value, "hash")
        for kind in ("u8", "u16", "u32", "u64", "i16", "i32", "i64"):
            bits = int(kind[1:]); low = -(1 << (bits - 1)) if kind[0] == "i" else 0; high = (1 << bits) + low
            for value in (low, high - 1): verify.check_trace_value(value, kind)
            for value in (low - 1, high, True, 1.0, "1"):
                with self.subTest(kind=kind, value=value), self.assertRaises(ValueError): verify.check_trace_value(value, kind)

    def test_bounded_gzip_member(self):
        logical = b"{}\n" * 50000
        member = gzip.compress(logical, mtime=0)
        self.assertEqual(verify.decode_trace(member), logical)
        for bad in (member[:-1], member + b"x", member + gzip.compress(b"", mtime=0), member[:-8] + bytes([member[-8] ^ 1]) + member[-7:]):
            with self.assertRaises(ValueError): verify.decode_trace(bad)

    def test_gzip_logical_and_line_bombs(self):
        for logical, pattern in ((b"{}\n" * (verify.MAX_TRACE_LOGICAL // 3 + 1), "logical byte bound"), (b"x" * verify.MAX_TRACE_LINE + b"\n", "logical line bound")):
            with self.assertRaisesRegex(ValueError, pattern):
                verify.decode_trace(gzip.compress(logical, mtime=0))

    def trace_prefix(self):
        # Deliberately insufficient scalar rows for parser rejection tests.
        # This is never a bundle, a successful run, or runtime evidence.
        return [{"schema": "bugu.sme.retained-trace/v1"},
                dict(kind="batch", input_begin=0, input_count=2, schedule_begin=0, schedule_count=0),
                *[dict(kind="input", ordinal=i, record=dict(position=dict(accepted_control_frame=i, control_tick=i, input_order=0), payload={"runtime_step": self.typed_value("RuntimeStep")})) for i in range(2)]]

    def reject_trace_prefix(self, rows, pattern):
        data = b"\n".join(json.dumps(row, separators=(",", ":")).encode() for row in rows) + b"\n"
        with self.assertRaisesRegex(ValueError, pattern):
            verify.check_retained_trace(data, {})

    def test_short_trace_cannot_claim_success(self):
        self.reject_trace_prefix(self.trace_prefix(), "exceed original retained input capacity")

    def test_trace_prefix_missing_batch(self):
        rows = self.trace_prefix()
        del rows[1]
        self.reject_trace_prefix(rows, "batch header required")

    def test_trace_prefix_duplicate_ordinal(self):
        rows = self.trace_prefix()
        rows[3]["ordinal"] = 0
        self.reject_trace_prefix(rows, "ordinal continuity")

    def test_trace_prefix_reversed_input(self):
        rows = self.trace_prefix()
        rows[2]["record"], rows[3]["record"] = rows[3]["record"], rows[2]["record"]
        self.reject_trace_prefix(rows, "input canonical order")

    def test_trace_prefix_batch_overflow(self):
        rows = self.trace_prefix()
        rows[1]["input_count"] = 4097
        self.reject_trace_prefix(rows, "batch continuity/capacity")

    def test_trace_prefix_malformed_public_record(self):
        rows = self.trace_prefix()
        del rows[2]["record"]["position"]
        self.reject_trace_prefix(rows, "input public shape")

    def test_trace_prefix_missing_row(self):
        self.reject_trace_prefix(self.trace_prefix()[:-1], "truncated batch")


if __name__ == "__main__":
    unittest.main()
