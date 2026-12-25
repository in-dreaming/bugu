#!/usr/bin/env python3
"""Native Zig prepared-tree writer, exact prior saved Graph fixture.
No Graph save admission is changed. All output stays in fresh test-owned paths.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
from check_sme_graph_read_process import FIXTURE, restore, invoke, successful, plan_for, json_bytes, hash_bytes
from check_sme_web_draft_process import inventory, receipt, require, run, sha

ROOT = Path(__file__).resolve().parents[1]

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--zig", default="zig")
    p.add_argument("--optimize", choices=["Debug", "ReleaseSafe", "O0", "O2"], required=True)
    p.add_argument("--work-dir", type=Path, required=True)
    p.add_argument("--bin-dir", type=Path)
    args = p.parse_args()
    require(os.name == "nt", "actual Windows only")
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=False)
    source = work / "中文 source fixture"
    before = restore(source, FIXTURE)
    manifest = work / "prepared-list.json"
    dirs = sorted((path for path, v in before.items() if v["kind"] == "directory"),
                  key=lambda path: (path.count("/"), path))
    files = sorted(path for path, v in before.items() if v["kind"] == "file")
    manifest.write_bytes(json_bytes({"directories": dirs, "files": files}))
    exe = work / "Zig 私有 writer.exe"
    optimize = {"O0": "Debug", "O2": "ReleaseSafe"}.get(args.optimize, args.optimize)
    common = ROOT / "tools/sme_common"
    module = ROOT / "tools/sme_authoring/core/windows_private_writer.zig"
    probe = ROOT / "tools/sme_authoring/tests/windows_private_writer_probe.zig"
    cmd = [args.zig, "build-exe", "-target", "x86_64-windows-gnu", "-O", optimize,
           "-lc", "-ladvapi32", "-lntdll", "-I", str(common),
           str(common / "windows_private_fs.c"), str(common / "windows_private_writer_io.c"),
           "--dep", "writer", f"-Mroot={probe}", "-I", str(common), f"-Mwriter={module}",
           f"-femit-bin={exe}", "--cache-dir", str(work / "local-cache"),
           "--global-cache-dir", str(work / "global-cache")]
    build = subprocess.run(cmd, capture_output=True, timeout=600, check=False)
    (work / "build.stdout.log").write_bytes(build.stdout)
    (work / "build.stderr.log").write_bytes(build.stderr)
    print(build.stdout.decode(errors="replace"), end="", flush=True)
    print(build.stderr.decode(errors="replace"), end="", flush=True)
    require(build.returncode == 0, "native Zig writer build failed")
    receipt(schema="bugu.sme.windows-zig-private-tree/v1", optimize=optimize, argv=cmd,
            binary_sha256=sha(exe), source_sha256={str(path.relative_to(ROOT)): sha(path) for path in
            [module, probe, common / "windows_private_fs.c", common / "windows_private_fs.h",
             common / "windows_private_writer_io.c", common / "windows_private_writer_io.h"]},
            fixture_sha256=sha(FIXTURE), dirs=len(dirs), files=len(files))
    outcomes = []
    published = None
    for fault, expected, reason in [
        ("none", "published", ""),
        ("reserve", "rejected", "InjectedReserveFailure"),
        ("before_publish", "rejected", "InjectedBeforePublishFailure"),
        ("after_publish_verify", "unknown", "InjectedAfterPublishVerificationFailure")]:
        parent = work / ("trusted " + fault)
        parent.mkdir()
        result = run(fault, [exe, parent, source, manifest, fault], work)
        require(result.returncode == 0 and not result.stderr, f"{fault}: process failed")
        data = [json.loads(line) for line in result.stdout.splitlines()]
        require(data[0] == {"state": expected, "reason": reason, "container_retained": fault != "reserve"},
                f"{fault}: wrong outcome {data}")
        root = parent / "private outputs"
        target = root / "saved author"
        stages = sorted(root.glob(".sme-private-*"))
        if fault == "none":
            require(len(data) == 2 and data[1] == {"state": "rejected", "reason": "PrivateRenameRejected", "container_retained": True},
                    f"collision not rejected {data}")
            require(len(stages) == 2 and inventory(target) == before, "published graph incomplete or changed")
            candidates = [s / "payload" for s in stages if (s / "payload").is_dir()]
            require(len(candidates) == 1, "collision staging not retained")
            changed = dict(before)
            changed[files[0]] = {"kind": "file", "bytes": len(b"distinct collision candidate"),
                                 "sha256": hash_bytes(b"distinct collision candidate")}
            require(inventory(candidates[0]) == changed, "collision candidate was not distinct")
            published = target
        elif fault == "reserve":
            require(len(data) == 1 and not list(root.iterdir()), "reserve made output")
        elif fault == "before_publish":
            require(len(data) == 1 and not target.exists() and len(stages) == 1 and
                    inventory(stages[0] / "payload") == before, "pre-rename staged bytes not retained")
        else:
            require(len(data) == 1 and len(stages) == 1 and not (stages[0] / "payload").exists() and
                    inventory(target) == before, "unknown after actual rename lost/changed tree")
        require(inventory(source) == before, "source changed")
        for path in ([target] if target.exists() else []):
            require(all((path / name).stat().st_nlink == 1 for name in files), "output aliases")
        outcomes.append({"fault": fault, "outcomes": data, "target_exists": target.exists(),
                         "stages": len(stages), "source_unchanged": True})
        receipt(case=fault, **outcomes[-1])
    # Independent negative path: even a malformed prepared plan must not become
    # public. Staging is retained without treating its name as cleanup custody.
    parent = work / "trusted invalid"; parent.mkdir()
    invalid = work / "invalid-plan.json"
    invalid.write_bytes(json_bytes({"directories": ["../escape"], "files": []}))
    result = run("invalid-path", [exe, parent, source, invalid, "none"], work)
    require(result.returncode == 0 and not result.stderr, "invalid path probe process")
    data = json.loads(result.stdout)
    require(data["state"] == "rejected" and data["container_retained"] and
            not (parent / "private outputs/saved author").exists() and
            not (parent / "escape").exists() and not (parent / "private outputs/escape").exists(),
            f"malformed path not rejected {data}")
    require(inventory(source) == before, "source changed")
    outcomes.append({"fault": "invalid-path", "outcomes": [data]})
    # The native matrix also uses the existing actual Graph read/apply CLI
    # against the published tree, not the input used to make the plan.
    if args.bin_dir:
        cli = args.bin_dir.resolve() / "sme-author-graph-project-v3.exe"
        read = successful(invoke(cli, work, "published-graph-read", "read", published), "published read")
        fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
        require(hash_bytes(json_bytes(read)) == fixture["saved_snapshot_sha256"], "native graph snapshot changed")
        undo = work / "undo.json"
        undo.write_bytes(json_bytes(plan_for(read, {"operation": "undo"})))
        reversed_snapshot = successful(invoke(cli, work, "published-graph-undo", "apply", published, undo), "published undo")
        require(reversed_snapshot["dirty"] and reversed_snapshot["document_revision"] == 3 and
                any(e["id"] == "edge-1" and e["from"] == "pursuit" for e in reversed_snapshot["edges"]),
                "native graph undo incorrect")
        require(inventory(published) == before and inventory(source) == before, "read/undo mutated input")
        outcomes.append({"published_graph_read_and_undo": True, "native_cli_sha256": sha(cli)})
    summary = {"status": "PASS", "optimize": optimize, "files": len(files), "dirs": len(dirs),
               "source_unchanged": True, "outcomes": outcomes}
    (work / "result.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    receipt(**summary)

if __name__ == "__main__":
    main()
