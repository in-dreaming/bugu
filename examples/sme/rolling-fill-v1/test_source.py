#!/usr/bin/env python3
"""Bounded source/copy checks only; never run Zig, codecs, the CLI or a runtime."""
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


def copy_source_repository(root):
    """Copy only the three small source inventories, never generate audio."""
    paths = set()
    for name in ("examples/sme/package-manifest.json",
                 m.direct.RELATIVE + "/" + m.MANIFEST, m.RELATIVE + "/" + m.MANIFEST):
        paths.add(name)
        manifest = json.loads((m.REPOSITORY / name).read_text())
        paths.update(item["path"] for item in manifest["files"])
    for name in paths:
        destination = root / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes((m.REPOSITORY / name).read_bytes())


def rewrite_manifest(root, mutation=lambda value: None):
    """Rehash edited source for tests that must reach semantic validation."""
    path = root / m.RELATIVE / m.MANIFEST
    manifest = json.loads(path.read_text())
    for item in manifest["files"]:
        data = (root / item["path"]).read_bytes()
        item.update(bytes=len(data), sha256=m.digest(data))
    mutation(manifest)
    while True:
        data = m.encoded_json(manifest)
        total = len(data) + sum(item["bytes"] for item in manifest["files"])
        if total == manifest["package_bytes"]:
            break
        manifest["package_bytes"] = total
    path.write_bytes(data)


class SourceTests(unittest.TestCase):
    def setUp(self):
        self.streamed = tomllib.loads((m.HERE.parent / "stream-direct-v1/project.toml").read_text())
        self.rolling = tomllib.loads((m.HERE / "project.toml").read_text())

    def test_frozen_source_chain_and_budget(self):
        package = m.verify_source()
        self.assertLessEqual(package["source_bytes"], 128 * 1024)
        self.assertEqual(package["source_bytes"], sum(path.stat().st_size for path in
            (m.HERE / name for name in (m.MANIFEST, "project.toml", "materialize.py", "test_source.py", "README.md"))))
        self.assertEqual(len(package["assets"]), 19)
        self.assertEqual(sum(asset["bytes"] for asset in package["assets"]), 12768836)
        self.assertEqual(package["foundation_manifest_sha256"], m.FOUNDATION_MANIFEST_SHA256)
        self.assertEqual(package["direct_source_manifest_sha256"], m.DIRECT_MANIFEST_SHA256)

    def test_exact_semantic_delta_and_original_routes(self):
        m.validate_project(self.streamed, self.rolling)
        for key in ("schema", "generation", "initial_state", "required_capabilities", "sounds",
                    "states", "selectors", "candidates", "themes", "buses", "tempos", "tempo_spans"):
            self.assertEqual(self.rolling[key], self.streamed[key], key)
        for key in ("segments", "layers", "cues", "transitions", "transition_paths", "fills"):
            self.assertEqual(self.rolling[key][:len(self.streamed[key])], self.streamed[key], key)

    def test_six_streaming_four_required_stem_segments(self):
        self.assertEqual(len(self.rolling["segments"]), 6)
        self.assertEqual(len(self.rolling["layers"]), 24)
        for segment in self.rolling["segments"]:
            self.assertEqual(segment["storage"], "streaming")
            self.assertEqual(segment["loop_start"], 0)
            self.assertEqual(segment["loop_end"], 384000)
            span = segment["layers"]
            layers = self.rolling["layers"][span["first"]:span["first"] + span["count"]]
            self.assertEqual(len(layers), 4)
            self.assertTrue(all(layer["required"] and layer["segment"] == segment["id"] for layer in layers))
            self.assertEqual(len({layer["sound"] for layer in layers}), 4)

    def test_fill_cues_are_zero_to_full_eight_seconds(self):
        cues = {cue["id"]: cue for cue in self.rolling["cues"]}
        sounds = {sound["id"]: sound for sound in self.rolling["sounds"]}
        self.assertEqual(len(sounds), 16)
        for state, step in zip(("tension", "combat"), self.rolling["fill_steps"], strict=True):
            self.assertEqual(step["segment"], f"rolling-{state}-fill")
            entry, exit = cues[step["entry"]], cues[step["exit"]]
            self.assertEqual(entry["kind"], "fill_entry")
            self.assertEqual(exit["kind"], "fill_exit")
            self.assertEqual(entry["tick"], 0)
            self.assertEqual(exit["tick"] * 48000 * 60 // (960 * 120), 384000)
            self.assertEqual(exit.get("tail_frames", 0), 0)
            self.assertEqual(step.get("overlap_frames", 0), 0)
            for instrument in ("harmony", "bass", "motif", "percussion"):
                sound = sounds[f"{state}-{instrument}"]
                self.assertEqual(sound["source_import"]["loop"], {"start": 0, "end": 384000})
                self.assertEqual(sound["source_import"]["source_rate_hz"], 48000)

    def test_real_continuation_paths_from_both_fill_exits(self):
        paths = self.rolling["transition_paths"][4:]
        self.assertEqual([path["source_exit"] for path in paths],
                         ["explore-exit", "rolling-tension-fill-exit", "rolling-combat-fill-exit"])
        self.assertTrue(all(path["handoff"] == "hard_cut" and path["transition"] == "explore-to-dialogue"
                            and path["target_entry"] == "dialogue-entry" for path in paths))
        fills = {fill["id"]: fill for fill in self.rolling["fills"]}
        self.assertEqual(fills[paths[0]["fill"]]["steps"], {"first": 0, "count": 2})
        self.assertEqual(fills[paths[1]["fill"]]["steps"], {"first": 1, "count": 1})
        self.assertNotIn("fill", paths[2])
        self.assertEqual(self.rolling["transitions"][-1]["paths"], {"first": 4, "count": 3})

    def test_profile_is_explicit_and_frozen(self):
        self.assertEqual(self.rolling["platforms"], [m.PROFILE])
        self.assertEqual(m.PROFILE["profile_hash"], m.digest(m.PROFILE_DESCRIPTION.encode()))
        self.assertEqual(m.PROFILE["id"], "lantern-rolling-fill-v1")
        self.assertEqual(m.PROFILE["resident_limit_bytes"], 8 * 1024 * 1024)
        self.assertEqual(m.PROFILE["max_bank_bytes"], 16 * 1024 * 1024)
        self.assertEqual(m.PROFILE["max_blob_bytes"], 8 * 1024 * 1024)
        self.assertEqual(m.PROFILE["max_chunk_bytes"], 256 * 1024)
        self.assertEqual(m.PROFILE["max_table_records"], 4096)
        self.assertLess(4 * 384000 * 4, m.PROFILE["resident_limit_bytes"])

    def test_reserved_mono_fill_assets_remain_unwired(self):
        assets = {asset["logical_id"]: asset for asset in m.verify_source()["assets"]}
        for name in ("fill-rise", "fill-fall"):
            self.assertEqual(assets[name]["frames"], 96000)
            self.assertNotIn(name, {sound["id"] for sound in self.rolling["sounds"]})

    def test_any_undeclared_semantic_edit_is_rejected(self):
        changes = [
            lambda p: p.update(generation=21),
            lambda p: p["sounds"][0]["source_import"].update(source_hash="0" * 64),
            lambda p: p["sounds"][0].update(source="audio/fill-rise.wav"),
            lambda p: p["states"].pop(),
            lambda p: p["transitions"].pop(0),
            lambda p: p["required_capabilities"].remove("streaming"),
            lambda p: p["segments"][-1].update(storage="resident"),
            lambda p: p["segments"][-1].update(loop_end=383999),
            lambda p: p["layers"][-1].update(required=False),
            lambda p: p["layers"][-1].update(sound="combat-harmony"),
            lambda p: p["layers"][0].update(gain_db=-1),
            lambda p: p["cues"][-2].update(tick=1),
            lambda p: p["cues"][-1].update(tick=15359),
            lambda p: p["fill_steps"][0].update(overlap_frames=1),
            lambda p: p["transition_paths"][-1].update(handoff="crossfade"),
            lambda p: p["transition_paths"].pop(),
            lambda p: p["fills"][-1]["steps"].update(first=0),
            lambda p: p.update(codecs=[{"id": "invented"}]),
            lambda p: p["platforms"][0].update(max_blob_bytes=16777216),
        ]
        for index, change in enumerate(changes):
            changed = copy.deepcopy(self.rolling)
            change(changed)
            with self.subTest(change=index), self.assertRaisesRegex(ValueError, "declared"):
                m.validate_project(self.streamed, changed)

    def test_original_licenses_are_retained(self):
        staged = m.verify_source()["staged"]
        for target, original in (("LICENSE", "LICENSE"),
                                 ("LICENSES/assets.toml", "examples/sme/LICENSES/assets.toml"),
                                 ("LICENSES/NOTICE.md", "examples/sme/LICENSES/NOTICE.md"),
                                 ("markers/README.md", "examples/sme/markers/README.md")):
            self.assertEqual(staged[target], (m.REPOSITORY / original).read_bytes())


class IntegrityTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        copy_source_repository(self.root)

    def test_changed_each_frozen_layer_rejected_before_output(self):
        for path in ("examples/sme/package-manifest.json", "examples/sme/assets/score.json",
                     "examples/sme/assets/generate.py", "examples/sme/LICENSES/assets.toml",
                     m.direct.RELATIVE + "/" + m.MANIFEST, m.direct.RELATIVE + "/project.toml",
                     m.direct.RELATIVE + "/materialize.py", m.RELATIVE + "/project.toml"):
            source = self.root / path
            original = source.read_bytes()
            source.write_bytes(original + b"\n")
            output = self.root / "must-not-exist"
            with self.subTest(path=path), self.assertRaises(ValueError):
                m.materialize(self.root / "missing-audio", output, self.root)
            self.assertFalse(output.exists())
            source.write_bytes(original)

    def test_rehashed_project_cannot_change_declared_semantics(self):
        project = self.root / m.RELATIVE / "project.toml"
        project.write_text(project.read_text().replace('id="rolling-tension-fill"', 'id="wrong-fill"'))
        rewrite_manifest(self.root)
        with self.assertRaisesRegex(ValueError, "declared"):
            m.verify_source(self.root)

    def test_manifest_contract_changes_rejected(self):
        path = self.root / m.RELATIVE / m.MANIFEST
        original = path.read_bytes()
        for field, value in (("budget_bytes", 262144), ("package_bytes", 1),
                             ("foundation_manifest_sha256", "0" * 64),
                             ("direct_source_manifest_sha256", "0" * 64),
                             ("source_audio_total_bytes", 0), ("manifest_self_hash_excluded", False)):
            changed = json.loads(original)
            changed[field] = value
            path.write_bytes(m.encoded_json(changed))
            with self.subTest(field=field), self.assertRaises(ValueError):
                m.verify_source(self.root)
        path.write_bytes(original)

    def test_duplicate_traversal_and_missing_inventory_members_rejected(self):
        path = self.root / m.RELATIVE / m.MANIFEST
        original = path.read_bytes()
        for kind in ("duplicate", "traversal", "missing"):
            changed = json.loads(original)
            if kind == "duplicate":
                changed["files"].append(changed["files"][0].copy())
            elif kind == "traversal":
                changed["files"][0]["path"] = m.RELATIVE + "/../project.toml"
            else:
                changed["files"].pop()
            path.write_bytes(m.encoded_json(changed))
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                m.verify_source(self.root)
        path.write_bytes(original)

    def test_new_source_symlink_rejected(self):
        source = self.root / m.RELATIVE / "project.toml"
        source.unlink()
        source.symlink_to(m.HERE / "project.toml")
        with self.assertRaises(OSError):
            m.verify_source(self.root)


class FilesystemTests(unittest.TestCase):
    def test_reused_helpers_reject_unsafe_components(self):
        for name in ("", "./input", "../input", "a/../input", "a//input", "a/./input", "a\\input"):
            with self.subTest(path=name), self.assertRaises(ValueError):
                m.direct.path_parts(name)

    def test_nonblocking_fifo_and_no_follow_reads(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "real").write_bytes(b"music")
            (root / "link").symlink_to(root / "real")
            with self.assertRaises(OSError):
                m.direct.read_file(root / "link", 1024)
            os.mkfifo(root / "fifo")
            with self.assertRaises(ValueError):
                m.direct.read_file(root / "fifo", 1024)
            with self.assertRaises(ValueError):
                m.direct.read_file(root / "real", 4)

    def test_parent_symlink_and_nonexclusive_write_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "real").mkdir()
            (root / "real/file").write_bytes(b"music")
            (root / "alias").symlink_to(root / "real", target_is_directory=True)
            with self.assertRaises(OSError):
                m.direct.read_file(root / "alias/file", 1024)
            with m.direct.directory(root) as fd:
                m.direct.write_at(fd, "marker/file", b"first")
                with self.assertRaises(FileExistsError):
                    m.direct.write_at(fd, "marker/file", b"changed")
            self.assertEqual((root / "marker/file").read_bytes(), b"first")


class CopiedInputTests(unittest.TestCase):
    def setUp(self):
        if AUDIO_DIR is None:
            self.skipTest("pass --audio-dir to check genuine nineteen-WAV copies")
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def test_original_nineteen_wav_copies_and_receipt(self):
        output = self.root / "project"
        receipt = m.materialize(AUDIO_DIR, output)
        self.assertEqual(receipt["schema"], "bugu.sme.rolling-fill-materialization/v1")
        self.assertEqual(len(receipt["files"]), 24)
        self.assertEqual(receipt["source_audio_bytes"], 12768836)
        self.assertEqual(sum(path.stat().st_size for path in output.rglob("*") if path.is_file()),
                         receipt["staged_bytes"])
        self.assertLessEqual(receipt["staged_bytes"], m.STAGED_BUDGET)
        for asset in m.verify_source()["assets"]:
            original = Path(AUDIO_DIR) / (asset["logical_id"] + ".wav")
            copied = output / "audio" / original.name
            self.assertEqual(copied.read_bytes(), original.read_bytes())
            self.assertFalse(os.path.samefile(original, copied))
        for name, data in m.verify_source()["staged"].items():
            self.assertEqual((output / name).read_bytes(), data)

    def test_missing_extra_corrupt_and_symlink_audio_leave_no_output(self):
        inputs = self.root / "inputs"
        shutil.copytree(AUDIO_DIR, inputs)
        source = inputs / "explore-bass.wav"
        data = source.read_bytes()
        for kind in ("missing", "extra", "corrupt", "symlink", "fifo"):
            source.unlink()
            if kind == "extra":
                source.write_bytes(data)
                (inputs / "extra.wav").write_bytes(b"extra")
            elif kind == "corrupt":
                source.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
            elif kind == "symlink":
                source.symlink_to(Path(AUDIO_DIR) / source.name)
            elif kind == "fifo":
                os.mkfifo(source)
            output = self.root / kind
            with self.subTest(kind=kind), self.assertRaises((ValueError, OSError)):
                m.materialize(inputs, output)
            self.assertFalse(output.exists())
            if kind == "extra":
                (inputs / "extra.wav").unlink()
            if source.exists() or source.is_symlink():
                source.unlink()
            source.write_bytes(data)

    def test_fresh_destination_and_real_parent_required(self):
        for kind in ("directory", "file", "link"):
            output = self.root / kind
            if kind == "directory":
                output.mkdir()
            elif kind == "file":
                output.write_bytes(b"sentinel")
            else:
                output.symlink_to(self.root / "absent")
            with self.subTest(kind=kind), self.assertRaises(FileExistsError):
                m.materialize(AUDIO_DIR, output)
        self.assertEqual((self.root / "file").read_bytes(), b"sentinel")
        (self.root / "real").mkdir()
        (self.root / "alias").symlink_to(self.root / "real", target_is_directory=True)
        with self.assertRaises(OSError):
            m.materialize(AUDIO_DIR, self.root / "alias/project")
        self.assertEqual(list((self.root / "real").iterdir()), [])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio-dir")
    args, remaining = parser.parse_known_args()
    AUDIO_DIR = args.audio_dir
    unittest.main(argv=[__file__] + remaining)
