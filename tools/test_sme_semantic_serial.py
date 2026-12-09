#!/usr/bin/env python3
"""Launcher-only tests with a fake subprocess, never runtime qualification."""

import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import sme_semantic_serial as launcher


CLI = Path(__file__).with_name("sme_semantic_serial.py")
# Pointer-free proof shape from the first original-cue Debug capture and its
# separate-process replay. The result below uses the newer +2 operation budget;
# this mocked combination does not qualify that budget against the real engine.
TRANSITION_PROOF = {
    "source": {
        "group": {"index": 0, "generation": 1}, "segment": 3550250627489716593,
        "start_frame": 128, "rendered_frames": 384000, "cursor": 0, "loop_epoch": 1,
        "streams": [{"index": index, "generation": index + 1} for index in range(4)],
        "assets": [15793128551115840223, 8176690481423840356, 8478589007785487978, 14855197142205114502],
        "per_source": [384000] * 4, "transport_epoch": 1, "device_epoch": 1,
    },
    "target": {
        "group": {"index": 1, "generation": 2}, "segment": 8234178388793339198,
        "start_frame": 384128, "rendered_frames": 16384, "cursor": 16384, "loop_epoch": 0,
        "streams": [{"index": index, "generation": index + 1} for index in range(4, 8)],
        "assets": [14437745161779192854, 18220519877281164003, 10949957213706565939, 14715774571351722545],
        "per_source": [16384] * 4, "transport_epoch": 1, "device_epoch": 1,
    },
    "rejected_request": 2, "transition_request": 3,
    "phase": {"token": {"context": 1, "transport_epoch": 1, "plan_id": 3,
                        "plan_epoch": 1, "phase_id": 1, "asset_generation": 20},
              "outcome": "executed", "effective_frame": 384128},
    "old_streams_closed": True, "clock_anchor_render": 384128, "clock_elapsed": 16384,
}


def transition_result(mode="capture"):
    return {"profile": "serial-original-cue-transition-v1", "recipe": "original-cue-transition",
            "macro_version": 2, "operation_limit": 345248, "mode": mode,
            "source_contract_sha256": "97bb7165536df4c21fc556b1dd9cb801441d91a97178324ed73389546a86cb9d",
            "public_complete": False, "diagnostic_raw_order_and_worker_files": False,
            "replay_completed": mode == "replay", "requested_target_frames": 400384,
            "verified_transition": copy.deepcopy(TRANSITION_PROOF)}


def paired_result(mode="capture", transition=False):
    # Shape and scalar contract values from the separate-process Debug results;
    # the fake subprocess below is launcher coverage, not runtime qualification.
    if transition:
        result = transition_result(mode)
        result.update(profile="paired-original-cue-transition-v1", recipe="paired-original-cue-transition",
                      macro_version=4, operation_limit=676816,
                      source_contract_sha256="b5b22e783bb929f2a70c682cb490f15c3b1321d50c831dde3776bef762bc254c",
                      paired_operations=1021, wrapper_interval_overlaps=999 if mode == "capture" else 0,
                      paired_quantum_max=32, waiting_transition_may_be_all_serial=True,
                      target_pairs_only_when_admitted=True, whole_source_cue_interval_paired=False,
                      test_only_first_pair_hook_is_not_rt_timing_evidence=True,
                      verified_pair_counts={"source_pairs_before_transition_request": 510, "target_stable_pairs": 511})
    else:
        result = {"profile": "paired-stable-loop-v1", "recipe": "paired-stable-loop", "macro_version": 3,
                  "operation_limit": 40814, "mode": mode,
                  "source_contract_sha256": "247258500d370242f5d6555378737f1437da51ecee8df31a6ab3598a47f5cead",
                  "public_complete": False, "diagnostic_raw_order_and_worker_files": False,
                  "replay_completed": mode == "replay", "requested_target_frames": 16384,
                  "paired_operations": 510, "wrapper_interval_overlaps": 501 if mode == "capture" else 0,
                  "verified_consumption": {"per_source": [16384] * 4, "cursor": 16384, "loop_epoch": 0}}
    result["canonical_sequential_replay"] = mode == "replay"
    return result


FAKE_RUNNER = '''#!/usr/bin/env python3
import json, os
from pathlib import Path
import sys
if os.environ.get("FAKE_FAIL"):
    sys.exit(int(os.environ["FAKE_FAIL"]))
output = Path(os.environ["SME_SEMANTIC_SERIAL_DIR"])
output.mkdir()
if os.environ.get("FAKE_MISSING"):
    sys.exit(0)
frames = int(os.environ["SME_SEMANTIC_SERIAL_FRAMES"])
mode = os.environ["SME_SEMANTIC_SERIAL_MODE"]
result = {"profile": "serial-independent-process-v2", "mode": mode,
          "public_complete": False, "diagnostic_raw_order_and_worker_files": False,
          "replay_completed": mode == "replay", "requested_target_frames": frames,
          "source_contract_sha256": "a" * 64,
          "verified_consumption": {"per_source": [frames] * 4,
                                   "cursor": frames % 384000, "loop_epoch": frames // 384000}}
recipe = os.environ.get("SME_SEMANTIC_SERIAL_RECIPE")
if recipe == "original-cue-transition":
    result = __TRANSITION_RESULT__
elif recipe == "paired-stable-loop":
    result = __PAIRED_RESULT__
elif recipe == "paired-original-cue-transition":
    result = __PAIRED_TRANSITION_RESULT__
if recipe in ("original-cue-transition", "paired-stable-loop", "paired-original-cue-transition"):
    result.update(mode=mode, replay_completed=mode == "replay", requested_target_frames=frames)
if "canonical_sequential_replay" in result:
    result.update(canonical_sequential_replay=mode == "replay")
    if mode == "replay":
        result["wrapper_interval_overlaps"] = 0
if "verified_transition" in result:
    if os.environ.get("FAKE_MISSING_TRANSITION"):
        del result["verified_transition"]
    if os.environ.get("FAKE_DIFFERENT_TRANSITION"):
        result["verified_transition"]["target"]["group"]["generation"] += 100
if os.environ.get("FAKE_WRONG"):
    if "verified_transition" in result:
        result["verified_transition"]["target"]["per_source"][0] -= 64
    else:
        result["verified_consumption"]["per_source"][0] -= 64
if os.environ.get("FAKE_RESULT_PATCH"):
    result.update(json.loads(os.environ["FAKE_RESULT_PATCH"]))
(output / "independent-process-result-v1.jsonl").write_text(json.dumps(result) + "\\n")
(output / "environment.json").write_text(json.dumps({k: v for k, v in os.environ.items() if k.startswith("SME_SEMANTIC_SERIAL_")}))
if os.environ.get("FAKE_SELF_CHANGE"):
    with Path(__file__).open("a") as stream:
        stream.write("\\n# changed\\n")
'''.replace("__TRANSITION_RESULT__", repr(transition_result())).replace(
    "__PAIRED_RESULT__", repr(paired_result())).replace(
    "__PAIRED_TRANSITION_RESULT__", repr(paired_result(transition=True)))


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="sme-serial-cli-")
        self.root = Path(self.temporary.name)
        self.runner = self.root / "trusted runner"
        self.runner.write_text(FAKE_RUNNER)
        self.runner.chmod(0o700)

    def tearDown(self):
        self.temporary.cleanup()

    def invoke(self, command, *extra, env=None, output="capture"):
        environment = os.environ.copy()
        environment.update(env or {})
        return subprocess.run([sys.executable, "-B", str(CLI), command,
                               "--runner", str(self.runner),
                               "--output", str(self.root / output), *map(str, extra)],
                              env=environment, capture_output=True, text=True, timeout=10)

    def capture(self, *extra, **kwargs):
        result = self.invoke("capture", *extra, **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads((self.root / "capture/serial-cli-manifest-v1.json").read_text())

    def test_default_and_separate_replay(self):
        record = self.capture(env={"SME_SEMANTIC_SERIAL_RECIPE": "original-cue-transition"})
        self.assertEqual(record["recipe"], "ten-seconds")
        self.assertEqual(record["engine_result"]["requested_target_frames"], 480000)
        self.assertNotIn("SME_SEMANTIC_SERIAL_RECIPE", self.child_environment("capture"))
        replay = self.invoke("replay", "--input", self.root / "capture", output="replay",
                             env={"SME_SEMANTIC_SERIAL_RECIPE": "original-cue-transition"})
        self.assertEqual(replay.returncode, 0, replay.stderr)
        result = json.loads((self.root / "replay/serial-cli-manifest-v1.json").read_text())
        self.assertEqual(record["runner_sha256"], result["runner_sha256"])
        self.assertTrue(result["engine_result"]["replay_completed"])
        self.assertNotIn("SME_SEMANTIC_SERIAL_RECIPE", self.child_environment("replay"))

    def child_environment(self, output):
        return json.loads((self.root / output / "data/environment.json").read_text())

    def test_short_recipe_and_environment_isolation(self):
        record = self.capture("--recipe", "short", env={"SME_SEMANTIC_SERIAL_INPUT": "/wrong", "SME_SEMANTIC_SERIAL_FRAMES": "999",
                                                       "SME_SEMANTIC_SERIAL_RECIPE": "original-cue-transition"})
        self.assertEqual(record["engine_result"]["requested_target_frames"], 16384)
        environment = json.loads((self.root / "capture/data/environment.json").read_text())
        self.assertNotIn("SME_SEMANTIC_SERIAL_INPUT", environment)
        self.assertNotIn("SME_SEMANTIC_SERIAL_RECIPE", environment)
        replay = self.invoke("replay", "--input", self.root / "capture", output="replay")
        self.assertEqual(replay.returncode, 0, replay.stderr)
        self.assertEqual(json.loads((self.root / "replay/data/environment.json").read_text())["SME_SEMANTIC_SERIAL_FRAMES"], "16384")
        self.assertNotIn("SME_SEMANTIC_SERIAL_RECIPE", self.child_environment("replay"))

    def test_transition_recipe_and_separate_replay(self):
        record = self.capture("--recipe", "original-cue-transition",
                              env={"SME_SEMANTIC_SERIAL_RECIPE": "wrong", "SME_SEMANTIC_SERIAL_FRAMES": "999",
                                   "SME_SEMANTIC_SERIAL_INPUT": "/wrong"})
        self.assertEqual(record["recipe"], "original-cue-transition")
        self.assertEqual(record["engine_result"], transition_result())
        environment = self.child_environment("capture")
        self.assertEqual(environment["SME_SEMANTIC_SERIAL_RECIPE"], "original-cue-transition")
        self.assertEqual(environment["SME_SEMANTIC_SERIAL_FRAMES"], "400384")
        self.assertNotIn("SME_SEMANTIC_SERIAL_INPUT", environment)
        replay = self.invoke("replay", "--input", self.root / "capture", output="replay",
                             env={"SME_SEMANTIC_SERIAL_RECIPE": "wrong", "SME_SEMANTIC_SERIAL_FRAMES": "480000"})
        self.assertEqual(replay.returncode, 0, replay.stderr)
        result = json.loads((self.root / "replay/serial-cli-manifest-v1.json").read_text())
        self.assertEqual(result["engine_result"], transition_result("replay"))
        environment = self.child_environment("replay")
        self.assertEqual(environment["SME_SEMANTIC_SERIAL_RECIPE"], "original-cue-transition")
        self.assertEqual(environment["SME_SEMANTIC_SERIAL_FRAMES"], "400384")
        self.assertEqual(environment["SME_SEMANTIC_SERIAL_INPUT"], str(self.root / "capture/data"))

    def test_paired_recipes_and_separate_replays(self):
        for transition in (False, True):
            expected = paired_result(transition=transition)
            recipe = expected["recipe"]
            capture, replay = recipe + "-capture", recipe + "-replay"
            with self.subTest(recipe=recipe):
                result = self.invoke("capture", "--recipe", recipe, output=capture,
                                     env={"SME_SEMANTIC_SERIAL_RECIPE": "wrong", "SME_SEMANTIC_SERIAL_FRAMES": "999",
                                          "SME_SEMANTIC_SERIAL_INPUT": "/wrong"})
                self.assertEqual(result.returncode, 0, result.stderr)
                record = json.loads((self.root / capture / launcher.MANIFEST).read_text())
                self.assertEqual(record["recipe"], recipe)
                self.assertEqual(record["engine_result"], expected)
                environment = self.child_environment(capture)
                self.assertEqual(environment["SME_SEMANTIC_SERIAL_RECIPE"], recipe)
                self.assertEqual(environment["SME_SEMANTIC_SERIAL_FRAMES"], str(expected["requested_target_frames"]))
                self.assertNotIn("SME_SEMANTIC_SERIAL_INPUT", environment)
                result = self.invoke("replay", "--input", self.root / capture, output=replay,
                                     env={"SME_SEMANTIC_SERIAL_RECIPE": "original-cue-transition"})
                self.assertEqual(result.returncode, 0, result.stderr)
                replay_record = json.loads((self.root / replay / launcher.MANIFEST).read_text())
                self.assertEqual(replay_record["engine_result"], paired_result("replay", transition))
                self.assertEqual(replay_record["runner_sha256"], record["runner_sha256"])
                environment = self.child_environment(replay)
                self.assertEqual(environment["SME_SEMANTIC_SERIAL_RECIPE"], recipe)
                self.assertEqual(environment["SME_SEMANTIC_SERIAL_FRAMES"], str(expected["requested_target_frames"]))
                self.assertEqual(environment["SME_SEMANTIC_SERIAL_INPUT"], str(self.root / capture / "data"))

    def test_serial_defaults_ignore_ambient_paired_optin(self):
        for recipe in ("ten-seconds", "short", "original-cue-transition"):
            with self.subTest(recipe=recipe):
                extra = () if recipe == "ten-seconds" else ("--recipe", recipe)
                result = self.invoke("capture", *extra, output=recipe,
                                     env={"SME_SEMANTIC_SERIAL_RECIPE": "paired-original-cue-transition",
                                          "SME_SEMANTIC_SERIAL_FRAMES": "400384"})
                self.assertEqual(result.returncode, 0, result.stderr)
                record = json.loads((self.root / recipe / launcher.MANIFEST).read_text())
                self.assertEqual(record["recipe"], recipe)
                self.assertNotIn("paired_operations", record["engine_result"])
                self.assertEqual(self.child_environment(recipe).get("SME_SEMANTIC_SERIAL_RECIPE"),
                                 recipe if recipe == "original-cue-transition" else None)

    def test_paired_replay_requires_capture_pair_evidence_agreement(self):
        for transition in (False, True):
            recipe = paired_result(transition=transition)["recipe"]
            capture = recipe + "-capture"
            result = self.invoke("capture", "--recipe", recipe, output=capture)
            self.assertEqual(result.returncode, 0, result.stderr)
            patches = [{"paired_operations": 511}] if not transition else [
                {"paired_operations": 1022,
                 "verified_pair_counts": {"source_pairs_before_transition_request": 510, "target_stable_pairs": 512}},
                {"verified_pair_counts": {"source_pairs_before_transition_request": 511, "target_stable_pairs": 510}}]
            for index, patch in enumerate(patches):
                with self.subTest(recipe=recipe, patch=patch):
                    output = recipe + f"-bad-replay-{index}"
                    result = self.invoke("replay", "--input", self.root / capture, output=output,
                                         env={"FAKE_RESULT_PATCH": json.dumps(patch)})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("differs from capture", result.stderr)
                    self.assertFalse((self.root / output / launcher.MANIFEST).exists())

    def test_paired_transition_replay_requires_semantic_proof_agreement(self):
        self.capture("--recipe", "paired-original-cue-transition")
        result = self.invoke("replay", "--input", self.root / "capture", output="replay",
                             env={"FAKE_DIFFERENT_TRANSITION": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Replay verified_transition differs", result.stderr)
        self.assertFalse((self.root / "replay" / launcher.MANIFEST).exists())

    def test_paired_replay_rejects_different_source_identity(self):
        for transition in (False, True):
            recipe = paired_result(transition=transition)["recipe"]
            capture, replay = recipe + "-capture", recipe + "-replay"
            result = self.invoke("capture", "--recipe", recipe, output=capture)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = self.invoke("replay", "--input", self.root / capture, output=replay,
                                 env={"FAKE_RESULT_PATCH": json.dumps({"source_contract_sha256": "b" * 64})})
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Replay source-contract identity differs", result.stderr)
            self.assertFalse((self.root / replay / launcher.MANIFEST).exists())

    def test_paired_recipe_confusion_rejected_before_output(self):
        self.capture("--recipe", "paired-stable-loop")
        path = self.root / "capture" / launcher.MANIFEST
        record = json.loads(path.read_text())
        for recipe in ("short", "original-cue-transition", "paired-original-cue-transition"):
            with self.subTest(recipe=recipe):
                record["recipe"] = recipe
                path.write_text(json.dumps(record))
                output = recipe + "-replay"
                result = self.invoke("replay", "--input", self.root / "capture", output=output)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / output).exists())

    def test_invalid_paired_capture_and_fresh_replay_never_write_manifest(self):
        for transition in (False, True):
            recipe = paired_result(transition=transition)["recipe"]
            capture = recipe + "-capture"
            result = self.invoke("capture", "--recipe", recipe, output=capture)
            self.assertEqual(result.returncode, 0, result.stderr)
            for command in ("capture", "replay"):
                with self.subTest(recipe=recipe, command=command):
                    extra = ("--recipe", recipe) if command == "capture" else ("--input", self.root / capture)
                    output = recipe + "-invalid-" + command
                    result = self.invoke(command, *extra, output=output,
                                         env={"FAKE_RESULT_PATCH": json.dumps({"paired_operations": 0})})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("paired_operations", result.stderr)
                    self.assertFalse((self.root / output / launcher.MANIFEST).exists())

    def test_invalid_captured_pair_evidence_rejected_before_output(self):
        for transition in (False, True):
            recipe = paired_result(transition=transition)["recipe"]
            capture, replay = recipe + "-capture", recipe + "-replay"
            result = self.invoke("capture", "--recipe", recipe, output=capture)
            self.assertEqual(result.returncode, 0, result.stderr)
            path = self.root / capture / "data" / launcher.RESULT
            invalid = json.loads(path.read_text())
            invalid["wrapper_interval_overlaps"] = 0
            path.write_text(json.dumps(invalid))
            manifest = self.root / capture / launcher.MANIFEST
            record = json.loads(manifest.read_text())
            record["engine_result"] = invalid
            manifest.write_text(json.dumps(record))
            result = self.invoke("replay", "--input", self.root / capture, output=replay)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("wrapper_interval_overlaps", result.stderr)
            self.assertFalse((self.root / replay).exists())

    def test_transition_missing_or_wrong_proof_never_writes_manifest(self):
        for index, env in enumerate(({"FAKE_MISSING_TRANSITION": "1"}, {"FAKE_WRONG": "1"})):
            with self.subTest(env=env):
                output = f"bad-transition-{index}"
                result = self.invoke("capture", "--recipe", "original-cue-transition", env=env, output=output)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("verified_transition", result.stderr)
                self.assertFalse((self.root / output / "serial-cli-manifest-v1.json").exists())

    def test_transition_replay_requires_capture_proof_agreement(self):
        self.capture("--recipe", "original-cue-transition")
        result = self.invoke("replay", "--input", self.root / "capture", output="replay",
                             env={"FAKE_DIFFERENT_TRANSITION": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Replay verified_transition differs", result.stderr)
        self.assertFalse((self.root / "replay/serial-cli-manifest-v1.json").exists())

    def test_invalid_captured_transition_rejected_before_output(self):
        self.capture("--recipe", "original-cue-transition")
        path = self.root / "capture/data/independent-process-result-v1.jsonl"
        invalid = json.loads(path.read_text())
        invalid["verified_transition"]["old_streams_closed"] = False
        path.write_text(json.dumps(invalid))
        manifest = self.root / "capture/serial-cli-manifest-v1.json"
        value = json.loads(manifest.read_text())
        value["engine_result"] = invalid
        manifest.write_text(json.dumps(value))
        result = self.invoke("replay", "--input", self.root / "capture", output="replay")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("old_streams_closed", result.stderr)
        self.assertFalse((self.root / "replay").exists())

    def test_existing_output_is_untouched(self):
        self.capture()
        before = (self.root / "capture/serial-cli-manifest-v1.json").read_bytes()
        self.assertNotEqual(self.invoke("capture").returncode, 0)
        self.assertEqual(before, (self.root / "capture/serial-cli-manifest-v1.json").read_bytes())

    def test_dangling_output_symlink_is_rejected(self):
        (self.root / "capture").symlink_to(self.root / "missing")
        self.assertNotEqual(self.invoke("capture").returncode, 0)
        self.assertFalse((self.root / "missing").exists())

    def test_different_runner_rejected_before_output(self):
        self.capture()
        with self.runner.open("a") as stream:
            stream.write("\n# different build\n")
        result = self.invoke("replay", "--input", self.root / "capture", output="replay")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Runner SHA256 differs", result.stderr)
        self.assertFalse((self.root / "replay").exists())

    def test_child_failure_status_is_preserved(self):
        result = self.invoke("capture", env={"FAKE_FAIL": "7"})
        self.assertEqual(result.returncode, 7)
        self.assertFalse((self.root / "capture/serial-cli-manifest-v1.json").exists())

    def test_missing_success_result_rejected(self):
        result = self.invoke("capture", env={"FAKE_MISSING": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "capture/serial-cli-manifest-v1.json").exists())

    def test_wrong_actual_consumption_rejected(self):
        result = self.invoke("capture", env={"FAKE_WRONG": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("verified_consumption", result.stderr)
        self.assertFalse((self.root / "capture/serial-cli-manifest-v1.json").exists())

    def test_changed_running_executable_rejected(self):
        result = self.invoke("capture", env={"FAKE_SELF_CHANGE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Runner changed", result.stderr)
        self.assertFalse((self.root / "capture/serial-cli-manifest-v1.json").exists())

    def test_unsupported_recipe_rejected(self):
        self.assertEqual(self.invoke("capture", "--recipe", "one-second").returncode, 2)
        self.assertFalse((self.root / "capture").exists())

    def test_capture_metadata_mismatch_rejected(self):
        self.capture()
        path = self.root / "capture/serial-cli-manifest-v1.json"
        value = json.loads(path.read_text())
        value["engine_result"]["source_contract_sha256"] = "b" * 64
        path.write_text(json.dumps(value))
        result = self.invoke("replay", "--input", self.root / "capture", output="replay")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "replay").exists())


class PairedValidationTests(unittest.TestCase):
    def validate(self, result, transition=False):
        recipe = "paired-original-cue-transition" if transition else "paired-stable-loop"
        return launcher.validate_result(result, result["mode"], recipe)

    def test_real_result_shapes_are_accepted_in_both_modes(self):
        for transition in (False, True):
            for mode in ("capture", "replay"):
                with self.subTest(transition=transition, mode=mode):
                    result = paired_result(mode, transition)
                    self.assertIs(self.validate(result, transition), result)
        # Macro 3 predates explicit quantum/scope result fields. Its exact
        # profile, recipe and macro contract must remain sufficient here.
        self.assertNotIn("paired_quantum_max", paired_result())

    def test_wrong_top_level_contract_rejected(self):
        for transition in (False, True):
            for mode in ("capture", "replay"):
                edits = (("profile", launcher.ENGINE_PROFILE), ("recipe", "original-cue-transition"),
                         ("macro_version", 2), ("operation_limit", 345248), ("requested_target_frames", 480000),
                         ("public_complete", True), ("diagnostic_raw_order_and_worker_files", True),
                         ("replay_completed", mode != "replay"), ("canonical_sequential_replay", mode != "replay"))
                for field, value in edits:
                    with self.subTest(transition=transition, mode=mode, field=field):
                        result = paired_result(mode, transition)
                        result[field] = value
                        with self.assertRaises(launcher.InvalidRun):
                            self.validate(result, transition)

    def test_pair_counts_and_overlap_bounds_rejected(self):
        for transition in (False, True):
            for mode in ("capture", "replay"):
                original = paired_result(mode, transition)
                edits = [("paired_operations", value) for value in
                         (None, False, True, 1.0, "510", -1, 0, original["operation_limit"] + 1, 1 << 64)]
                edits += [("wrapper_interval_overlaps", value) for value in
                          (None, False, True, 0.0, "0", -1, original["paired_operations"] + 1, 1 << 64)]
                edits.append(("wrapper_interval_overlaps", 0 if mode == "capture" else 1))
                for field, value in edits:
                    with self.subTest(transition=transition, mode=mode, field=field, value=value):
                        result = copy.deepcopy(original)
                        result[field] = value
                        with self.assertRaises(launcher.InvalidRun):
                            self.validate(result, transition)

    def test_missing_or_wrongly_typed_top_level_fields_rejected(self):
        for transition in (False, True):
            original = paired_result(transition=transition)
            fields = ("profile", "recipe", "macro_version", "operation_limit", "public_complete",
                      "diagnostic_raw_order_and_worker_files", "replay_completed", "requested_target_frames",
                      "canonical_sequential_replay", "paired_operations", "wrapper_interval_overlaps")
            if transition:
                fields += launcher.PAIRED_TRANSITION_FIELDS
            for field in fields:
                replacements = [None]
                value = original[field]
                if type(value) is int:
                    replacements += [float(value), bool(value)]
                elif type(value) is bool:
                    replacements += [int(value)]
                for replacement in replacements:
                    with self.subTest(transition=transition, field=field, value=replacement):
                        result = copy.deepcopy(original)
                        result[field] = replacement
                        with self.assertRaises(launcher.InvalidRun):
                            self.validate(result, transition)
                with self.subTest(transition=transition, field=field, missing=True):
                    result = copy.deepcopy(original)
                    del result[field]
                    with self.assertRaises(launcher.InvalidRun):
                        self.validate(result, transition)

    def test_transition_pair_sum_source_requirement_and_optional_target(self):
        for mode in ("capture", "replay"):
            original = paired_result(mode, True)
            for field in original["verified_pair_counts"]:
                for value in (None, False, True, 1.0, "510", -1, 1 << 64):
                    with self.subTest(mode=mode, field=field, value=value):
                        result = copy.deepcopy(original)
                        result["verified_pair_counts"][field] = value
                        with self.assertRaises(launcher.InvalidRun):
                            self.validate(result, True)
                result = copy.deepcopy(original)
                del result["verified_pair_counts"][field]
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result, True)
            for counts in ({"source_pairs_before_transition_request": 0, "target_stable_pairs": 1021},
                           {"source_pairs_before_transition_request": 510, "target_stable_pairs": 510},
                           {"source_pairs_before_transition_request": 510, "target_stable_pairs": 512},
                           {"source_pairs_before_transition_request": 1022, "target_stable_pairs": 0},
                           dict(original["verified_pair_counts"], waiting_transition_pairs=0)):
                with self.subTest(mode=mode, counts=counts):
                    result = copy.deepcopy(original)
                    result["verified_pair_counts"] = counts
                    with self.assertRaises(launcher.InvalidRun):
                        self.validate(result, True)
            # Target pairing is conditional on admission, so zero is valid.
            result = copy.deepcopy(original)
            result["verified_pair_counts"] = {"source_pairs_before_transition_request": 1021, "target_stable_pairs": 0}
            self.assertIs(self.validate(result, True), result)

    def test_transition_scope_claims_are_exact(self):
        for field, value in (("paired_quantum_max", 64), ("waiting_transition_may_be_all_serial", False),
                             ("target_pairs_only_when_admitted", False), ("whole_source_cue_interval_paired", True),
                             ("test_only_first_pair_hook_is_not_rt_timing_evidence", False)):
            with self.subTest(field=field):
                result = paired_result(transition=True)
                result[field] = value
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result, True)

    def test_transition_semantics_are_still_validated(self):
        for path, value in ((("source", "per_source", 0), 383936), (("target", "per_source", 3), 16320),
                            (("source", "start_frame"), 129), (("target", "start_frame"), 384192),
                            (("target", "group"), TRANSITION_PROOF["source"]["group"]),
                            (("target", "streams", 0, "generation"), 1),
                            (("rejected_request",), 3), (("transition_request",), 4),
                            (("phase", "outcome"), "rejected"), (("old_streams_closed",), False),
                            (("clock_elapsed",), 16320)):
            with self.subTest(path=path):
                result = paired_result(transition=True)
                destination = result["verified_transition"]
                for key in path[:-1]:
                    destination = destination[key]
                destination[path[-1]] = value
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result, True)

    def test_mixed_recipe_evidence_rejected(self):
        stable, transition = paired_result(), paired_result(transition=True)
        for recipe in launcher.RECIPES:
            for result in (stable, transition):
                if result["recipe"] != recipe:
                    with self.subTest(recipe=recipe, actual=result["recipe"]):
                        with self.assertRaises(launcher.InvalidRun):
                            launcher.validate_result(result, "capture", recipe)
        for field in launcher.PAIRED_TRANSITION_FIELDS + ("verified_transition",):
            with self.subTest(field=field):
                result = copy.deepcopy(stable)
                result[field] = transition[field]
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result)
        result = copy.deepcopy(transition)
        result["verified_consumption"] = stable["verified_consumption"]
        with self.assertRaises(launcher.InvalidRun):
            self.validate(result, True)
        for field in launcher.PAIRED_FIELDS + launcher.PAIRED_TRANSITION_FIELDS:
            with self.subTest(serial_field=field):
                result = transition_result()
                result[field] = transition[field]
                with self.assertRaises(launcher.InvalidRun):
                    launcher.validate_result(result, "capture", "original-cue-transition")


class TransitionValidationTests(unittest.TestCase):
    def validate(self, result):
        return launcher.validate_result(result, result["mode"], "original-cue-transition")

    def test_real_result_shape_is_accepted_in_both_modes(self):
        for mode in ("capture", "replay"):
            with self.subTest(mode=mode):
                result = transition_result(mode)
                self.assertIs(self.validate(result), result)

    def test_current_budget_accepted_and_superseded_budget_rejected(self):
        for mode in ("capture", "replay"):
            for budget in (345248, 345262):
                with self.subTest(mode=mode, operation_limit=budget):
                    result = transition_result(mode)
                    result["operation_limit"] = budget
                    if budget == 345248:
                        self.assertIs(self.validate(result), result)
                    else:
                        with self.assertRaisesRegex(launcher.InvalidRun, "operation_limit"):
                            self.validate(result)

    def test_ordered_but_shifted_request_ids_rejected(self):
        for rejected, transition in ((3, 4), (2, 4), (1, 3)):
            with self.subTest(rejected_request=rejected, transition_request=transition):
                result = transition_result()
                result["verified_transition"].update(rejected_request=rejected, transition_request=transition)
                with self.assertRaisesRegex(launcher.InvalidRun, "request"):
                    self.validate(result)

    def test_wrong_top_level_contract_rejected(self):
        for field, value in (("profile", launcher.ENGINE_PROFILE), ("recipe", "short"),
                             ("macro_version", 1), ("operation_limit", 345246),
                             ("requested_target_frames", 480000), ("public_complete", True),
                             ("diagnostic_raw_order_and_worker_files", True), ("replay_completed", True),
                             ("source_contract_sha256", "A" * 64), ("verified_transition", None)):
            with self.subTest(field=field):
                result = transition_result()
                result[field] = value
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result)
        result = transition_result()
        result["verified_consumption"] = {"per_source": [400384] * 4, "cursor": 16384, "loop_epoch": 1}
        with self.assertRaises(launcher.InvalidRun):
            self.validate(result)

    def test_invalid_transition_semantics_rejected(self):
        edits = (
            (("source", "per_source", 0), 383936), (("target", "per_source", 3), 16320),
            (("source", "rendered_frames"), 400384), (("target", "rendered_frames"), 384000),
            (("source", "cursor"), 384000), (("target", "cursor"), 0),
            (("source", "loop_epoch"), 0), (("target", "loop_epoch"), 1),
            (("source", "segment"), TRANSITION_PROOF["target"]["segment"]),
            (("target", "assets", 0), TRANSITION_PROOF["source"]["assets"][0]),
            (("source", "start_frame"), 129), (("source", "start_frame"), -64),
            (("source", "start_frame"), 8256), (("target", "start_frame"), 384192),
            (("target", "start_frame"), (1 << 64) - 64),
            (("target", "group"), TRANSITION_PROOF["source"]["group"]),
            (("target", "group", "generation"), 0), (("source", "group", "index"), 65536),
            (("source", "streams", 1, "index"), 0), (("target", "streams", 0, "generation"), 1),
            (("target", "streams"), TRANSITION_PROOF["target"]["streams"][:3]),
            (("source", "streams", 0, "generation"), -1), (("source", "device_epoch"), 0),
            (("target", "transport_epoch"), 2), (("target", "device_epoch"), 2),
            (("rejected_request",), 0), (("rejected_request",), 3), (("transition_request",), 1),
            (("transition_request",), 1 << 64), (("phase", "outcome"), "rejected"),
            (("phase", "effective_frame"), 384192), (("phase", "token", "transport_epoch"), 2),
            (("phase", "token", "plan_id"), 0), (("phase", "token", "asset_generation"), 0),
            (("old_streams_closed",), False), (("clock_anchor_render",), 384192), (("clock_elapsed",), 16320),
        )
        for path, value in edits:
            with self.subTest(path=path, value=value):
                result = transition_result()
                destination = result["verified_transition"]
                for key in path[:-1]:
                    destination = destination[key]
                destination[path[-1]] = value
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result)

    def test_missing_malformed_and_wrongly_typed_proof_fields_rejected(self):
        def fields(value, prefix=()):
            if isinstance(value, dict):
                for key, child in value.items():
                    yield prefix + (key,), child
                    yield from fields(child, prefix + (key,))
            elif isinstance(value, list):
                for index, child in enumerate(value):
                    yield prefix + (index,), child
                    yield from fields(child, prefix + (index,))

        for path, original in fields(TRANSITION_PROOF):
            replacements = [None]
            if type(original) is int:
                replacements.extend((float(original), True, str(original)))
            elif type(original) is bool:
                replacements.append(int(original))
            for value in replacements:
                with self.subTest(path=path, value=value):
                    result = transition_result()
                    destination = result["verified_transition"]
                    for key in path[:-1]:
                        destination = destination[key]
                    destination[path[-1]] = value
                    with self.assertRaises(launcher.InvalidRun):
                        self.validate(result)
            with self.subTest(path=path, missing=True):
                result = transition_result()
                destination = result["verified_transition"]
                for key in path[:-1]:
                    destination = destination[key]
                del destination[path[-1]]
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result)

    def test_top_level_bool_integer_and_float_substitution_rejected(self):
        for field in ("public_complete", "diagnostic_raw_order_and_worker_files", "replay_completed",
                      "requested_target_frames", "macro_version", "operation_limit"):
            with self.subTest(field=field):
                result = transition_result()
                value = result[field]
                result[field] = int(value) if type(value) is bool else float(value)
                with self.assertRaises(launcher.InvalidRun):
                    self.validate(result)


if __name__ == "__main__":
    unittest.main()
