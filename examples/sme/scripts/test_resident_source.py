#!/usr/bin/env python3
"""Source-contract tests only. These do not execute the Bugu runtime."""
import copy
import hashlib
import json
from pathlib import Path
import unittest
import verify_resident as verify

ROOT = Path(__file__).resolve().parent
SCRIPT = json.loads((ROOT / "resident-v1.json").read_text())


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

    def test_frozen_source_inventory(self):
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
        for name in ("schema-v1.json", "report-schema-v1.json", "artifacts-schema-v1.json"):
            self.assertEqual(json.loads((ROOT / name).read_text())["$schema"], "https://json-schema.org/draft/2020-12/schema")


if __name__ == "__main__":
    unittest.main()
