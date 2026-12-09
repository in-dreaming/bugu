#!/usr/bin/env python3
"""Small unit checks for this source generator/verifier only."""

import hashlib
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch

import generate
import verify


class SourceAssetTests(unittest.TestCase):
    def test_direct_routes_have_explicit_zero_steps(self):
        source = tomllib.loads(generate.project_text([]))
        routes = {route["id"]: route for route in source["fills"]}
        self.assertEqual(len(routes), 4)
        for edge, path in zip(source["transitions"], source["transition_paths"]):
            route = routes[edge["fill"]]
            self.assertEqual(path["fill"], edge["fill"])
            self.assertEqual(route["steps"], {"first": 0, "count": 0})
            self.assertEqual(route["source_exit"], edge["source_exit"])
            self.assertEqual(route["target_entry"], edge["target_entry"])

    def test_missing_markers_directory_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            with patch.object(verify, "EXAMPLE", Path(directory)):
                with self.assertRaisesRegex(ValueError, "markers directory"):
                    verify.check_project({"assets": []})

    def test_rational_wave_symmetry(self):
        self.assertEqual(generate.WAVE[0], 0)
        self.assertEqual(generate.WAVE[1024], 32767)
        self.assertEqual(generate.WAVE[2048], 0)
        self.assertEqual(sum(generate.WAVE), 0)
        self.assertEqual(generate.WAVE[3072], -32767)

    def test_note_determinism_and_pitch(self):
        a = generate.note(60, 6000, 3000, "bell")
        self.assertEqual(a, generate.note(60, 6000, 3000, "bell"))
        self.assertNotEqual(a, generate.note(67, 6000, 3000, "bell"))
        self.assertEqual((a[0], a[-1]), (0, 0))

    def test_drum_seed_is_explicit(self):
        self.assertEqual(generate.drum("snare", 3000, 7), generate.drum("snare", 3000, 7))
        self.assertNotEqual(generate.drum("snare", 3000, 7), generate.drum("snare", 3000, 8))

    def test_silence_rejected(self):
        with self.assertRaisesRegex(ValueError, "silent"):
            verify.metrics([0] * 1000, False)

    def test_clipping_rejected(self):
        with self.assertRaisesRegex(ValueError, "clip"):
            verify.metrics([32767, -32767] * 1000, False)

    def test_loop_discontinuity_rejected(self):
        samples = [1000, -1000] * 1000
        with self.assertRaisesRegex(ValueError, "loop boundary"):
            verify.metrics(samples, True)

    def test_generator_wont_clip(self):
        with self.assertRaisesRegex(ValueError, "clip"):
            generate.wav_bytes([50000] * 1000)

    def test_wav_format_round_trip_and_tamper(self):
        pcm = generate.note(60, 6000, 3000, "bell")
        data = generate.wav_bytes(pcm)
        record = {"logical_id": "unit", "frames": 6000, "bytes": len(data),
                  "sha256": hashlib.sha256(data).hexdigest()}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "unit.wav"
            path.write_bytes(data)
            self.assertEqual(list(verify.read_pcm(path, record)), pcm)
            path.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                verify.read_pcm(path, record)
            path.write_bytes(data[:-2])
            with self.assertRaisesRegex(ValueError, "byte count"):
                verify.read_pcm(path, record)

    def test_wrong_wav_extent_rejected(self):
        data = generate.wav_bytes(generate.note(60, 6000, 3000, "bell"))
        record = {"logical_id": "unit", "frames": 6001, "bytes": len(data),
                  "sha256": hashlib.sha256(data).hexdigest()}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "unit.wav"
            path.write_bytes(data)
            with self.assertRaisesRegex(ValueError, "format or duration"):
                verify.read_pcm(path, record)


if __name__ == "__main__":
    unittest.main(verbosity=2)
