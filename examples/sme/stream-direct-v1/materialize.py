#!/usr/bin/env python3
"""Verify and copy licensed source inputs. Never compiles or edits a bank."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import copy
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tomllib

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
RELATIVE = "examples/sme/stream-direct-v1"
MANIFEST = "source-package-v1.json"
SOURCE_BUDGET = 128 * 1024
AUDIO_BUDGET = 13 * 1024 * 1024
STAGED_BUDGET = 14 * 1024 * 1024
SINGLE_AUDIO_BUDGET = 768044
AUDIO_TOTAL = 12768836
PROFILE_DESCRIPTION = (
    "Lantern Circuit stream-direct-v1: 48000 Hz mono; authored streaming; "
    "resident cap 8388608; bank cap 16777216; blob cap 8388608; "
    "chunk cap 262144; table cap 4096"
)
PROFILE = {
    "id": "lantern-stream-direct-v1",
    "profile_hash": hashlib.sha256(PROFILE_DESCRIPTION.encode()).hexdigest(),
    "resident_limit_bytes": 8388608,
    "max_bank_bytes": 16777216,
    "max_blob_bytes": 8388608,
    "max_chunk_bytes": 262144,
    "max_table_records": 4096,
}
STAGED_SOURCES = {
    f"{RELATIVE}/project.toml": "project.toml",
    "examples/sme/markers/README.md": "markers/README.md",
    "LICENSE": "LICENSE",
    "examples/sme/LICENSES/assets.toml": "LICENSES/assets.toml",
    "examples/sme/LICENSES/NOTICE.md": "LICENSES/NOTICE.md",
}


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def encoded_json(value: object) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def path_parts(path: str | Path) -> tuple[bool, list[str]]:
    raw = os.fspath(path)
    require(bool(raw) and "\\" not in raw and "\0" not in raw, "unsafe path")
    absolute = raw.startswith("/")
    parts = raw.split("/")[1:] if absolute else raw.split("/")
    require(all(part not in ("", ".", "..") for part in parts), "unsafe path component")
    return absolute, parts


@contextmanager
def directory(path: str | Path):
    """Descriptor-relative no-follow traversal, including every parent."""
    require(hasattr(os, "O_NOFOLLOW") and hasattr(os, "O_DIRECTORY"),
            "this materializer requires POSIX no-follow descriptor support")
    absolute, parts = path_parts(path)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/" if absolute else ".", flags)
    try:
        for part in parts:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def read_at(fd: int, name: str, limit: int) -> bytes:
    require("/" not in name and name not in ("", ".", ".."), "unsafe leaf")
    # NONBLOCK prevents a raced-in FIFO from waiting for a writer.
    leaf = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    try:
        info = os.fstat(leaf)
        require(stat.S_ISREG(info.st_mode), "input must be a regular file")
        require(info.st_size <= limit, "input exceeds byte limit")
        result = bytearray()
        while len(result) <= limit:
            chunk = os.read(leaf, min(65536, limit + 1 - len(result)))
            if not chunk:
                break
            result.extend(chunk)
        require(len(result) == info.st_size and len(result) <= limit, "input size changed or exceeded limit")
        return bytes(result)
    finally:
        os.close(leaf)


def read_file(path: str | Path, limit: int) -> bytes:
    absolute, parts = path_parts(path)
    require(bool(parts), "missing file leaf")
    parent = ("/" if absolute else "") + "/".join(parts[:-1])
    if not parent:
        # A bare filename has no untrusted directory components.
        fd = os.open(".", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            return read_at(fd, parts[-1], limit)
        finally:
            os.close(fd)
    if parent == "/":
        fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            return read_at(fd, parts[-1], limit)
        finally:
            os.close(fd)
    with directory(parent) as fd:
        return read_at(fd, parts[-1], limit)


def check_record(record: dict, data: bytes) -> None:
    require(len(data) == record["bytes"], f"size mismatch: {record['path']}")
    require(digest(data) == record["sha256"], f"hash mismatch: {record['path']}")


def expected_project(original: dict) -> dict:
    result = copy.deepcopy(original)
    result["profile"] = PROFILE["id"]
    result["platforms"] = [PROFILE.copy()]
    result["required_capabilities"].append("streaming")
    for segment in result["segments"]:
        segment["storage"] = "streaming"
    return result


def validate_project(original: dict, streamed: dict) -> None:
    require(streamed == expected_project(original), "streamed project differs beyond the declared profile/storage/capability edits")
    require(len(streamed["sounds"]) == 16 and len(streamed["states"]) == 4,
            "expected sixteen sounds and four states")
    require([s["id"] for s in streamed["states"]] == ["explore", "tension", "combat", "dialogue"],
            "unexpected state order")
    require(len(streamed["layers"]) == 16 and len(streamed["segments"]) == 4,
            "expected four independent four-stem segments")
    for segment in streamed["segments"]:
        require(segment["layers"]["count"] == 4 and segment["storage"] == "streaming",
                "all four stems must use authored streaming")
    require(not any(name in streamed for name in ("codecs", "chunks", "seeks", "blob", "import_reports", "quality_reports")),
            "derived media belongs to the real compiler")


def verify_source(repository: Path = REPOSITORY) -> dict:
    """Bind the frozen foundation and this separately budgeted source addition."""
    manifest_bytes = read_file(repository / RELATIVE / MANIFEST, SOURCE_BUDGET)
    manifest = json.loads(manifest_bytes)
    require(manifest["schema"] == "bugu.sme.stream-direct-source-package/v1", "wrong source manifest schema")
    require(manifest["budget_bytes"] == SOURCE_BUDGET, "wrong source budget")
    for field, expected in {
        "source_audio_total_bytes": AUDIO_TOTAL,
        "source_audio_budget_bytes": AUDIO_BUDGET,
        "single_audio_budget_bytes": SINGLE_AUDIO_BUDGET,
        "staged_project_budget_bytes": STAGED_BUDGET,
        "compiler_bank_budget_bytes": PROFILE["max_bank_bytes"],
        "compiler_blob_budget_bytes": PROFILE["max_blob_bytes"],
        "profile_description": PROFILE_DESCRIPTION,
    }.items():
        require(manifest[field] == expected, f"manifest contract mismatch: {field}")
    total = len(manifest_bytes)
    source_files = {}
    for record in manifest["files"]:
        path = record["path"]
        require(path.startswith(RELATIVE + "/") and path not in source_files, "invalid or duplicate source member")
        absolute, _ = path_parts(path)
        require(not absolute, "source inventory paths must be relative")
        data = read_file(repository / path, SOURCE_BUDGET)
        check_record(record, data)
        source_files[path] = data
        total += len(data)
    require(set(source_files) == {f"{RELATIVE}/{name}" for name in ("project.toml", "materialize.py", "test_source.py", "README.md")},
            "unexpected source inventory")
    require(total == manifest["package_bytes"] and total <= SOURCE_BUDGET, "source package budget or size mismatch")
    foundation_path = "examples/sme/package-manifest.json"
    foundation_bytes = read_file(repository / foundation_path, SOURCE_BUDGET)
    require(digest(foundation_bytes) == manifest["foundation_manifest_sha256"], "foundation manifest changed")
    foundation = json.loads(foundation_bytes)
    inherited = {}
    for record in foundation["files"]:
        path = record["path"]
        absolute, _ = path_parts(path)
        require(not absolute and path not in inherited, "invalid foundation source member")
        data = read_file(repository / path, SOURCE_BUDGET)
        check_record(record, data)
        inherited[path] = data
    require(sum(map(len, inherited.values())) == foundation["source_files_total_bytes"], "foundation source total mismatch")
    inventory = tomllib.loads(inherited["examples/sme/LICENSES/assets.toml"].decode())
    assets = inventory["assets"]
    require(len(assets) == 19 and len({a["logical_id"] for a in assets}) == 19, "asset inventory mismatch")
    require(inventory["source_audio_total_bytes"] == AUDIO_TOTAL and sum(a["bytes"] for a in assets) == AUDIO_TOTAL,
            "asset total changed")
    require(inventory["source_audio_budget_bytes"] == AUDIO_BUDGET and inventory["single_asset_budget_bytes"] == SINGLE_AUDIO_BUDGET,
            "asset budget changed")
    require(digest(inherited["examples/sme/assets/generate.py"]) == inventory["generator_sha256"], "generator changed")
    require(digest(inherited["examples/sme/assets/score.json"]) == inventory["score_sha256"], "score changed")
    original = tomllib.loads(inherited["examples/sme/project.toml"].decode())
    streamed = tomllib.loads(source_files[f"{RELATIVE}/project.toml"].decode())
    validate_project(original, streamed)
    by_id = {asset["logical_id"]: asset for asset in assets}
    for sound in streamed["sounds"]:
        asset = by_id[sound["id"]]
        require(asset["path"] == "examples/sme/" + sound["source"] and asset["sha256"] == sound["source_import"]["source_hash"],
                "source sound/hash mismatch")
        require(asset["include_in_foundation_project"] and asset["frames"] == 384000, "unexpected loop source")
    staged = {target: (source_files | inherited)[source] for source, target in STAGED_SOURCES.items()}
    return {"manifest": manifest, "assets": assets, "staged": staged, "source_bytes": total,
            "foundation_manifest_sha256": digest(foundation_bytes)}


def read_audio(audio_dir: str | Path, assets: list[dict]) -> dict[str, bytes]:
    require(len(assets) == 19, "expected nineteen licensed WAVs")
    expected = {}
    for asset in assets:
        name = asset["logical_id"] + ".wav"
        require(asset["path"] == "examples/sme/audio/" + name and "/" not in name,
                "unexpected audio path")
        require(0 < asset["bytes"] <= SINGLE_AUDIO_BUDGET, "individual audio budget exceeded")
        require(name not in expected, "duplicate audio filename")
        expected[name] = asset
    result = {}
    with directory(audio_dir) as fd:
        require(set(os.listdir(fd)) == set(expected), "audio directory has missing or unlisted entries")
        for name, asset in expected.items():
            data = read_at(fd, name, SINGLE_AUDIO_BUDGET)
            check_record(asset, data)
            result["audio/" + name] = data
    require(sum(map(len, result.values())) == AUDIO_TOTAL <= AUDIO_BUDGET, "audio total or budget mismatch")
    return result


def write_at(root_fd: int, relative: str, data: bytes) -> None:
    absolute, parts = path_parts(relative)
    require(not absolute, "output members must be relative")
    fd = os.dup(root_fd)
    try:
        for part in parts[:-1]:
            try:
                os.mkdir(part, dir_fd=fd)
            except FileExistsError:
                pass
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        leaf = os.open(parts[-1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=fd)
        with os.fdopen(leaf, "wb") as output:
            output.write(data)
    finally:
        os.close(fd)


def materialize(audio_dir: str | Path, output_dir: str | Path, repository: Path = REPOSITORY) -> dict:
    package = verify_source(repository)
    # Retain and hash the exact bytes before creating ANY output. Later changes
    # to input paths cannot change the already-verified copied payload.
    payload = package["staged"] | read_audio(audio_dir, package["assets"])
    receipt = {
        "schema": "bugu.sme.stream-direct-materialization/v1",
        "scope": "source-input-copy-only; no CLI, Opus, bank or runtime result",
        "foundation_manifest_sha256": package["foundation_manifest_sha256"],
        "source_package_bytes": package["source_bytes"],
        "source_audio_bytes": AUDIO_TOTAL,
        "staged_budget_bytes": STAGED_BUDGET,
        "staged_bytes": 0,
        "manifest_self_hash_excluded": True,
        "files": [{"path": path, "bytes": len(data), "sha256": digest(data)}
                  for path, data in sorted(payload.items())],
    }
    while True:
        receipt_bytes = encoded_json(receipt)
        size = sum(map(len, payload.values())) + len(receipt_bytes)
        if receipt["staged_bytes"] == size:
            break
        receipt["staged_bytes"] = size
    require(size <= STAGED_BUDGET, "staged input budget exceeded")
    payload["materialization-v1.json"] = receipt_bytes
    absolute, parts = path_parts(output_dir)
    require(len(parts) > 1, "output parent must be explicit and already exist")
    parent = ("/" if absolute else "") + "/".join(parts[:-1])
    with directory(parent) as parent_fd:
        os.mkdir(parts[-1], dir_fd=parent_fd)  # Existing file, directory or link fails.
        root_fd = os.open(parts[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            for path, data in sorted(payload.items()):
                write_at(root_fd, path, data)
        finally:
            os.close(root_fd)
    # Independent re-read confirms copied bytes, without claiming atomicity.
    for path, data in payload.items():
        require(read_file(Path(output_dir) / path, max(len(data), 1)) == data, "staged byte verification failed")
    return receipt


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio-dir", help="directory containing exactly the nineteen original WAVs")
    parser.add_argument("--output-dir", help="fresh project directory; its real parent must already exist")
    parser.add_argument("--verify-source-only", action="store_true", help="verify source hashes/contracts without WAVs or writes")
    args = parser.parse_args()
    try:
        if args.verify_source_only:
            require(args.audio_dir is None and args.output_dir is None, "source-only takes no audio/output directory")
            package = verify_source()
            print(json.dumps({"source_contract": "passed", "source_package_bytes": package["source_bytes"],
                              "compiler_executed": False, "runtime_executed": False}))
        else:
            require(args.audio_dir is not None and args.output_dir is not None, "--audio-dir and --output-dir are required")
            receipt = materialize(args.audio_dir, args.output_dir)
            print(json.dumps({"materialized": True, "files": len(receipt["files"]) + 1,
                              "staged_bytes": receipt["staged_bytes"],
                              "compiler_executed": False, "runtime_executed": False}))
    except (ValueError, KeyError, TypeError, OSError) as error:
        print(f"materialization failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
