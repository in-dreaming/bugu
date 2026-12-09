#!/usr/bin/env python3
"""Verifier-only negative tests; synthetic fixtures are never runtime evidence.

Add --bundle DIR --expect CASE to mutate a real native bundle. Every mutation is
made in a private copy; the supplied original is only read. No Zig build, audio
render, bank compilation, dependency acquisition or network access occurs here.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest

import verify_recording as v

REAL_BUNDLE = None
EXPECT = None
SOURCE_BUNDLE = None


def make_identity():
    return v.IDENTITY.pack(2, 1, 1, b"b" * 32, 1, 20, b"i" * 32,
                           48000, 256, 1, 0, 1, 20, b"c" * 32, 1, 1)


def make_input(kind, frame, tick, sequence, frames=0):
    return struct.pack("<QQQH", frame, tick, 1, 12) + v.STEP.pack(1, 4, kind, 1, frames, 0, sequence, 0, 0, 1)


def make_recording(render_count=1, row_change=None, terminal_change=None, profile=4):
    prefix = v.PREAMBLE.pack(b"SMECHN01", 1, 2, 1, 1, 262, profile, 0, b"n" * 32)
    prefix += make_identity() + struct.pack("<IIIIHH", 131072, 254, 254, 254, 1, 0)
    recording_id = v.digest(b"SME/chunk-recording/v1\0", prefix)
    output = bytearray(prefix + recording_id)
    source = [make_input(1, 0, 0, 0)]
    for index in range(render_count):
        source.extend((make_input(2, index * 256, index * 2 + 1, index * 2),
                       make_input(3, index * 256, index * 2 + 2, index * 2, 256)))
    source.append(make_input(4, render_count * 256, render_count * 2 + 1, render_count * 2))
    if row_change:
        row_change(source)
    previous = recording_id
    sequence = total = 0
    for start in range(0, len(source) - 1, 254):
        part = source[start:min(start + 254, len(source) - 1)]
        payload = b"".join(struct.pack("<I", len(row)) + row for row in part)
        header = v.HEADER.pack(b"SMCF", 1, 1, 0, 180, len(payload), recording_id,
                               sequence, total, len(part), 0, 0, 0, previous,
                               v.digest(b"SME/chunk-payload/v1\0", payload), b"\0" * 32)
        previous = v.digest(b"SME/chunk-frame/v1\0", header[:148], payload)
        output.extend(header[:148] + previous + payload)
        sequence += 1
        total += len(part)
    terminal = [1, 1, 0, len(source), 0, sequence, render_count * 2 + 1,
                render_count * 256, render_count * 2, len(source), 0, 0, b"\0" * 7]
    if terminal_change:
        terminal_change(terminal)
    payload = v.TERMINAL.pack(*terminal) + struct.pack("<I", len(source[-1])) + source[-1]
    header = v.HEADER.pack(b"SMCF", 1, 2, 0, 180, len(payload), recording_id,
                           sequence, total, 1, 0, 0, 0, previous,
                           v.digest(b"SME/chunk-payload/v1\0", payload), b"\0" * 32)
    output.extend(header[:148] + v.digest(b"SME/chunk-frame/v1\0", header[:148], payload) + payload)
    return bytes(output)


def inspect(wire):
    with tempfile.TemporaryFile() as file:
        file.write(wire)
        file.seek(0)
        return v.inspect_container(v.Reader(file.fileno(), v.MAX_CONTAINER))


def make_proof(container):
    wire = struct.pack("<8sHHHHI", b"SMEPCM01", 1, 1, 1, 2, 48000) + container["identity_wire"]
    wire += bytes.fromhex(container["recording_id"]) + bytes.fromhex(container["terminal_hash"])
    wire += struct.pack("<9Q", 1, 1, 1, *(container[key] for key in
                        ("total_inputs", "total_schedule", "total_frames", "bytes", "audio_frames", "render_calls")))
    wire += b"p" * 32
    return wire + v.digest(b"SME/chunk-pcm-proof/v1\0", wire)


class EnvelopeTests(unittest.TestCase):
    def setUp(self):
        self.wire = make_recording()
        self.container = inspect(self.wire)

    def test_small_structural_fixture(self):
        self.assertEqual(self.container["audio_frames"], 256)
        self.assertEqual(self.container["render_calls"], 1)
        self.assertEqual(self.container["total_inputs"], 4)
        self.assertEqual(self.container["identity"]["generation"], 20)
        self.assertEqual(self.container["sha256"], hashlib.sha256(self.wire).hexdigest())

    def test_more_than_4096_inputs_without_legacy_limit(self):
        result = inspect(make_recording(2500))
        self.assertEqual(result["total_inputs"], 5002)
        self.assertEqual(result["audio_frames"], 640000)
        self.assertGreater(result["total_frames"], 4)

    def test_truncation_at_every_structural_boundary(self):
        for length in (0, 1, 55, 56, 209, 230, 261, 262, 263, 441, 442, len(self.wire) - 1):
            with self.subTest(length=length), self.assertRaises(ValueError):
                inspect(self.wire[:length])

    def test_trailing_bytes(self):
        with self.assertRaisesRegex(ValueError, "trailing"):
            inspect(self.wire + b"x")

    def test_preamble_hash_corruption(self):
        changed = bytearray(self.wire)
        changed[230] ^= 1
        with self.assertRaisesRegex(ValueError, "recording ID"):
            inspect(changed)

    def test_wrong_profile_even_with_correct_hash(self):
        with self.assertRaisesRegex(ValueError, "preamble"):
            inspect(make_recording(profile=3))

    def test_payload_corruption(self):
        changed = bytearray(self.wire)
        changed[450] ^= 1
        with self.assertRaisesRegex(ValueError, "payload hash"):
            inspect(changed)

    def test_previous_chain_corruption(self):
        changed = bytearray(self.wire)
        changed[262 + 84] ^= 1
        with self.assertRaisesRegex(ValueError, "chain"):
            inspect(changed)

    def test_declared_huge_payload_rejected_before_read(self):
        changed = bytearray(self.wire)
        struct.pack_into("<I", changed, 262 + 12, v.MAX_PAYLOAD + 1)
        with self.assertRaisesRegex(ValueError, "limit"):
            inspect(changed)

    def test_frame_sequence_corruption(self):
        changed = bytearray(self.wire)
        struct.pack_into("<Q", changed, 262 + 48, 1)
        with self.assertRaisesRegex(ValueError, "sequence"):
            inspect(changed)

    def test_failed_terminal_with_valid_hashes(self):
        def failed(terminal):
            terminal[1:3] = [2, 3]
        with self.assertRaisesRegex(ValueError, "not complete"):
            inspect(make_recording(terminal_change=failed))

    def test_terminal_totals_with_valid_hashes(self):
        def wrong(terminal):
            terminal[3] += 1
        with self.assertRaisesRegex(ValueError, "totals"):
            inspect(make_recording(terminal_change=wrong))

    def test_terminal_attempted_frontier_with_valid_hashes(self):
        def wrong(terminal):
            terminal[9] += 1
        with self.assertRaisesRegex(ValueError, "frontiers"):
            inspect(make_recording(terminal_change=wrong))

    def test_terminal_render_frontier_with_valid_hashes(self):
        def wrong(terminal):
            terminal[8] += 2
        with self.assertRaisesRegex(ValueError, "frontier"):
            inspect(make_recording(terminal_change=wrong))

    def test_missing_begin_with_valid_hashes(self):
        def wrong(rows):
            rows[0] = make_input(2, 0, 0, 0)
        with self.assertRaisesRegex(ValueError, "before begin"):
            inspect(make_recording(row_change=wrong))

    def test_duplicate_input_position_with_valid_hashes(self):
        def wrong(rows):
            rows[1] = rows[0][:24] + rows[1][24:]
        with self.assertRaisesRegex(ValueError, "ordering"):
            inspect(make_recording(row_change=wrong))

    def test_out_of_bound_render_quantum_with_valid_hashes(self):
        def wrong(rows):
            rows[2] = make_input(3, 0, 2, 0, 257)
        with self.assertRaisesRegex(ValueError, "quantum"):
            inspect(make_recording(row_change=wrong))

    def test_render_sequence_with_valid_hashes(self):
        def wrong(rows):
            rows[2] = make_input(3, 0, 2, 2, 256)
        with self.assertRaisesRegex(ValueError, "sequence"):
            inspect(make_recording(row_change=wrong))

    def test_end_cannot_be_in_data_frame(self):
        def wrong(rows):
            rows[1] = make_input(4, 0, 1, 0)
        with self.assertRaisesRegex(ValueError, "end placement"):
            inspect(make_recording(row_change=wrong))

    def test_wrong_input_tag_even_with_valid_hashes(self):
        def wrong(rows):
            rows[1] = rows[1][:24] + struct.pack("<H", 14) + rows[1][26:]
        with self.assertRaisesRegex(ValueError, "unknown input"):
            inspect(make_recording(row_change=wrong))

    def test_proof_hash_and_source_binding(self):
        proof = v.inspect_proof(make_proof(self.container), self.container)
        self.assertEqual(proof["audio_frames"], 256)
        self.assertEqual(proof["render_calls"], 1)

    def test_proof_truncated_or_extra_byte(self):
        wire = make_proof(self.container)
        for changed in (wire[:-1], wire + b"x"):
            with self.subTest(length=len(changed)), self.assertRaisesRegex(ValueError, "length"):
                v.inspect_proof(changed, self.container)

    def test_proof_hash_corruption(self):
        wire = bytearray(make_proof(self.container))
        wire[-1] ^= 1
        with self.assertRaisesRegex(ValueError, "proof hash"):
            v.inspect_proof(wire, self.container)

    def test_proof_counter_rewritten_and_rehashed(self):
        wire = bytearray(make_proof(self.container))
        struct.pack_into("<Q", wire, 294, 512)
        wire[342:] = v.digest(b"SME/chunk-pcm-proof/v1\0", wire[:342])
        with self.assertRaisesRegex(ValueError, "source counters"):
            v.inspect_proof(wire, self.container)

    def test_proof_recording_rewritten_and_rehashed(self):
        wire = bytearray(make_proof(self.container))
        wire[174] ^= 1
        wire[342:] = v.digest(b"SME/chunk-pcm-proof/v1\0", wire[:342])
        with self.assertRaisesRegex(ValueError, "binding"):
            v.inspect_proof(wire, self.container)

    def test_json_duplicate_rejected(self):
        with self.assertRaisesRegex(ValueError, "duplicate"):
            v.load_json(b'{"result": "failed", "result": "verified"}')

    def test_json_nonfinite_rejected(self):
        for value in (b"NaN", b"Infinity", b"-Infinity", b"1e999"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                v.load_json(b'{"metric":' + value + b'}')

    def test_json_depth_limit(self):
        with self.assertRaisesRegex(ValueError, "budget"):
            v.load_json(b"[" * 40 + b"0" + b"]" * 40)

    def test_boolean_is_not_integer(self):
        self.assertFalse(v.number(True))
        with self.assertRaises(ValueError):
            v.same({"count": True}, {"count": 1}, "fixture")

    def test_unsafe_paths_rejected(self):
        for path in ("", "x/../y", "./x", "x//y", "x\\y"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                with v.directory(path):
                    pass

    def test_symlink_artifact_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "actual").write_bytes(self.wire)
            (root / "link").symlink_to("actual")
            with v.directory(root) as parent, self.assertRaises(OSError):
                with v.regular(parent, "link", v.MAX_CONTAINER):
                    pass

    def test_symlink_directory_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "actual").mkdir()
            (root / "link").symlink_to("actual", target_is_directory=True)
            with self.assertRaises(OSError):
                with v.directory(root / "link"):
                    pass

    def test_fifo_rejected_without_blocking(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            os.mkfifo(root / "fifo")
            with v.directory(root) as parent, self.assertRaisesRegex(ValueError, "regular"):
                with v.regular(parent, "fifo", v.MAX_CONTAINER):
                    pass

    def test_oversized_file_rejected_before_allocation(self):
        with tempfile.TemporaryFile() as file:
            file.truncate(v.MAX_CONTAINER + 1)
            with self.assertRaisesRegex(ValueError, "byte limit"):
                v.Reader(file.fileno(), v.MAX_CONTAINER)


class UndersupplyCancellationTests(unittest.TestCase):
    """Small report-projection fixtures, never native runtime evidence."""
    def setUp(self):
        self.report = {
            "receipts": [{"request_id": 2, "event": "terminal", "terminal": "rejected", "failure": "cancelled", "effective_frame": None}],
            "fill_entries": [384128], "target_entry_frame": None,
            "final_committed_state": v.name_hash("explore"), "fault_boundary_frame": 406528,
            "rendered_frames": 407040,
            "phases": [
                {"plan_id": 3, "phase_id": 1, "outcome": "executed", "effective_frame": 384128},
                {"plan_id": 3, "phase_id": 2, "outcome": "cancelled", "effective_frame": 406784},
                {"plan_id": 3, "phase_id": 3, "outcome": "cancelled", "effective_frame": 406784},
            ],
        }

    def test_actual_cancelled_projection(self):
        v.check_undersupply_cancellation(self.report)

    def test_executed_transition_is_not_cancellation(self):
        self.report["receipts"][0].update(terminal="executed", failure=None, effective_frame=406784)
        with self.assertRaisesRegex(ValueError, "rejected/cancelled"):
            v.check_undersupply_cancellation(self.report)

    def test_invalid_state_rejection_is_not_cancelled_transition(self):
        self.report["receipts"][0]["failure"] = "invalid_state"
        with self.assertRaisesRegex(ValueError, "rejected/cancelled"):
            v.check_undersupply_cancellation(self.report)

    def test_missing_transition_terminal(self):
        self.report["receipts"].clear()
        with self.assertRaisesRegex(ValueError, "rejected/cancelled"):
            v.check_undersupply_cancellation(self.report)

    def test_missing_cancelled_phase(self):
        self.report["phases"].pop()
        with self.assertRaisesRegex(ValueError, "inventory"):
            v.check_undersupply_cancellation(self.report)

    def test_duplicate_cancelled_phase(self):
        self.report["phases"].append(dict(self.report["phases"][-1]))
        with self.assertRaisesRegex(ValueError, "inventory"):
            v.check_undersupply_cancellation(self.report)

    def test_executed_suffix_phase(self):
        self.report["phases"][1]["outcome"] = "executed"
        with self.assertRaisesRegex(ValueError, "suffix cancellations"):
            v.check_undersupply_cancellation(self.report)

    def test_cancellation_from_unrelated_plan(self):
        self.report["phases"][1]["plan_id"] = 4
        with self.assertRaisesRegex(ValueError, "inventory"):
            v.check_undersupply_cancellation(self.report)

    def test_cancellation_before_fault_boundary(self):
        self.report["phases"][1]["effective_frame"] = 406527
        with self.assertRaisesRegex(ValueError, "suffix cancellations"):
            v.check_undersupply_cancellation(self.report)

    def test_cancellation_after_actual_rendered_frontier(self):
        self.report["phases"][1]["effective_frame"] = 407041
        with self.assertRaisesRegex(ValueError, "suffix cancellations"):
            v.check_undersupply_cancellation(self.report)

    def test_fabricated_target_entry(self):
        self.report["target_entry_frame"] = 1152128
        with self.assertRaisesRegex(ValueError, "before target"):
            v.check_undersupply_cancellation(self.report)

    def test_missing_executed_fill_prefix(self):
        self.report["phases"][0]["effective_frame"] += 256
        with self.assertRaisesRegex(ValueError, "executed fill prefix"):
            v.check_undersupply_cancellation(self.report)


class RealBundleMutationTests(unittest.TestCase):
    def setUp(self):
        if REAL_BUNDLE is None:
            self.skipTest("optional real native bundle not supplied")
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "bundle"
        # Read-only admission happens before any copy. The bundle's fixed limits
        # reject unbounded files and symlink substitutions at the source.
        v.verify_bundle(REAL_BUNDLE, EXPECT, SOURCE_BUNDLE)
        self.root.mkdir()
        with v.directory(REAL_BUNDLE) as source:
            for leaf, limit in (("report.json", v.MAX_REPORT), ("input-script.json", v.MAX_SCRIPT)):
                (self.root / leaf).write_bytes(v.read_small(source, leaf, limit))
            if EXPECT in ("normal", "slow", "pause-restore", "proof-failure"):
                (self.root / "recording").mkdir()
                with v.directory("recording", source) as recording:
                    for leaf, limit in (("recording.smechn", v.MAX_CONTAINER), ("original.pcmproof", v.PROOF_BYTES)):
                        try:
                            with v.regular(recording, leaf, limit) as reader, (self.root / "recording" / leaf).open("xb") as output:
                                while reader.offset < reader.size:
                                    output.write(reader.take(min(65536, reader.size - reader.offset)))
                                reader.finish()
                        except FileNotFoundError:
                            if EXPECT != "proof-failure" or leaf != "original.pcmproof":
                                raise
        self.report = json.loads((self.root / "report.json").read_bytes())

    def reject_report(self, change):
        change(self.report)
        (self.root / "report.json").write_text(json.dumps(self.report))
        with self.assertRaises((ValueError, OSError)):
            v.verify_bundle(self.root, EXPECT, SOURCE_BUNDLE)

    def test_unmodified_real_bundle(self):
        v.verify_bundle(self.root, EXPECT, SOURCE_BUNDLE)

    def test_wrong_expected_outcome(self):
        other = "slow" if EXPECT != "slow" else "normal"
        with self.assertRaises(ValueError):
            v.verify_bundle(self.root, other)

    def test_unknown_report_field(self):
        self.reject_report(lambda report: report.update(invented_success=True))

    def test_missing_profile(self):
        self.reject_report(lambda report: report.pop("profile"))

    def test_false_cleanup_claim(self):
        self.reject_report(lambda report: report.update(cleanup_error="InjectedCleanupError"))

    def test_duration_sized_memory(self):
        self.reject_report(lambda report: report.update(duration_sized_pcm_or_container_memory=True))

    def test_device_scope_inflation(self):
        self.reject_report(lambda report: report.update(callback_concurrency_claimed=True))

    def test_unbounded_source_limit(self):
        self.reject_report(lambda report: report["replay"]["source_limits"].update(max_read_calls=0))

    def test_missing_original_owner_destruction(self):
        self.reject_report(lambda report: report.update(original_destroyed=not report["original_destroyed"]))

    def test_wrong_script_hash(self):
        self.reject_report(lambda report: report.update(script_sha256="1" * 64))

    def test_original_pcm_claim_separate_from_runtime_replay(self):
        self.reject_report(lambda report: report["replay"].update(original_pcm_match=not report["replay"]["original_pcm_match"]))

    def test_publication_claim_separate_from_pcm(self):
        self.reject_report(lambda report: report["publication"].update(published=not report["publication"]["published"]))

    def test_acceptance_claim_separate_from_publication(self):
        self.reject_report(lambda report: report["publication"].update(accepted=not report["publication"]["accepted"]))

    def test_duplicate_json_key(self):
        path = self.root / "report.json"
        raw = path.read_bytes()
        path.write_bytes(b'{"result":"verified",' + raw[1:])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            v.verify_bundle(self.root, EXPECT, SOURCE_BUNDLE)

    def test_corrupted_or_fabricated_published_container(self):
        target = self.root / "recording"
        target.mkdir(exist_ok=True)
        path = target / "recording.smechn"
        if path.exists():
            with path.open("r+b") as file:
                file.seek(230)
                byte = file.read(1)
                file.seek(230)
                file.write(bytes([byte[0] ^ 1]))
        else:
            path.write_bytes(make_recording())
        with self.assertRaises(ValueError):
            v.verify_bundle(self.root, EXPECT, SOURCE_BUNDLE)

    def test_missing_proof_or_false_proof_persistence(self):
        if EXPECT in ("normal", "slow", "pause-restore"):
            (self.root / "recording" / "original.pcmproof").unlink()
            with self.assertRaises(OSError):
                v.verify_bundle(self.root, EXPECT, SOURCE_BUNDLE)
        else:
            self.reject_report(lambda report: report["original_pcm"].update(persisted=True, reopened=True))

    def test_false_success_result(self):
        self.reject_report(lambda report: report.update(result="verified_failure" if report["result"] == "verified" else "verified"))

    def test_provider_live_resources(self):
        self.reject_report(lambda report: report.update(provider_live_after_destroy=1))

    def test_fixed_pcm_capacity(self):
        self.reject_report(lambda report: report.update(caller_pcm_capacity_bytes=1310720 * 8))

    def test_boolean_sample_count(self):
        self.reject_report(lambda report: report.update(audible_samples=True))

    def test_source_report_claim_flag(self):
        self.reject_report(lambda report: report.update(source_report_claims_checked=not report.get("source_report_claims_checked", False)))

    def test_source_artifact_binding_flag(self):
        self.reject_report(lambda report: report.update(source_artifact_hashes_matched=not report.get("source_artifact_hashes_matched", False)))

    def test_source_report_byte_hash(self):
        self.reject_report(lambda report: report.update(source_report_sha256="1" * 64))


def main():
    global REAL_BUNDLE, EXPECT, SOURCE_BUNDLE
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--expect", choices=("normal", "slow", "pause-restore", "undersupply", "write-failure", "proof-failure", "strict-refusal", "replay"))
    parser.add_argument("--source-bundle", type=Path)
    args, rest = parser.parse_known_args()
    if (args.bundle is None) != (args.expect is None):
        parser.error("--bundle and --expect must be supplied together")
    REAL_BUNDLE, EXPECT, SOURCE_BUNDLE = args.bundle, args.expect, args.source_bundle
    if REAL_BUNDLE is not None:
        v.verify_bundle(REAL_BUNDLE, EXPECT, SOURCE_BUNDLE)
    unittest.main(argv=[sys.argv[0], *rest])


if __name__ == "__main__":
    main()
