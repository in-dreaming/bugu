#!/usr/bin/env python3
"""Source-only contract and mutation tests; no WAV generation, build or render."""
from __future__ import annotations

import copy
import importlib.util
import json
from pathlib import Path
import sys
import tomllib
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("single_fill_gain_materializer", HERE / "materialize.py")
if spec is None or spec.loader is None:
    raise ImportError("single-fill-gain-v1 materializer is required")
source = importlib.util.module_from_spec(spec)
old_bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    spec.loader.exec_module(source)
finally:
    sys.dont_write_bytecode = old_bytecode


class SourceContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.original = tomllib.loads(source.shared.read_file(
            source.REPOSITORY / source.rolling.RELATIVE / "project.toml", source.SOURCE_BUDGET).decode())
        cls.project = tomllib.loads((HERE / "project.toml").read_text())
        cls.host = json.loads((HERE / "EXPECTED-HOST-CONFIG.json").read_bytes())

    def reject(self, mutate) -> None:
        project, host = copy.deepcopy(self.project), copy.deepcopy(self.host)
        mutate(project, host)
        with self.assertRaises(ValueError):
            source.validate_project(self.original, project, host)

    def test_verified_source_requires_no_audio_or_output(self) -> None:
        with mock.patch.object(source.shared, "read_audio", side_effect=AssertionError("audio read")), \
                mock.patch.object(source.shared, "write_at", side_effect=AssertionError("output write")), \
                mock.patch.object(source.os, "mkdir", side_effect=AssertionError("directory creation")):
            package = source.verify_source()
        self.assertEqual(len(package["assets"]), 19)
        self.assertEqual(len(package["project"]["sounds"]), 12)
        self.assertEqual(set(package["staged"]), {
            "project.toml", "LICENSE", "LICENSES/assets.toml", "LICENSES/NOTICE.md", "markers/README.md"})
        self.assertNotIn("EXPECTED-HOST-CONFIG.json", package["staged"])

    def test_exact_semantic_delta_is_nonmutating(self) -> None:
        before = copy.deepcopy(self.original)
        source.validate_project(self.original, self.project, self.host)
        self.assertEqual(self.original, before)
        self.assertEqual(self.project["sounds"], [s for s in self.original["sounds"] if not s["id"].startswith("combat-")])
        self.assertEqual(self.project["generation"], 20)

    def test_finite_route_and_contiguous_ranges(self) -> None:
        self.assertEqual([v["id"] for v in self.project["states"]], ["explore", "dialogue"])
        self.assertEqual([v["id"] for v in self.project["segments"]], list(source.SEGMENTS))
        self.assertEqual(len(self.project["layers"]), 12)
        self.assertEqual(len(self.project["cues"]), 6)
        self.assertEqual(len(self.project["transitions"]), 1)
        self.assertEqual(len(self.project["transition_paths"]), 2)
        self.assertEqual(len(self.project["fills"]), 1)
        self.assertEqual(len(self.project["fill_steps"]), 1)
        self.assertEqual(self.project["fills"][0]["steps"], {"first": 0, "count": 1})
        self.assertEqual(self.project["transitions"][0]["paths"], {"first": 0, "count": 2})
        for i, segment in enumerate(self.project["segments"]):
            self.assertEqual(segment["layers"], {"first": i * 4, "count": 4})
            self.assertEqual(segment["cues"], {"first": i * 2, "count": 2})
            self.assertEqual(segment["loop_end"], 384000)
            self.assertEqual(self.project["cues"][i * 2 + 1]["tick"], 15360)
            layers = self.project["layers"][i * 4:i * 4 + 4]
            self.assertTrue(all(l["required"] and l["segment"] == segment["id"] for l in layers))
            self.assertEqual(len({l["sound"] for l in layers}), 4)
        continuation = self.project["transition_paths"][1]
        self.assertEqual(continuation["source_exit"], "rolling-tension-fill-exit")
        self.assertEqual(continuation["target_entry"], "dialogue-entry")
        self.assertNotIn("fill", continuation)
        self.assertTrue(all(p["handoff"] == "hard_cut" for p in self.project["transition_paths"]))

    def test_no_derived_media_or_bank_binding_extension(self) -> None:
        for table in ("codecs", "chunks", "seeks", "blob", "import_reports", "quality_reports", "layer_bindings"):
            self.assertNotIn(table, self.project)
        self.assertTrue(all("parameter" not in layer for layer in self.project["layers"]))
        self.assertEqual([b["layer"] for b in self.host["bindings"]], [l["id"] for l in self.project["layers"]])
        self.assertTrue(all(l["gain_db"] == 0 and l["gain_curve"] == "scene-gain-linear" for l in self.project["layers"]))
        self.assertEqual([(p["position"], p["value"]) for p in self.project["curve_points"]], [(0, 0), (1, 1)])

    def test_all_sound_records_have_storage_owners(self) -> None:
        # The ordinary producer rejects a sound that appears in no segment:
        # its assigned_storage entry remains null. Extra WAVs may be staged,
        # but their unused sound records must not enter the authored bank.
        sounds = {s["id"] for s in self.project["sounds"]}
        owned = {l["sound"] for l in self.project["layers"]}
        self.assertEqual(len(sounds), 12)
        self.assertEqual(sounds, owned)
        self.assertFalse(any(name.startswith("combat-") for name in sounds))

    def test_reject_unowned_sound_record(self) -> None:
        unused = next(s for s in self.original["sounds"] if s["id"] == "combat-harmony")
        self.reject(lambda p, h: p["sounds"].append(copy.deepcopy(unused)))

    def test_reject_early_explore_exit(self) -> None:
        self.reject(lambda p, h: p["cues"][1].update(tick=960))

    def test_reject_shortened_loop(self) -> None:
        self.reject(lambda p, h: p["segments"][0].update(loop_end=24000))

    def test_reject_second_fill(self) -> None:
        self.reject(lambda p, h: p["fill_steps"].append(copy.deepcopy(self.original["fill_steps"][1])))

    def test_reject_dormant_multifill_path(self) -> None:
        self.reject(lambda p, h: p["transition_paths"].append(copy.deepcopy(self.original["transition_paths"][-1])))

    def test_reject_dormant_multifill_definition(self) -> None:
        self.reject(lambda p, h: p["fills"].append(copy.deepcopy(self.original["fills"][-1])))

    def test_reject_altered_original_sound(self) -> None:
        self.reject(lambda p, h: p["sounds"][0]["source_import"].update(source_hash="0" * 64))

    def test_reject_synthetic_replacement_path(self) -> None:
        self.reject(lambda p, h: p["sounds"][0].update(source="audio/synthetic-probe.wav"))

    def test_reject_missing_stem(self) -> None:
        self.reject(lambda p, h: p["layers"].pop())

    def test_reject_missing_curve_binding(self) -> None:
        self.reject(lambda p, h: p["layers"][0].pop("gain_curve"))

    def test_reject_missing_host_binding(self) -> None:
        self.reject(lambda p, h: h["bindings"].pop())

    def test_reject_host_parameter_typo(self) -> None:
        self.reject(lambda p, h: h["bindings"][0].update(parameter="imagined-gain"))

    def test_reject_out_of_range_gain(self) -> None:
        self.reject(lambda p, h: p["curve_points"][1].update(value=12))

    def test_reject_crossfade(self) -> None:
        self.reject(lambda p, h: p["transition_paths"][0].update(handoff="crossfade"))

    def test_reject_unspecified_schema_extension(self) -> None:
        self.reject(lambda p, h: p.update(layer_bindings=[{"parameter": "scene-gain"}]))

    def test_reject_imagined_compiler_media(self) -> None:
        self.reject(lambda p, h: p.update(chunks=[{"id": "not-encoded"}]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
