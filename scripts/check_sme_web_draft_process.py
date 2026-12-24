#!/usr/bin/env python3
"""Exercise the actual native draft executable, not the in-process adapter.

Inputs are the existing deliberately non-audio fixture. The process must read
absolute UTF-8 paths outside its CWD and never modify the source or plan.
Receipts include the exact subprocess argv, output bytes, and file identities.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def receipt(**fields):
    print(json.dumps(fields, ensure_ascii=True, sort_keys=True), flush=True)


def inventory(root):
    """Never descend through links; include directory names and exact bytes."""
    result = {}
    def visit(directory):
        for p in sorted(directory.iterdir(), key=lambda x: x.name):
            name = p.relative_to(root).as_posix()
            info = p.lstat()
            if stat.S_ISLNK(info.st_mode):
                result[name] = {"kind": "link", "target": os.readlink(p)}
            elif stat.S_ISDIR(info.st_mode):
                if os.name == "nt":
                    require(not p.is_junction(), f"unexpected junction: {name}")
                result[name] = {"kind": "directory"}
                visit(p)
            elif stat.S_ISREG(info.st_mode):
                result[name] = {"kind": "file", "bytes": info.st_size, "sha256": sha(p)}
            else:
                raise RuntimeError(f"unexpected fixture entry: {name}")
    visit(root)
    return result


def run(name, argv, cwd):
    # Windows uses subprocess' native wide command line. No shell and no
    # cwd-dependent project lookup; exact output bytes are kept in the log.
    result = subprocess.run([str(x) for x in argv], cwd=cwd, shell=False,
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    receipt(case=name, argv=[str(x) for x in argv], cwd=str(cwd),
            exit_code=result.returncode,
            stdout_b64=base64.b64encode(result.stdout).decode("ascii"),
            stderr_b64=base64.b64encode(result.stderr).decode("ascii"))
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bin-dir", type=Path, required=True)
    p.add_argument("--work-dir", type=Path, required=True)
    args = p.parse_args()
    bin_dir = args.bin_dir.resolve(strict=True)
    ext = ".exe" if os.name == "nt" else ""
    exe = bin_dir / ("sme-web-draft-preview" + ext)
    exporter = bin_dir / ("sme-web-draft-process-fixture" + ext)
    for binary in (exe, exporter):
        require(binary.is_file() and not binary.is_symlink(), f"missing exact native binary: {binary}")
    # Fresh test directory; never remove partial evidence on failure.
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=False)
    build_cwd = work / "export working directory"
    child_cwd = work / "无关 CWD"
    build_cwd.mkdir()
    child_cwd.mkdir()
    receipt(schema="bugu.sme.native-draft-process/v1", platform=os.name,
            native_binary=str(exe), native_sha256=sha(exe),
            fixture_binary=str(exporter), fixture_sha256=sha(exporter))
    exported = run("export-fixture", [exporter], build_cwd)
    require(exported.returncode == 0 and not exported.stdout and not exported.stderr,
            "fixture exporter failed")
    root = build_cwd / "native fixture"
    project = root / "中文 project space"
    plan = root / "独立 plans" / "编辑 plan.json"
    stale = root / "独立 plans" / "过期 plan.json"
    before = inventory(root)
    require(before["linked project"]["kind"] == "link" and
            before["独立 plans/linked plan.json"]["kind"] == "link", "no real link fixture")
    source_sha = sha(project / "project.toml")
    plan_sha = sha(plan)
    receipt(source_drive=project.drive, fixture_inventory=before)
    require(project.is_absolute() and plan.is_absolute() and project.parent != child_cwd,
            "fixture path or CWD invalid")

    def invoke(name, project_path, plan_path, error=None):
        result = run(name, [exe, "--project", project_path, "--plan", plan_path], child_cwd)
        require(inventory(root) == before, f"{name}: fixture modified")
        require(not any(child_cwd.iterdir()), f"{name}: wrote output to CWD")
        require(sha(exe) == binary_sha, f"{name}: native binary changed")
        if error is not None:
            require(result.returncode == 2 and not result.stdout,
                    f"{name}: rejection did not exit 2 with empty stdout")
            message = result.stderr.decode("utf-8", errors="strict")
            require(message.startswith("web-draft.") and "AllocatorLeak" not in message,
                    f"{name}: unexpected diagnostic {message!r}")
            if error:
                require(error in message, f"{name}: wrong diagnostic {message!r}")
            return None
        require(result.returncode == 0 and not result.stderr, f"{name}: valid draft failed")
        snapshot = json.loads(result.stdout.decode("utf-8", errors="strict"))
        require(snapshot["schema"] == "bugu.sme.web-draft/v1" and
                snapshot["document_revision"] == 2 and snapshot["dirty"] is True and
                snapshot["can_undo"] is True and snapshot["can_redo"] is False and
                snapshot["published"] is False and snapshot["validation_status"] == "not_run",
                f"{name}: incorrect draft state")
        require(snapshot["base_project_sha256"] == source_sha and
                snapshot["plan_sha256"] == plan_sha and snapshot["draft_sha256"] != source_sha,
                f"{name}: source/plan/draft identity mismatch")
        scenes = snapshot["scenes"]
        require(len(scenes) == 4 and all(len(s["layers"]) == 4 for s in scenes),
                f"{name}: wrong scene/layer count")
        layers = {layer["id"]: layer["sound_id"] for scene in scenes for layer in scene["layers"]}
        require(len(layers) == 16 and len(set(layers.values())) == 16,
                f"{name}: layer duplication")
        require(layers["layer-0-harmony"] == "sound-10-motif" and
                layers["layer-10-motif"] == "sound-0-harmony", f"{name}: wrong swap")
        return result.stdout

    binary_sha = sha(exe)
    first = invoke("native-separators", str(project), str(plan))
    second = invoke("forward-separators", project.as_posix(), plan.as_posix())
    require(first == second, "native and forward separators returned different bytes")
    invoke("stale-revision", project, stale, "StaleRevision")
    invoke("linked-project", root / "linked project", plan, "")
    invoke("linked-plan", project, plan.parent / "linked plan.json", "")
    # Keep literal '..' in argv rather than normalizing it in pathlib.
    invoke("traversal", str(project) + os.sep + ".." + os.sep + project.name,
           plan, "InvalidProjectPath")
    invoke("relative-project", project.name, plan, "AbsolutePathRequired")
    invoke("alternate-stream", project, str(plan) + ":hidden", "InvalidProjectPath")
    receipt(status="PASS", actual_preview_processes=8, positive=2, negative=6,
            stdout_sha256=hashlib.sha256(first).hexdigest(),
            input_inventory_unchanged=True, working_directory_empty=True)


if __name__ == "__main__":
    main()
