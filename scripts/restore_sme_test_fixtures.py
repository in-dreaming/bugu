#!/usr/bin/env python3
"""Restore only synthetic TASK-003/010 test inputs from an exact local recovery Git object.
No history is imported into the public checkout, no golden regeneration, no overwrite.
"""
import argparse
import hashlib
import json
import pathlib
import subprocess
import tomllib

SOURCE = "7453fb2139883a387d17892ffc25f1c258b85cf0"
ROOT = pathlib.Path(__file__).resolve().parents[1]
BANK = "tests/fixtures/sme/minimal-v1"
OPUS = "tests/fixtures/sme/opus"


def inventory():
    bank = tomllib.loads((ROOT / BANK / "CURRENT_INVENTORY.toml").read_text())
    opus = json.loads((ROOT / OPUS / "manifest.json").read_text())
    licenses = tomllib.loads((ROOT / OPUS / "LICENSES.toml").read_text())
    result = []
    for row in bank["files"]:
        result.append((BANK, row["path"], row["byte_length"], row["sha256"]))
    for row in opus["files"]:
        result.append((OPUS, row["file"], row["bytes"], row["sha256"]))
    row = next(x for x in licenses["fixture"] if x["path"] == "bank-silence-mono.opus")
    result.append((OPUS, row["path"], 476, row["sha256"]))
    return result


def verify(payload, size, digest, name):
    if len(payload) != size or hashlib.sha256(payload).hexdigest() != digest:
        raise SystemExit(f"fixture identity mismatch: {name}")


def safe_target(parent, name):
    if pathlib.PurePath(name).name != name or name in (".", ".."):
        raise SystemExit(f"invalid fixture filename: {name}")
    target = ROOT / parent / name
    for item in (target, *target.parents):
        if item == ROOT:
            break
        if item.is_symlink():
            raise SystemExit(f"symlink refused: {item}")
    if not target.parent.is_dir():
        raise SystemExit(f"missing fixture directory: {parent}")
    return target


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--history-git-dir", type=pathlib.Path, help="local, verified recovery Git repository (separate from delivery checkout)")
    p.add_argument("--verify-only", action="store_true")
    args = p.parse_args()
    pending = []
    names = set()
    for parent, name, size, digest in inventory():
        dst = safe_target(parent, name)
        if dst in names:
            raise SystemExit(f"duplicate fixture: {dst}")
        names.add(dst)
        if dst.exists():
            if not dst.is_file():
                raise SystemExit(f"non-regular fixture: {dst}")
            verify(dst.read_bytes(), size, digest, dst.relative_to(ROOT))
            continue
        if args.verify_only or not args.history_git_dir:
            raise SystemExit(f"missing fixture: {dst.relative_to(ROOT)}")
        data = subprocess.check_output(["git", f"--git-dir={args.history_git_dir.resolve()}", "show", f"{SOURCE}:{dst.relative_to(ROOT).as_posix()}"])
        verify(data, size, digest, dst.relative_to(ROOT))
        pending.append((dst, data))
    # Validate every input before writing anything; x mode refuses an existing path.
    for dst, data in pending:
        with dst.open("xb") as f:
            f.write(data)
    print(f"verified {len(names)} inventory files; restored {len(pending)}; exact source {SOURCE}")


if __name__ == "__main__":
    main()
