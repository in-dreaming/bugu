#!/usr/bin/env python3
"""Negative integrity fixtures derived from a real successful stream bundle.

Only test copies are mutated. Rehashed tampering must still fail semantic checks.
This does not produce runtime evidence or replace any Bugu execution.
"""
import argparse
import array
import copy
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
import wave

import verify_stream as verify

BASE = None


class BundleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="sme-stream-negative-")
        self.root = Path(self.temporary.name) / "copy"
        shutil.copytree(BASE, self.root)
        self.report = json.loads((self.root / "report.json").read_text())
        self.manifest = json.loads((self.root / "artifacts.json").read_text())

    def tearDown(self):
        self.temporary.cleanup()

    def rehash(self):
        # Update every affected declared hash, so these tests are not merely
        # checking the easy outer checksum failure.
        for item in self.report["artifacts"]:
            data = (self.root / item["name"]).read_bytes()
            item.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        (self.root / "report.json").write_text(json.dumps(self.report, indent=2) + "\n")
        for item in self.manifest["files"]:
            data = (self.root / item["name"]).read_bytes()
            item.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        self.manifest["listed_bytes"] = sum(item["bytes"] for item in self.manifest["files"])
        (self.root / "artifacts.json").write_text(json.dumps(self.manifest, indent=2) + "\n")

    def reject(self, pattern):
        self.rehash()
        with self.assertRaisesRegex((ValueError, KeyError, TypeError), pattern):
            verify.verify_bundle(self.root)

    def action(self, operation):
        index = next(i for i, a in enumerate(self.report["expected"]["actions"]) if a["operation"] == operation)
        return self.report["observed_actions"][index]

    def terminal(self, operation):
        ticket = self.action(operation)["ticket"]
        return next(r for r in self.report["observed_receipts"] if r["ticket"] == ticket and r["event"] == "terminal")

    def mutate_snapshot(self, offset, value):
        saved = bytearray((self.root / "stream-state.bin").read_bytes())
        saved[offset] = value
        # Bypass both the public envelope checksum and bundle artifact hashes.
        # The decoder still must reject semantic/header disagreement.
        saved[-32:] = hashlib.sha256(saved[:-32]).digest()
        (self.root / "stream-state.bin").write_bytes(saved)
        for action in self.report["observed_actions"]:
            if action["snapshot_sha256"] is not None:
                action["snapshot_sha256"] = hashlib.sha256(saved).hexdigest()

    @staticmethod
    def wav_metrics(samples):
        return {"sample_count": len(samples), "finite": True,
                "peak": max(abs(v) for v in samples) / 32767,
                "rms": (sum(v * v for v in samples) / len(samples)) ** 0.5 / 32767,
                "clipped_samples": sum(abs(v) >= 32767 for v in samples),
                "nonzero_samples": sum(v != 0 for v in samples),
                "non_silent": any(samples)}

    def mutate_capture_pcm(self, transform):
        with wave.open(str(self.root / "output.wav"), "rb") as wav:
            parameters = wav.getparams()
            samples = array.array("h", wav.readframes(wav.getnframes()))
        if sys.byteorder != "little":
            samples.byteswap()
        action = next(a for a in self.report["observed_actions"] if a["capture_ticket"] is not None)
        end = action["deadline_state"]["render_frame"]
        begin = action["post_terminal_frame"]
        samples[begin * 2:end * 2] = array.array("h", (transform(v) for v in samples[begin * 2:end * 2]))
        # Keep whole-file reported metrics consistent with the tampered PCM.
        # Per-action float metrics deliberately retain the original assertion.
        self.report["metrics"].update(
            peak=max(abs(v) for v in samples) / 32767,
            rms=(sum(v * v for v in samples) / len(samples)) ** 0.5 / 32767,
            nonzero_samples=sum(v != 0 for v in samples),
        )
        if sys.byteorder != "little":
            samples.byteswap()
        with wave.open(str(self.root / "output.wav"), "wb") as wav:
            wav.setparams(parameters)
            wav.writeframes(samples.tobytes())

    def mutate_tail_pcm(self, transform):
        with wave.open(str(self.root / "output.wav"), "rb") as wav:
            parameters = wav.getparams()
            samples = array.array("h", wav.readframes(wav.getnframes()))
        if sys.byteorder != "little":
            samples.byteswap()
        tail = self.report["tail_pcm"]
        begin, end = tail["begin_frame"] * 2, tail["end_frame"] * 2
        samples[begin:end] = array.array("h", (transform(v) for v in samples[begin:end]))
        # Update the whole-file summary and all outer hashes. Only independent
        # tail measurement can reject silence hidden behind earlier music.
        self.report["metrics"] = self.wav_metrics(samples)
        if sys.byteorder != "little":
            samples.byteswap()
        with wave.open(str(self.root / "output.wav"), "wb") as wav:
            wav.setparams(parameters)
            wav.writeframes(samples.tobytes())

    def test_null_final_state(self):
        self.report["final_state"] = None
        self.reject("final_state")

    def test_final_validation_not_passed(self):
        self.report["final_validation_passed"] = False
        self.reject("final_validation_passed")

    def test_final_stream_fault(self):
        self.report["final_state"]["stream_fault_count"] = 1
        self.reject("final state health")

    def test_final_dropped_observation(self):
        self.report["final_state"]["dropped_observations"] = 1
        self.reject("final state health")

    def test_final_incomplete_observation(self):
        self.report["final_state"]["diagnostics_complete"] = False
        self.reject("final state health")

    def test_final_pending_state(self):
        self.report["final_state"]["pending"] = True
        self.reject("final state health")

    def test_final_stale_render_frame(self):
        self.report["final_state"]["render_frame"] -= 256
        self.reject("final state frame/state")

    def test_final_wrong_state(self):
        self.report["final_state"]["committed_state"] = verify.name_hash("explore")
        self.reject("final state frame/state")

    def test_final_changed_segment(self):
        self.report["final_state"]["rendering_segment"] += 1
        self.reject("final state segment/epoch")

    def test_final_changed_epoch(self):
        self.report["final_state"]["transport_epoch"] += 1
        self.reject("final state segment/epoch")

    def test_missing_tail_measurement(self):
        self.report["tail_pcm"] = None
        self.reject("tail_pcm")

    def test_tail_interval_cannot_skip_beginning(self):
        self.report["tail_pcm"]["begin_frame"] += 256
        self.report["tail_pcm"]["metrics"]["sample_count"] -= 512
        self.reject("tail PCM frame binding")

    def test_silent_tail_despite_audible_whole_wav(self):
        self.mutate_tail_pcm(lambda _: 0)
        self.reject("tail WAV: silent/clipped WAV")

    def test_tail_metrics_disagree_after_rehash(self):
        self.mutate_tail_pcm(lambda v: int(v / 2))
        self.reject("tail WAV: float/WAV quantization mismatch")

    def test_missing_whole_phase_pair_cannot_claim_full_coverage(self):
        # Build a tampered paired subset, then delete every row for one genuine
        # successful terminal. Outer hashes and subset counts are consistent.
        phase = self.terminal("start")["phase"]
        keys = ("context", "asset_generation", "transport_epoch", "plan_id", "phase_id")
        remaining = [copy.deepcopy(r) for r in self.report["observed_schedule"] if r["kind"] == "executed" and not all(r[k] == phase[k] for k in keys)]
        self.assertTrue(remaining)
        planned = [dict(row, kind="planned") for row in remaining]
        self.report["observed_schedule"] = planned + remaining
        count = len(remaining)
        self.report.update(observed_planned_commands=count, observed_executed_commands=count, planned_execution_pairs=count, schedule_duplicate_identities=0, schedule_frame_mismatches=0, executed_command_frame_mismatches=0, schedule_coverage_complete=True, schedule_coverage="paired_events_complete", all_requested_gates_verified=True, result="passed")
        self.manifest.update(all_requested_gates_verified=True, result="passed")
        self.reject("schedule summary disagrees")

    def test_null_memory_ledger(self):
        self.report["runtime_memory_after_load"] = None
        self.reject("runtime_memory_after_load")

    def test_empty_memory_ledger(self):
        self.report["runtime_memory_after_load"] = {}
        self.reject("runtime_memory_after_load")

    def test_missing_native_memory_field(self):
        del self.report["runtime_memory_after_load"]["stream_native_bytes"]
        self.reject("runtime_memory_after_load")

    def test_missing_service_memory_field(self):
        del self.report["runtime_memory_after_load"]["stream_service_bytes"]
        self.reject("runtime_memory_after_load")

    def test_changed_memory_peak(self):
        self.report["runtime_peak_observed_retained_bytes"] += 1
        self.reject("retained memory peak")

    def test_missing_memory_observation(self):
        self.report["runtime_memory_observations"].pop()
        self.reject("memory observation completeness")

    def test_wrong_pcm_capacity(self):
        self.report["caller_pcm_capacity_bytes"] -= 8
        self.reject("caller PCM capacity")

    def test_unobserved_worker_memory(self):
        self.report["runtime_memory_observations"][-1]["usage"]["worker_allocations_unobserved"] = True
        self.reject("memory ledger admission")

    def test_manifest_symlink_rejected(self):
        source = self.root / "artifacts.json"
        target = Path(self.temporary.name) / "external-manifest"
        source.rename(target)
        source.symlink_to(target)
        with self.assertRaises(OSError):
            verify.verify_bundle(self.root)

    def test_parent_symlink_rejected(self):
        parent = Path(self.temporary.name)
        alias = parent / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        child = self.root / "child"
        child.mkdir()
        with self.assertRaises(OSError):
            verify.verify_bundle(alias / "child")

    def test_manifest_fifo_rejected(self):
        path = self.root / "artifacts.json"
        path.unlink()
        os.mkfifo(path)
        with self.assertRaisesRegex(ValueError, "regular"):
            verify.verify_bundle(self.root)

    def test_snapshot_fifo_rejected(self):
        path = self.root / "stream-state.bin"
        path.unlink()
        os.mkfifo(path)
        with self.assertRaisesRegex(ValueError, "regular"):
            verify.verify_bundle(self.root)

    def test_oversized_manifest_rejected(self):
        (self.root / "artifacts.json").write_bytes(b" " * 8193)
        with self.assertRaisesRegex(ValueError, "byte limit"):
            verify.verify_bundle(self.root)

    def test_declared_bundle_overflow_rejected_before_read(self):
        self.manifest["files"][0]["bytes"] = verify.MAX_OUTPUT + 1
        self.manifest["listed_bytes"] = sum(r["bytes"] for r in self.manifest["files"])
        (self.root / "artifacts.json").write_text(json.dumps(self.manifest))
        with self.assertRaisesRegex(ValueError, "output budget|schema numeric range"):
            verify.verify_bundle(self.root)

    def test_unmodified_real_bundle(self):
        result = verify.verify_bundle(self.root)
        self.assertEqual(result["frames"], self.report["rendered_frames"])

    def test_false_executed_interval_start(self):
        action = self.report["observed_actions"][0]
        action["post_terminal_frame"] += 256
        action["post_terminal_metrics"]["sample_count"] -= 512
        self.reject("PCM interval is not executed phase frame")

    def test_false_capture_interval_start(self):
        action = next(a for a in self.report["observed_actions"] if a["capture_ticket"] is not None)
        action["post_terminal_frame"] += 256
        action["post_terminal_metrics"]["sample_count"] -= 512
        self.reject("PCM interval is not capture frame")

    def test_silent_interval_despite_non_silent_whole_wav(self):
        self.mutate_capture_pcm(lambda _: 0)
        self.reject("action .* silent/clipped WAV")

    def test_interval_metrics_disagree_after_rehash(self):
        self.mutate_capture_pcm(lambda v: int(v / 2))
        self.reject("action .* float/WAV quantization mismatch")

    def test_summary_pair_count_is_not_trusted(self):
        self.report["planned_execution_pairs"] += 1
        self.reject("schedule summary disagrees")

    def test_summary_command_count_is_not_trusted(self):
        self.report["observed_executed_commands"] += 1
        self.reject("schedule summary disagrees")

    def test_changed_executed_frame_is_detected(self):
        next(r for r in self.report["observed_schedule"] if r["kind"] == "executed")["executed_frame"] += 1
        self.reject("schedule summary disagrees")

    def test_changed_planned_event_pair_is_detected(self):
        planned = copy.deepcopy(next(r for r in self.report["observed_schedule"] if r["kind"] == "executed"))
        planned.update(kind="planned", planned_frame=planned["planned_frame"] + 1)
        self.report["observed_schedule"].append(planned)
        self.reject("schedule summary disagrees")

    def test_duplicate_event_cannot_claim_complete_coverage(self):
        rows = [copy.deepcopy(r) for r in self.report["observed_schedule"] if r["kind"] == "executed"]
        a, b = rows[:2]
        planned_a, planned_b = copy.deepcopy(a), copy.deepcopy(b)
        planned_a["kind"] = planned_b["kind"] = "planned"
        self.report["observed_schedule"] = [planned_a, planned_b, a, copy.deepcopy(a)]
        self.report.update(observed_planned_commands=2, observed_executed_commands=2,
                           planned_execution_pairs=2, schedule_frame_mismatches=0,
                           executed_command_frame_mismatches=0, schedule_duplicate_identities=1,
                           schedule_coverage_complete=True, schedule_coverage="paired_events_complete",
                           all_requested_gates_verified=True, result="passed")
        self.manifest.update(all_requested_gates_verified=True, result="passed")
        self.reject("duplicate schedule identity")

    def test_missing_schedule_array_is_rejected(self):
        del self.report["observed_schedule"]
        self.reject("observed_schedule")

    def test_provider_fault_injection_cannot_claim_success(self):
        self.report["provider_fail_open_call"] = 2
        self.reject("fault-injected report")

    def test_provider_live_source_leak(self):
        self.report["provider_counts"]["live"] = 1
        self.reject("provider source cleanup")

    def test_provider_close_balance(self):
        self.report["provider_counts"]["closed"] -= 1
        self.reject("provider source cleanup")

    def test_provider_not_destroyed(self):
        self.report["provider_destroyed"] = False
        self.reject("provider cleanup/Worker evidence")

    def test_provider_source_count(self):
        self.report["provider_stream_count"] = 15
        self.reject("provider stream/memory evidence")

    def test_no_worker_pumps(self):
        self.report["worker_pumps"] = 0
        self.reject("provider cleanup/Worker evidence")

    def test_no_full_streaming_claim(self):
        self.report["full_streaming"] = True
        self.reject("full_streaming")

    def test_no_full_save_restore_claim(self):
        self.report["full_save_restore"] = True
        self.reject("full_save_restore")

    def test_no_full_replay_claim(self):
        self.report["full_replay"] = True
        self.reject("full_replay")

    def test_missing_snapshot_profile_field(self):
        del self.report["snapshot_semantic_profile_version"]
        self.reject("snapshot_semantic_profile_version")

    def test_snapshot_header_must_match_bytes(self):
        self.report["snapshot_header"]["cursor"] += 1
        self.reject("snapshot header differs")

    def test_snapshot_capture_frame_must_match_action(self):
        self.action("capture")["capture_frame"] += 256
        self.reject("snapshot capture frame binding")

    def test_rehashed_snapshot_cursor_tampering(self):
        saved = (self.root / "stream-state.bin").read_bytes()
        self.mutate_snapshot(112, saved[112] ^ 1)
        self.reject("snapshot header differs")

    def test_rehashed_snapshot_resident_profile_rejected(self):
        self.mutate_snapshot(10, 1)
        self.reject("snapshot wire/semantic profile")

    def test_snapshot_internal_checksum(self):
        saved = bytearray((self.root / "stream-state.bin").read_bytes())
        saved[-1] ^= 1
        (self.root / "stream-state.bin").write_bytes(saved)
        for action in self.report["observed_actions"]:
            if action["snapshot_sha256"] is not None:
                action["snapshot_sha256"] = hashlib.sha256(saved).hexdigest()
        self.reject("snapshot envelope checksum")

    def test_cancel_pcm_starts_at_collected_terminal(self):
        action = self.action("cancel_restore")
        action["post_terminal_frame"] += 256
        action["post_terminal_metrics"]["sample_count"] -= 512
        self.reject("PCM interval is not cancellation collected frame")

    def test_cancel_cannot_fabricate_install_phase(self):
        phase = copy.deepcopy(self.action("restore")["restore_phase"])
        self.action("cancel_restore")["restore_phase"] = phase
        self.terminal("cancel_restore")["phase"] = phase
        self.reject("cancelled restore fabricated phase")

    def test_cancel_requires_rejected_cancelled_receipt(self):
        self.terminal("cancel_restore")["failure"] = "source_unavailable"
        self.action("cancel_restore")["failure"] = "source_unavailable"
        self.reject("cancellation terminal/failure")

    def test_cancel_requires_real_preparation(self):
        self.action("cancel_restore")["drain_before_cancel"]["prepared_stream_windows"] = 4
        self.reject("cancellation lacks prepared transaction")

    def test_cancel_request_frame_binding(self):
        self.action("cancel_restore")["cancel_requested_render_frame"] = 0
        self.reject("cancellation request frame binding")

    def test_cancel_acknowledges_transaction(self):
        self.action("cancel_restore")["drain_after_ack"]["resident_state_transactions"] = 1
        self.reject("restore acknowledgement ownership")

    def test_restore_acknowledges_transaction(self):
        self.action("restore")["drain_after_ack"]["resident_state_transactions"] = 1
        self.reject("restore acknowledgement ownership")

    def test_restore_keeps_four_active_windows(self):
        self.action("restore")["drain_after_ack"]["prepared_stream_windows"] = 8
        self.reject("restore acknowledgement ownership")

    def test_restore_comparison_frame_binding(self):
        self.report["restore_pcm"]["restored_frame"] += 256
        self.reject("restore PCM frame binding")

    def test_restore_comparison_requires_reported_pass(self):
        self.report["restore_pcm"]["passed"] = False
        self.reject("restore PCM contract")

    def test_restore_float_error_is_bounded(self):
        self.report["restore_pcm"]["max_abs_error"] = 0.01
        self.reject("restore float PCM error")

    def test_restore_pcm_tampering_with_recomputed_metrics(self):
        with wave.open(str(self.root / "output.wav"), "rb") as wav:
            parameters = wav.getparams()
            samples = array.array("h", wav.readframes(wav.getnframes()))
        if sys.byteorder != "little":
            samples.byteswap()
        action = self.action("restore")
        begin = action["post_terminal_frame"]
        for index in range(begin * 2, (begin + 256) * 2):
            samples[index] += 50 if samples[index] < 32000 else -50
        self.report["metrics"] = self.wav_metrics(samples)
        end = action["deadline_state"]["render_frame"]
        action["post_terminal_metrics"] = self.wav_metrics(samples[begin * 2:end * 2])
        if sys.byteorder != "little":
            samples.byteswap()
        with wave.open(str(self.root / "output.wav"), "wb") as wav:
            wav.setparams(parameters)
            wav.writeframes(samples.tobytes())
        self.reject("restore WAV PCM difference")

    def trace_rows(self):
        return [json.loads(line) for line in verify.decode_trace((self.root / "trace.jsonl.gz").read_bytes()).splitlines()]

    def write_trace(self, rows):
        data = b"\n".join(json.dumps(row, separators=(",", ":")).encode() for row in rows) + b"\n"
        compressed = gzip.compress(data, mtime=0)
        (self.root / "trace.jsonl.gz").write_bytes(compressed)
        self.report["trace"]["compressed_bytes"] = len(compressed)
        self.report["trace"]["serialized_bytes"] = len(data)

    def test_rehashed_trace_missing_row(self):
        rows = self.trace_rows()
        del rows[next(i for i, r in enumerate(rows) if r.get("kind") == "input")]
        self.write_trace(rows)
        self.reject("trace row kind/ordinal continuity")

    def test_rehashed_trace_duplicate_ordinal(self):
        rows = self.trace_rows()
        next(r for r in rows if r.get("kind") == "input" and r["ordinal"] == 1)["ordinal"] = 0
        self.write_trace(rows)
        self.reject("trace row kind/ordinal continuity")

    def test_rehashed_trace_missing_batch(self):
        rows = self.trace_rows()
        del rows[next(i for i, r in enumerate(rows) if r.get("kind") == "batch")]
        self.write_trace(rows)
        self.reject("trace batch header required")

    def test_rehashed_trace_reversed_events(self):
        rows = self.trace_rows()
        events = [r for r in rows if r.get("kind") == "schedule" and r["record"].get("event", {}).get("kind") in {"planned", "executed", "rejected"}]
        self.assertGreaterEqual(len(events), 2)
        events[0]["record"], events[1]["record"] = events[1]["record"], events[0]["record"]
        self.write_trace(rows)
        self.reject("trace event projection/order")

    def test_rehashed_trace_reversed_inputs(self):
        rows = self.trace_rows()
        inputs = [r for r in rows if r.get("kind") == "input"]
        inputs[0]["record"], inputs[1]["record"] = inputs[1]["record"], inputs[0]["record"]
        self.write_trace(rows)
        self.reject("trace input canonical order")

    def test_trace_record_count_summary(self):
        self.report["trace"]["input_records"] += 1
        self.reject("trace actual record counts")

    def test_trace_measured_maximum_summary(self):
        self.report["trace"]["max_input_batch"] += 1
        self.reject("max_input_batch|trace measured batch summary")

    def test_trace_serialized_byte_summary(self):
        self.report["trace"]["serialized_bytes"] += 1
        self.reject("trace buffer/serialized bytes")

    def test_trace_copy_size_allocation(self):
        self.report["trace"]["copy_buffer_bytes"] += 8
        self.reject("trace copy/buffer allocation")

    def test_trace_public_record_size_allocation(self):
        self.report["trace"]["input_record_bytes"] += 1
        self.reject("input_record_bytes|trace copy/buffer allocation")

    def test_trace_buffer_capacity_allocation(self):
        self.report["trace"]["buffer_capacity_bytes"] -= 1
        self.reject("buffer_capacity_bytes|trace copy/buffer allocation")

    def test_trace_host_allocations_are_included(self):
        trace = self.report["trace"]
        self.report["host_allocator_consumed_at_report_bytes"] = self.report["caller_pcm_capacity_bytes"] + sum(trace[k] for k in ("copy_buffer_bytes", "buffer_capacity_bytes", "compressor_bytes", "compressor_history_bytes", "serialization_scratch_bytes")) - 1
        self.reject("trace host allocation bound")

    def test_trace_loss_counters(self):
        for field in ("inputs_dropped", "schedule_dropped", "counter_exhausted"):
            with self.subTest(field=field):
                self.report["trace"][field] = True if field == "counter_exhausted" else 1
                self.reject("trace loss/counter exhaustion")
                self.report["trace"][field] = False if field == "counter_exhausted" else 0

    def test_deadline_diagnostics_incomplete(self):
        self.action("start")["deadline_state"]["diagnostics_complete"] = False
        self.reject("deadline state")

    def test_actual_state_trace_loss_is_not_legacy_incompleteness(self):
        self.report["final_state"].update(observation_complete=False, trace_inputs_dropped=1)
        self.reject("final state health")

    def test_legacy_incomplete_accepts_only_checked_real_trace(self):
        self.report["final_state"]["observation_complete"] = False
        for action in self.report["observed_actions"]:
            action["deadline_state"]["observation_complete"] = False
        self.rehash()
        result = verify.verify_bundle(self.root)
        self.assertGreater(result["trace_records"]["input"], 4096)
        self.report["trace"]["inputs_dropped"] = 1
        self.reject("trace loss/counter exhaustion")

    def test_trace_fifo_rejected(self):
        path = self.root / "trace.jsonl.gz"
        path.unlink()
        os.mkfifo(path)
        with self.assertRaisesRegex(ValueError, "regular"):
            verify.verify_bundle(self.root)

    def mutate_payload(self, tag, path, bad):
        rows = self.trace_rows()
        values = [r["record"]["payload"][tag] for r in rows if r.get("kind") == "input" and tag in r["record"]["payload"]]
        self.assertTrue(values, "real bundle lacks required mutation target " + tag)
        target = values[0]
        for key in path[:-1]: target = target[key]
        target[path[-1]] = bad
        self.write_trace(rows)
        self.reject("trace payload")

    def test_null_retained_readiness_facts(self):
        self.mutate_payload("readiness_snapshot", ["facts"], None)

    def test_string_retained_worker_job(self):
        self.mutate_payload("worker", ["job"], "string")

    def test_malformed_retained_hash(self):
        self.mutate_payload("worker", ["content_hash"], [0] * 31)

    def test_malformed_retained_nested_scalar(self):
        self.mutate_payload("readiness_snapshot", ["expected", "ready"], 1)

    def test_unknown_retained_enum(self):
        self.mutate_payload("worker", ["operation"], "unknown")

    def corrupt_compressed_trace(self, change):
        path = self.root / "trace.jsonl.gz"
        data = change(path.read_bytes())
        path.write_bytes(data)
        self.report["trace"]["compressed_bytes"] = len(data)
        self.reject("trace (gzip|truncated|trailing|logical)")

    def test_gzip_checksum_tampering(self):
        self.corrupt_compressed_trace(lambda d: d[:-8] + bytes([d[-8] ^ 1]) + d[-7:])

    def test_gzip_truncation(self):
        self.corrupt_compressed_trace(lambda d: d[:-1])

    def test_gzip_trailing_bytes(self):
        self.corrupt_compressed_trace(lambda d: d + b"x")

    def test_gzip_multiple_members(self):
        self.corrupt_compressed_trace(lambda d: d + gzip.compress(b"", mtime=0))

    def test_gzip_logical_bomb(self):
        self.corrupt_compressed_trace(lambda _: gzip.compress(b"{}\n" * (verify.MAX_TRACE_LOGICAL // 3 + 1), mtime=0))

    def test_gzip_line_bomb(self):
        self.corrupt_compressed_trace(lambda _: gzip.compress(b"x" * verify.MAX_TRACE_LINE + b"\n", mtime=0))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", required=True, type=Path)
    args, remaining = parser.parse_known_args()
    BASE = args.bundle
    verify.verify_bundle(BASE)
    unittest.main(argv=[sys.argv[0], *remaining])
