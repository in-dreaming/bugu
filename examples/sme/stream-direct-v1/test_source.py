#!/usr/bin/env python3
"""Source/materialization tests only; no Zig, CLI, codec or runtime execution."""
import argparse
import copy
import json
import os
from pathlib import Path
import shutil
import tempfile
import tomllib
import unittest

import materialize as m

AUDIO_DIR = None


class SourceTests(unittest.TestCase):
    def setUp(self):
        self.original = tomllib.loads((m.REPOSITORY / "examples/sme/project.toml").read_text())
        self.streamed = tomllib.loads((m.HERE / "project.toml").read_text())

    def test_frozen_source_inventory_and_budget(self):
        package = m.verify_source()
        self.assertLessEqual(package["source_bytes"], m.SOURCE_BUDGET)
        self.assertEqual(len(package["assets"]), 19)

    def test_only_declared_source_changes(self):
        m.validate_project(self.original, self.streamed)
        self.assertEqual(self.original["sounds"], self.streamed["sounds"])
        for key in ("states", "layers", "selectors", "candidates", "transitions", "fills", "tempos", "tempo_spans", "cues"):
            self.assertEqual(self.original[key], self.streamed[key])

    def test_every_loop_remains_hashed_and_frame_aligned(self):
        for sound in self.streamed["sounds"]:
            self.assertEqual(sound["source_import"]["loop"], {"start": 0, "end": 384000})
            self.assertEqual(sound["source_import"]["source_rate_hz"], 48000)
            self.assertEqual(sound["source_import"]["source_layout"], "mono")
            self.assertEqual(len(sound["source_import"]["source_hash"]), 64)

    def test_resident_limit_does_not_force_streaming(self):
        decoded_segment = 4 * 384000 * 4
        self.assertLess(decoded_segment, m.PROFILE["resident_limit_bytes"])
        self.assertEqual(self.streamed["platforms"], [m.PROFILE])

    def reject_change(self, mutation):
        changed = copy.deepcopy(self.streamed)
        mutation(changed)
        with self.assertRaises(ValueError):
            m.validate_project(self.original, changed)

    def test_missing_capability_rejected(self):
        self.reject_change(lambda p: p["required_capabilities"].remove("streaming"))

    def test_single_resident_segment_rejected(self):
        self.reject_change(lambda p: p["segments"][0].update(storage="resident"))

    def test_changed_source_hash_rejected(self):
        self.reject_change(lambda p: p["sounds"][0]["source_import"].update(source_hash="0" * 64))

    def test_changed_loop_rejected(self):
        self.reject_change(lambda p: p["sounds"][0]["source_import"]["loop"].update(end=383999))

    def test_compiled_media_rows_rejected(self):
        self.reject_change(lambda p: p.update(codecs=[{"id": "fake-opus"}]))

    def test_changed_source_path_rejected(self):
        self.reject_change(lambda p: p["sounds"][0].update(source="../audio/wrong.wav"))

    def test_changed_instrument_or_transition_rejected(self):
        self.reject_change(lambda p: p["layers"][0].update(gain_db=-1))
        self.reject_change(lambda p: p["transitions"].pop())

    def test_profile_hash_is_literal_description_hash(self):
        self.assertEqual(m.PROFILE["profile_hash"], m.digest(m.PROFILE_DESCRIPTION.encode()))

    def test_source_hash_changes_fail_before_staging(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = json.loads((m.HERE / m.MANIFEST).read_text())
            foundation = json.loads((m.REPOSITORY / "examples/sme/package-manifest.json").read_text())
            paths = [item["path"] for item in manifest["files"] + foundation["files"]]
            paths += [m.RELATIVE + "/" + m.MANIFEST, "examples/sme/package-manifest.json"]
            for path in paths:
                target = root / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes((m.REPOSITORY / path).read_bytes())
            m.verify_source(root)
            original = root / "examples/sme/assets/score.json"
            original.write_bytes(original.read_bytes() + b"\n")
            with self.assertRaisesRegex(ValueError, "mismatch"):
                m.verify_source(root)


class FilesystemTests(unittest.TestCase):
    def test_reject_unsafe_components(self):
        for path in ("", "./input", "../input", "a/../input", "a//input", "a/./input", "a\\input"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                m.path_parts(path)

    def test_input_symlink_and_fifo_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "real").write_bytes(b"music")
            (root / "link").symlink_to(root / "real")
            with self.assertRaises(OSError):
                m.read_file(root / "link", 1024)
            os.mkfifo(root / "fifo")
            with self.assertRaises(ValueError):
                m.read_file(root / "fifo", 1024)

    def test_parent_symlink_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "real").mkdir()
            (root / "real/file").write_bytes(b"music")
            (root / "link").symlink_to(root / "real", target_is_directory=True)
            with self.assertRaises(OSError):
                m.read_file(root / "link/file", 1024)

    def test_oversized_input_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "input"
            path.write_bytes(b"four")
            with self.assertRaises(ValueError):
                m.read_file(path, 3)

    def test_output_leaf_is_exclusive(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with m.directory(root) as fd:
                m.write_at(fd, "markers/README.md", b"first")
                with self.assertRaises(FileExistsError):
                    m.write_at(fd, "markers/README.md", b"changed")
            self.assertEqual((root / "markers/README.md").read_bytes(), b"first")


class CopiedInputTests(unittest.TestCase):
    def setUp(self):
        if AUDIO_DIR is None:
            self.skipTest("pass --audio-dir to test actual nineteen-WAV copied inputs")
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.package = m.verify_source()

    def copy_inputs(self):
        target = self.root / "inputs"
        shutil.copytree(AUDIO_DIR, target)
        return target

    def test_actual_verified_copies_and_marker_layout(self):
        target = self.root / "project"
        receipt = m.materialize(AUDIO_DIR, target)
        self.assertTrue((target / "markers").is_dir())
        self.assertFalse((target / "markers").is_symlink())
        self.assertEqual(len(receipt["files"]), 24)
        self.assertEqual(receipt["source_audio_bytes"], m.AUDIO_TOTAL)
        total = sum(file.stat().st_size for file in target.rglob("*") if file.is_file())
        self.assertEqual(total, receipt["staged_bytes"])
        self.assertLessEqual(total, m.STAGED_BUDGET)
        for asset in self.package["assets"]:
            name = asset["logical_id"] + ".wav"
            source = Path(AUDIO_DIR) / name
            copied = target / "audio" / name
            self.assertEqual(copied.read_bytes(), source.read_bytes())
            self.assertFalse(os.path.samefile(source, copied))
        self.assertEqual((target / "project.toml").read_bytes(), (m.HERE / "project.toml").read_bytes())
        self.assertEqual((target / "LICENSES/assets.toml").read_bytes(), (m.REPOSITORY / "examples/sme/LICENSES/assets.toml").read_bytes())

    def test_existing_output_directory_file_or_link_rejected(self):
        for kind in ("directory", "file", "link"):
            target = self.root / kind
            if kind == "directory":
                target.mkdir()
            elif kind == "file":
                target.write_bytes(b"sentinel")
            else:
                target.symlink_to(self.root / "absent")
            with self.subTest(kind=kind), self.assertRaises(FileExistsError):
                m.materialize(AUDIO_DIR, target)
        self.assertEqual((self.root / "file").read_bytes(), b"sentinel")

    def test_missing_or_extra_input_rejected_without_output(self):
        inputs = self.copy_inputs()
        sound = inputs / "explore-bass.wav"
        contents = sound.read_bytes()
        sound.unlink()
        with self.assertRaisesRegex(ValueError, "missing or unlisted"):
            m.materialize(inputs, self.root / "missing")
        self.assertFalse((self.root / "missing").exists())
        sound.write_bytes(contents)
        (inputs / "unlisted.wav").write_bytes(b"extra")
        with self.assertRaisesRegex(ValueError, "missing or unlisted"):
            m.materialize(inputs, self.root / "extra")
        self.assertFalse((self.root / "extra").exists())

    def test_corrupt_input_rejected_without_output(self):
        inputs = self.copy_inputs()
        sound = inputs / "explore-bass.wav"
        data = bytearray(sound.read_bytes())
        data[-1] ^= 1
        sound.write_bytes(data)
        with self.assertRaisesRegex(ValueError, "hash mismatch"):
            m.materialize(inputs, self.root / "corrupt")
        self.assertFalse((self.root / "corrupt").exists())

    def test_audio_symlink_rejected_without_output(self):
        inputs = self.copy_inputs()
        sound = inputs / "explore-bass.wav"
        sound.unlink()
        sound.symlink_to(Path(AUDIO_DIR) / sound.name)
        with self.assertRaises(OSError):
            m.materialize(inputs, self.root / "symlink")
        self.assertFalse((self.root / "symlink").exists())

    def test_output_parent_symlink_rejected(self):
        real = self.root / "real"
        real.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(real, target_is_directory=True)
        with self.assertRaises(OSError):
            m.materialize(AUDIO_DIR, alias / "project")
        self.assertEqual(list(real.iterdir()), [])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio-dir")
    args, remaining = parser.parse_known_args()
    AUDIO_DIR = args.audio_dir
    unittest.main(argv=[__file__] + remaining)
